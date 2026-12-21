import AppKit
import ApplicationServices
import Foundation
import ObjCExceptionBridge
import ScriptingBridge
import os.log

struct RunningAppSnapshot: Sendable {
    let bundleID: String
    let appName: String
    let processIdentifier: pid_t
    let isActive: Bool
}

// Not thread-safe; MeetingSignalCollector owns this collector from a single actor context.
final class BrowserMeetingActivityCollector {
    private static let logger = Logger(subsystem: "com.muesli.native", category: "MeetingDetection")
    private let browserBundleIDs = Set(MeetingCandidateResolver.browserApps.keys)
    private let cachedMeetingTTL: TimeInterval
    private let focusedDocumentURLProvider: ((RunningAppSnapshot) -> String?)?
    private let documentURLProbeProvider: ((RunningAppSnapshot) -> BrowserDocumentURLProbeResult)?
    private let activeTabURLProviderOverride: ((RunningAppSnapshot) -> String?)?
    private let activeTabProbeResultProvider: ((RunningAppSnapshot) -> BrowserActiveTabProbeResult)?
    private let activeTabFallbackEnabled: Bool
    private let allTabURLsProvider: ((RunningAppSnapshot) -> [String]?)?
    private var cachedMeetings: [String: CachedBrowserMeeting] = [:]
    private var activeTabFallbacksAwaitingFreshResult: Set<String> = []
    private var loggedAutomationFailures: Set<String> = []

    init(
        cachedMeetingTTL: TimeInterval = 30,
        focusedDocumentURLProvider: ((RunningAppSnapshot) -> String?)? = nil,
        documentURLProbeProvider: ((RunningAppSnapshot) -> BrowserDocumentURLProbeResult)? = nil,
        activeTabURLProvider: ((RunningAppSnapshot) -> String?)? = nil,
        activeTabProbeResultProvider: ((RunningAppSnapshot) -> BrowserActiveTabProbeResult)? = nil,
        activeTabFallbackEnabled: Bool = true,
        allTabURLsProvider: ((RunningAppSnapshot) -> [String]?)? = nil
    ) {
        self.allTabURLsProvider = allTabURLsProvider
        self.cachedMeetingTTL = cachedMeetingTTL
        self.focusedDocumentURLProvider = focusedDocumentURLProvider
        self.documentURLProbeProvider = documentURLProbeProvider
        self.activeTabURLProviderOverride = activeTabURLProvider
        self.activeTabProbeResultProvider = activeTabProbeResultProvider
        self.activeTabFallbackEnabled = activeTabFallbackEnabled
    }

    func collect(
        runningApps: [RunningAppSnapshot],
        refresh: Bool,
        now: Date = Date(),
        scanAllTabsBundleIDs: Set<String> = [],
        shouldAttemptActiveTabFallback: (String) -> Bool = { _ in true }
    ) async -> [BrowserMeetingContext] {
        let browserApps = runningApps.filter { browserBundleIDs.contains($0.bundleID) }
        let runningBrowserIDs = Set(browserApps.map(\.bundleID))

        pruneCache(runningBrowserIDs: runningBrowserIDs, now: now)
        guard refresh else {
            return cachedContexts(runningApps: browserApps)
        }

        var liveMeetings: [BrowserMeetingContext] = []
        for app in browserApps {
            let probeResult = await probeFocusedMeetingURL(
                for: app,
                scansAllTabs: scanAllTabsBundleIDs.contains(app.bundleID),
                shouldAttemptActiveTabFallback: shouldAttemptActiveTabFallback
            )

            switch probeResult {
            case .meeting(let normalized, let isFocused, let isFromBackgroundTabScan):
                let context = BrowserMeetingContext(
                    bundleID: app.bundleID,
                    appName: app.appName,
                    pid: app.processIdentifier,
                    url: normalized.url,
                    normalizedID: normalized.id,
                    platform: normalized.platform,
                    isFocused: isFocused
                )
                cachedMeetings[app.bundleID] = CachedBrowserMeeting(
                    context: context,
                    observedAt: now,
                    isFromBackgroundTabScan: isFromBackgroundTabScan
                )
                activeTabFallbacksAwaitingFreshResult.remove(app.bundleID)
                liveMeetings.append(context)
            case .noMeeting:
                cachedMeetings.removeValue(forKey: app.bundleID)
                activeTabFallbacksAwaitingFreshResult.remove(app.bundleID)
            case .inconclusive:
                activeTabFallbacksAwaitingFreshResult.insert(app.bundleID)
                if let cached = cachedMeetings[app.bundleID] {
                    liveMeetings.append(context(cached.context, runningApps: browserApps))
                }
            case .throttledWhileScanningAllTabs(let focusedIsNonMeeting):
                if let cached = cachedMeetings[app.bundleID] {
                    liveMeetings.append(
                        context(
                            cached.context,
                            runningApps: browserApps,
                            forceUnfocused: focusedIsNonMeeting
                        )
                    )
                }
            case .skipped:
                if let cached = cachedMeetings[app.bundleID] {
                    if cached.isFromBackgroundTabScan {
                        // The browser released mic/camera without exposing a focused meeting URL.
                        cachedMeetings.removeValue(forKey: app.bundleID)
                        activeTabFallbacksAwaitingFreshResult.remove(app.bundleID)
                    } else if activeTabFallbacksAwaitingFreshResult.contains(app.bundleID) {
                        liveMeetings.append(context(cached.context, runningApps: browserApps))
                    }
                }
            }
        }

        // Refresh passes return fresh probe results unless the active-tab
        // fallback is inconclusive or throttled while the browser holds the
        // mic/camera (when a background-tab call may still be live). Follow-up
        // throttled skips without an active mic/camera scan reuse the TTL-bound
        // cache only until a fresh active-tab result resolves an inconclusive state.
        return liveMeetings
    }

    private func probeFocusedMeetingURL(
        for app: RunningAppSnapshot,
        scansAllTabs: Bool,
        shouldAttemptActiveTabFallback: (String) -> Bool
    ) async -> BrowserMeetingURLProbeResult {
        var observedFocusedNonMeetingDocumentURL = false
        var observedAnyNonMeetingDocumentURL = false
        if let focusedDocumentURLProvider {
            if let rawURL = focusedDocumentURLProvider(app) {
                if let normalized = MeetingURLNormalizer.normalize(rawURL) {
                    return .meeting(normalized, isFocused: app.isActive)
                }
                observedFocusedNonMeetingDocumentURL = true
                observedAnyNonMeetingDocumentURL = true
            }
        }

        let axStartedAt = Date()
        let documentURLProbe = documentURLProbeProvider?(app) ?? axDocumentURLProbe(for: app)
        let axMilliseconds = Int(Date().timeIntervalSince(axStartedAt) * 1_000)
        switch documentURLProbe {
        case .meeting(let normalized, let isFocused):
            return .meeting(normalized, isFocused: app.isActive && isFocused)
        case .nonMeetingDocument(let isFocused):
            observedAnyNonMeetingDocumentURL = true
            if isFocused {
                observedFocusedNonMeetingDocumentURL = true
            }
        case .noDocumentURL:
            break
        }

        let hasActiveTabOverride = activeTabURLProviderOverride != nil || activeTabProbeResultProvider != nil
        let supportsScriptingBridge = Self.browserSupportsScriptingBridgeActiveTab(app.bundleID)
        guard hasActiveTabOverride || (activeTabFallbackEnabled && supportsScriptingBridge) else {
            if !hasActiveTabOverride && !supportsScriptingBridge {
                if scansAllTabs {
                    // Gecko browsers (Zen, Firefox) do not expose background tabs over
                    // ScriptingBridge, so keep the cached room while the browser still holds
                    // mic or camera.
                    return .throttledWhileScanningAllTabs(focusedIsNonMeeting: observedFocusedNonMeetingDocumentURL)
                }
                return observedAnyNonMeetingDocumentURL ? .noMeeting : .skipped
            }
            return observedFocusedNonMeetingDocumentURL ? .noMeeting : .skipped
        }
        guard shouldAttemptActiveTabFallback(app.bundleID) else {
            if scansAllTabs {
                return .throttledWhileScanningAllTabs(focusedIsNonMeeting: observedFocusedNonMeetingDocumentURL)
            }
            return observedFocusedNonMeetingDocumentURL ? .noMeeting : .skipped
        }
        let tabStartedAt = Date()
        let activeTabResult = await activeTabURL(for: app)
        let tabMilliseconds = Int(Date().timeIntervalSince(tabStartedAt) * 1_000)
        if axMilliseconds + tabMilliseconds > Self.slowProbeThresholdMilliseconds {
            // The result's case only: an unrelated tab's URL can carry tokens or private search text.
            fputs("[meeting-monitor] browser_probe_slow app=\(app.bundleID) ax_ms=\(axMilliseconds) tab_ms=\(tabMilliseconds) result=\(activeTabResult.logLabel)\n", stderr)
        }
        logAutomationFailureOnce(activeTabResult, for: app)
        switch activeTabResult {
        case .timedOut:
            // An ordinary focused page rules out a call only when background tabs are not
            // searched; otherwise the timeout skipped the scan that could have found it.
            return observedFocusedNonMeetingDocumentURL && !scansAllTabs ? .noMeeting : .inconclusive
        case .failed, .exception:
            return .noMeeting
        case .noURL:
            // A front tab with no URL (a Start Page, say) says nothing about the other tabs.
            return await backgroundTabProbe(for: app, scansAllTabs: scansAllTabs)
        case .url(let url):
            guard let normalized = MeetingURLNormalizer.normalize(url) else {
                // The browser holds the mic or camera but the front tab is something else: the
                // call is in a background tab or another window.
                return await backgroundTabProbe(for: app, scansAllTabs: scansAllTabs)
            }
            return .meeting(normalized, isFocused: app.isActive)
        }
    }

    private func logAutomationFailureOnce(_ result: BrowserActiveTabProbeResult, for app: RunningAppSnapshot) {
        switch result {
        case .failed(let code):
            guard loggedAutomationFailures.insert("\(app.bundleID):\(code)").inserted else { return }
            Self.logger.notice("Browser active-tab lookup failed for \(app.bundleID, privacy: .public), error code \(code, privacy: .public)")
        case .exception(let name, let reason):
            guard loggedAutomationFailures.insert("\(app.bundleID):exception:\(name)").inserted else { return }
            Self.logger.notice(
                "Browser active-tab lookup raised Objective-C exception for \(app.bundleID, privacy: .public): \(name, privacy: .public) (\(reason, privacy: .public))"
            )
        case .url, .noURL, .timedOut:
            break
        }
    }

    private func backgroundTabProbe(for app: RunningAppSnapshot, scansAllTabs: Bool) async -> BrowserMeetingURLProbeResult {
        guard scansAllTabs else { return .noMeeting }
        switch await meetingURLInAnyTab(for: app) {
        case .found(let background):
            return .meeting(background, isFocused: false, isFromBackgroundTabScan: true)
        case .noCall:
            return .noMeeting
        case .timedOut:
            // The front tab is already known not to be a call, so that says nothing about
            // the background tabs the scan did not finish reading.
            return .inconclusive
        }
    }

    private func meetingURLInAnyTab(for app: RunningAppSnapshot) async -> BackgroundTabScanResult {
        let scanned: [String]?
        if let allTabURLsProvider {
            scanned = allTabURLsProvider(app)
        } else {
            scanned = await Self.allTabURLsViaScriptingBridge(for: app, deadline: Self.allTabsDeadline)
        }
        guard let urls = scanned else { return .timedOut }
        guard let room = urls.lazy.compactMap({ MeetingURLNormalizer.normalizeRoom($0) }).first else { return .noCall }
        return .found(room)
    }

    private func pruneCache(runningBrowserIDs: Set<String>, now: Date) {
        cachedMeetings = cachedMeetings.filter { bundleID, cached in
            runningBrowserIDs.contains(bundleID) && now.timeIntervalSince(cached.observedAt) <= cachedMeetingTTL
        }
        activeTabFallbacksAwaitingFreshResult.formIntersection(cachedMeetings.keys)
    }

    private func cachedContexts(runningApps: [RunningAppSnapshot]) -> [BrowserMeetingContext] {
        cachedMeetings.values.map { cached in
            context(cached.context, runningApps: runningApps)
        }
    }

    private func context(
        _ cached: BrowserMeetingContext,
        runningApps: [RunningAppSnapshot],
        forceUnfocused: Bool = false
    ) -> BrowserMeetingContext {
        let app = runningApps.first { $0.bundleID == cached.bundleID }
        return BrowserMeetingContext(
            bundleID: cached.bundleID,
            appName: app?.appName ?? cached.appName,
            pid: app?.processIdentifier ?? cached.pid,
            url: cached.url,
            normalizedID: cached.normalizedID,
            platform: cached.platform,
            isFocused: !forceUnfocused && cached.isFocused && (app?.isActive ?? false)
        )
    }

    private func axDocumentURLProbe(for app: RunningAppSnapshot) -> BrowserDocumentURLProbeResult {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, Self.axMessagingTimeout)
        let allowWebAreaFallback = Self.accessibilityOnlyBrowserBundleIDs.contains(app.bundleID)
        let deadline = Date().addingTimeInterval(Self.axWebAreaProbeDeadline)
        var observedFocusedNonMeetingDocumentURL = false
        var observedBackgroundNonMeetingDocumentURL = false
        var probedWindowIDs = Set<CFHashCode>()

        if let window = axWindowAttribute(kAXFocusedWindowAttribute, from: axApp) {
            probedWindowIDs.insert(CFHash(window))
            switch documentURLProbe(from: window, isFocused: true, allowWebAreaFallback: allowWebAreaFallback, deadline: deadline) {
            case .meeting(let normalized, let isFocused):
                return .meeting(normalized, isFocused: isFocused)
            case .nonMeetingDocument:
                observedFocusedNonMeetingDocumentURL = true
            case .noDocumentURL:
                break
            }
        }
        if let window = axWindowAttribute(kAXMainWindowAttribute, from: axApp) {
            if probedWindowIDs.insert(CFHash(window)).inserted {
                switch documentURLProbe(from: window, isFocused: false, allowWebAreaFallback: allowWebAreaFallback, deadline: deadline) {
                case .meeting(let normalized, let isFocused):
                    return .meeting(normalized, isFocused: isFocused)
                case .nonMeetingDocument:
                    observedBackgroundNonMeetingDocumentURL = true
                case .noDocumentURL:
                    break
                }
            }
        }

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else {
            if observedFocusedNonMeetingDocumentURL {
                return .nonMeetingDocument(isFocused: true)
            }
            return observedBackgroundNonMeetingDocumentURL ? .nonMeetingDocument(isFocused: false) : .noDocumentURL
        }

        for window in windows {
            guard probedWindowIDs.insert(CFHash(window)).inserted else {
                continue
            }
            switch documentURLProbe(from: window, isFocused: false, allowWebAreaFallback: allowWebAreaFallback, deadline: deadline) {
            case .meeting(let normalized, let isFocused):
                return .meeting(normalized, isFocused: isFocused)
            case .nonMeetingDocument:
                observedBackgroundNonMeetingDocumentURL = true
            case .noDocumentURL:
                continue
            }
        }

        if observedFocusedNonMeetingDocumentURL {
            return .nonMeetingDocument(isFocused: true)
        }
        return observedBackgroundNonMeetingDocumentURL ? .nonMeetingDocument(isFocused: false) : .noDocumentURL
    }

    private func axWindowAttribute(_ attribute: String, from app: AXUIElement) -> AXUIElement? {
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attribute as CFString, &windowRef) == .success,
              let window = windowRef,
              CFGetTypeID(window) == AXUIElementGetTypeID() else {
            return nil
        }
        // CFGetTypeID above verifies this bridge before the force cast.
        return (window as! AXUIElement)
    }

    private func documentURLProbe(
        from window: AXUIElement,
        isFocused: Bool,
        allowWebAreaFallback: Bool,
        deadline: Date
    ) -> BrowserDocumentURLProbeResult {
        if allowWebAreaFallback {
            AXUIElementSetMessagingTimeout(window, Self.axMessagingTimeout)
        }
        let rawURLs = BrowserAccessibilityURLReader.documentURLs(
            in: window,
            allowWebAreaFallback: allowWebAreaFallback,
            deadline: deadline
        )
        return Self.classifyDocumentURLs(rawURLs, isFocused: isFocused)
    }

    static func classifyDocumentURLs(_ rawURLs: [String], isFocused: Bool) -> BrowserDocumentURLProbeResult {
        var sawNonEmptyURL = false
        for rawURL in rawURLs {
            let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            sawNonEmptyURL = true
            if let normalized = MeetingURLNormalizer.normalize(trimmed) {
                return .meeting(normalized, isFocused: isFocused)
            }
        }
        return sawNonEmptyURL ? .nonMeetingDocument(isFocused: isFocused) : .noDocumentURL
    }

    private func activeTabURL(for app: RunningAppSnapshot) async -> BrowserActiveTabProbeResult {
        if let activeTabProbeResultProvider {
            return activeTabProbeResultProvider(app)
        }
        if let activeTabURLProviderOverride {
            return activeTabURLProviderOverride(app).map(BrowserActiveTabProbeResult.url) ?? .noURL
        }
        return await Self.activeTabURLViaScriptingBridge(for: app, deadline: Self.activeTabFallbackDeadline)
    }

    private static let slowProbeThresholdMilliseconds = 1_000
    /// Each Accessibility call to a browser may block this long. An unresponsive browser (Arc's
    /// tree is large) otherwise holds every evaluation for seconds, and a prompt or a call-end
    /// waits on the evaluation.
    private static let axMessagingTimeout: Float = 0.4
    private static let axWebAreaProbeDeadline: TimeInterval = 0.6
    private static let activeTabFallbackDeadline: TimeInterval = 1.8
    private static let allTabsDeadline: TimeInterval = 3
    private static let appleEventTicksPerSecond = 60
    private static let allTabsTimeoutTicks = Int((allTabsDeadline * Double(appleEventTicksPerSecond)).rounded(.up)) + 12
    private static let scriptingBridgeTimeoutSlackTicks = 12
    private static let scriptingBridgeTimeoutTicks = Int(
        (activeTabFallbackDeadline * Double(appleEventTicksPerSecond)).rounded(.up)
    ) + scriptingBridgeTimeoutSlackTicks

    private static func activeTabURLViaScriptingBridge(
        for app: RunningAppSnapshot,
        deadline: TimeInterval,
        runner: BrowserScriptingBridgeProbeRunner = .shared
    ) async -> BrowserActiveTabProbeResult {
        await runner.run(
            bundleID: app.bundleID,
            deadline: deadline,
            timedOutValue: .timedOut
        ) {
            Self.activeTabURLViaScriptingBridgeSync(for: app)
        }
    }

    /// Every tab URL in every window. The browser's "front window" is not always the one the user
    /// is looking at, and a call can sit in a background tab.
    /// `nil` means the deadline passed before the browser answered.
    private static func allTabURLsViaScriptingBridge(
        for app: RunningAppSnapshot,
        deadline: TimeInterval,
        runner: BrowserScriptingBridgeProbeRunner = .shared
    ) async -> [String]? {
        await runner.run(
            bundleID: app.bundleID,
            deadline: deadline,
            timedOutValue: nil
        ) {
            Self.allTabURLsViaScriptingBridgeSync(for: app)
        }
    }

    private static func allTabURLsViaScriptingBridgeSync(for app: RunningAppSnapshot) -> [String] {
        let errorDelegate = BrowserScriptingBridgeErrorDelegate()
        guard let browser = scriptingBridgeBrowser(for: app, timeoutTicks: allTabsTimeoutTicks, errorDelegate: errorDelegate),
              let windows = browser.value(forKey: "windows") as? SBElementArray else {
            return []
        }
        var urls: [String] = []
        for case let window as NSObject in windows {
            // One Apple Event per window returns every tab's URL.
            guard let tabs = window.value(forKey: "tabs") as? SBElementArray,
                  let tabURLs = tabs.value(forKey: "URL") as? [String] else { continue }
            urls.append(contentsOf: tabURLs)
        }
        return urls
    }

    private static func activeTabURLViaScriptingBridgeSync(for app: RunningAppSnapshot) -> BrowserActiveTabProbeResult {
        // SBApplication.timeout is in Apple Event ticks (1/60 s). Keep the
        // ScriptingBridge timeout slightly above the 1.8 s outer deadline so
        // the async fallback reports .timedOut before a stalled Apple Event
        // can return nil and clear cache state.
        let errorDelegate = BrowserScriptingBridgeErrorDelegate()
        guard let browser = scriptingBridgeBrowser(for: app, timeoutTicks: Self.scriptingBridgeTimeoutTicks, errorDelegate: errorDelegate) else {
            return .noURL
        }
        // Read through an Objective-C @try/@catch boundary: unguarded KVC on SBObject can
        // raise NSUndefinedKeyException, which Swift cannot catch and aborts the process.
        let result = MuesliScriptingBridgeReadActiveTabURLFromObject(browser, scriptingBridgeTabKey(for: app.bundleID))
        return mapScriptingBridgeResult(result, errorCode: errorDelegate.errorCode)
    }

    static func scriptingBridgeTabKey(for bundleID: String) -> String {
        bundleID == "com.apple.Safari" ? "currentTab" : "activeTab"
    }

    static func activeTabURLViaScriptingBridgeObject(
        _ browser: NSObject,
        bundleID: String
    ) -> BrowserActiveTabProbeResult {
        guard browserSupportsScriptingBridgeActiveTab(bundleID) else {
            return .noURL
        }
        let result = MuesliScriptingBridgeReadActiveTabURLFromObject(
            browser,
            scriptingBridgeTabKey(for: bundleID)
        )
        return mapScriptingBridgeResult(result, errorCode: nil)
    }

    private static func mapScriptingBridgeResult(
        _ result: MuesliScriptingBridgeTabURLResult,
        errorCode: Int?
    ) -> BrowserActiveTabProbeResult {
        if let url = result.url {
            return .url(url)
        }
        if let exceptionName = result.exceptionName {
            return .exception(
                name: exceptionName,
                reason: result.exceptionReason ?? exceptionName
            )
        }
        return errorCode.map(BrowserActiveTabProbeResult.failed) ?? .noURL
    }

    /// The running browser as a scripting target, or nil when it cannot be asked yet.
    private static func scriptingBridgeBrowser(
        for app: RunningAppSnapshot,
        timeoutTicks: Int,
        errorDelegate: BrowserScriptingBridgeErrorDelegate
    ) -> SBApplication? {
        // Target the existing process by PID. Bundle-id targets can relaunch a
        // browser after the user quits it, which passive detection must avoid.
        guard browserSupportsScriptingBridgeActiveTab(app.bundleID),
              let browser = SBApplication(processIdentifier: app.processIdentifier),
              browser.isRunning else {
            return nil
        }

        // Without consent every event fails, and an event that waits on the dialog times out
        // before anyone can answer it. Ask once with no deadline and skip the lookup until then.
        switch BrowserAutomationPermission.state(bundleID: app.bundleID) {
        case .granted, .unavailable:
            break
        case .undetermined:
            BrowserAutomationPermission.requestOnce(bundleID: app.bundleID)
            return nil
        case .denied:
            return nil
        }

        browser.delegate = errorDelegate
        browser.timeout = timeoutTicks
        return browser
    }

    // Keep aligned with MeetingCandidateResolver.browserApps in
    // native/MuesliNative/Sources/MuesliNativeApp/MeetingCandidateResolver.swift:
    // every supported browser must be classified either here (ScriptingBridge) or in
    // `accessibilityOnlyBrowserBundleIDs` (AXWebArea fallback).
    static let scriptingBridgeActiveTabBrowserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "com.brave.Browser",
        "company.thebrowser.Browser",
        "com.microsoft.edgemac",
    ]

    /// Gecko-based browsers do not ship an AppleScript/ScriptingBridge tab dictionary;
    /// their active tab URLs come from Accessibility (`AXWebArea` -> `AXURL`).
    static let accessibilityOnlyBrowserBundleIDs: Set<String> = [
        "app.zen-browser.zen",
        "org.mozilla.firefox",
    ]

    private static func browserSupportsScriptingBridgeActiveTab(_ bundleID: String) -> Bool {
        scriptingBridgeActiveTabBrowserBundleIDs.contains(bundleID)
    }
}

enum BrowserAccessibilityURLReader {
    static let defaultMaxDepth = 16
    static let defaultMaxNodes = 1_000

    /// Reads the window's URL from `kAXDocumentAttribute`, falling back to `AXWebArea`
    /// `AXURL` attributes when `allowWebAreaFallback` is enabled (for Gecko browsers such as
    /// Zen and Firefox that do not populate `kAXDocumentAttribute` on windows).
    /// Traversal stops at each `AXWebArea` so it never walks page DOM, and honors
    /// `maxDepth`, `maxNodes`, and `deadline`.
    static func documentURLs(
        in window: AXUIElement,
        allowWebAreaFallback: Bool,
        deadline: Date,
        maxDepth: Int = defaultMaxDepth,
        maxNodes: Int = defaultMaxNodes
    ) -> [String] {
        var documentRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &documentRef) == .success,
           let rawURL = documentRef as? String,
           !rawURL.isEmpty {
            return [rawURL]
        }

        guard allowWebAreaFallback, AXIsProcessTrusted() else { return [] }
        return webAreaURLs(in: window, deadline: deadline, maxDepth: maxDepth, maxNodes: maxNodes)
    }

    static func webAreaURLs(
        in root: AXUIElement,
        deadline: Date,
        maxDepth: Int = defaultMaxDepth,
        maxNodes: Int = defaultMaxNodes
    ) -> [String] {
        var visited = 0
        var urls: [String] = []

        func visit(_ element: AXUIElement, depth: Int) {
            guard depth < maxDepth, visited < maxNodes, Date() < deadline else { return }
            visited += 1

            if axString(element, kAXRoleAttribute) == "AXWebArea" {
                if let url = axURLString(element), !url.isEmpty {
                    urls.append(url)
                }
                return
            }

            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else {
                return
            }
            for child in children {
                visit(child, depth: depth + 1)
                if visited >= maxNodes || Date() >= deadline { return }
            }
        }

        visit(root, depth: 0)
        return urls
    }

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func axURLString(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXURL" as CFString, &value) == .success,
              let value else {
            return nil
        }
        return (value as? URL)?.absoluteString ?? (value as? String)
    }
}

private enum BrowserMeetingURLProbeResult {
    case meeting(NormalizedMeetingURL, isFocused: Bool, isFromBackgroundTabScan: Bool = false)
    case noMeeting
    case inconclusive
    case throttledWhileScanningAllTabs(focusedIsNonMeeting: Bool)
    case skipped
}

enum BrowserDocumentURLProbeResult {
    case meeting(NormalizedMeetingURL, isFocused: Bool)
    case nonMeetingDocument(isFocused: Bool)
    case noDocumentURL
}

enum BrowserActiveTabProbeResult: Equatable {
    case url(String)
    case noURL
    case timedOut
    case failed(Int)
    case exception(name: String, reason: String)

    /// The case name without the URL, safe to write to a log.
    var logLabel: String {
        switch self {
        case .url: "url"
        case .noURL: "noURL"
        case .timedOut: "timedOut"
        case .failed: "failed"
        case .exception: "exception"
        }
    }
}

/// A slow scan is not proof that no call exists, so a timeout stays apart from an empty result.
enum BackgroundTabScanResult: Equatable {
    case found(NormalizedMeetingURL)
    case noCall
    case timedOut
}

private struct CachedBrowserMeeting {
    let context: BrowserMeetingContext
    let observedAt: Date
    let isFromBackgroundTabScan: Bool
}

private final class BrowserScriptingBridgeErrorDelegate: NSObject, SBApplicationDelegate {
    private(set) var errorCode: Int?
    func eventDidFail(_ event: UnsafePointer<AppleEvent>, withError error: Error) -> Any? {
        errorCode = (error as NSError).code
        return nil
    }
}

/// Runs blocking ScriptingBridge / Automation probes with a per-bundleID single-flight gate.
///
/// `AEDeterminePermissionToAutomateTarget` and ScriptingBridge Apple Events are synchronous IPCs
/// that can block indefinitely when a browser or `appleeventsd` stalls. Without a single-flight
/// gate, each timed-out poll leaks another GCD worker thread until libdispatch hits its process
/// thread soft limit and starves unrelated work across the app.
final class BrowserScriptingBridgeProbeRunner: @unchecked Sendable {
    static let shared = BrowserScriptingBridgeProbeRunner()

    private let lock = NSLock()
    private var inFlightBundleIDs: Set<String> = []
    private var loggedWedgedBundleIDs: Set<String> = []
    private var queuesByBundleID: [String: DispatchQueue] = [:]
    private let timerQueue = DispatchQueue(label: "com.muesli.browser-probe.timer", qos: .utility)

    func run<T: Sendable>(
        bundleID: String,
        deadline: TimeInterval,
        timedOutValue: T,
        operation: @escaping @Sendable () -> T
    ) async -> T {
        let (workerQueue, shouldLogWedged): (DispatchQueue?, Bool) = lock.withLock {
            if inFlightBundleIDs.contains(bundleID) {
                let firstNotice = loggedWedgedBundleIDs.insert(bundleID).inserted
                return (nil, firstNotice)
            }
            inFlightBundleIDs.insert(bundleID)
            let queue = queuesByBundleID[bundleID] ?? {
                let created = DispatchQueue(
                    label: "com.muesli.browser-probe.\(bundleID)",
                    qos: .utility
                )
                queuesByBundleID[bundleID] = created
                return created
            }()
            return (queue, false)
        }

        guard let workerQueue else {
            if shouldLogWedged {
                fputs("[meeting-monitor] browser_probe_wedged app=\(bundleID) action=skip_while_inflight\n", stderr)
            }
            return timedOutValue
        }

        return await withCheckedContinuation { continuation in
            let completion = BrowserProbeCompletion(continuation)
            let timeoutItem = DispatchWorkItem {
                completion.resume(timedOutValue)
            }
            timerQueue.asyncAfter(deadline: .now() + deadline, execute: timeoutItem)
            workerQueue.async { [self] in
                defer {
                    timeoutItem.cancel()
                    self.lock.withLock {
                        self.inFlightBundleIDs.remove(bundleID)
                        self.loggedWedgedBundleIDs.remove(bundleID)
                    }
                }
                let result = operation()
                completion.resume(result)
            }
        }
    }

    func isInFlight(bundleID: String) -> Bool {
        lock.withLock { inFlightBundleIDs.contains(bundleID) }
    }
}

private final class BrowserProbeCompletion<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value) {
        let continuation = lock.withLock {
            let current = self.continuation
            self.continuation = nil
            return current
        }
        continuation?.resume(returning: value)
    }
}
