import Darwin
import Foundation
import ObjCExceptionBridge
import Testing
@testable import MuesliNativeApp

@Suite("BrowserMeetingActivityCollector")
struct BrowserMeetingActivityCollectorTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("browser probing allowlists partition the meeting browser resolver cleanly")
    func scriptingBridgeBrowserAllowlistStaysAlignedWithMeetingBrowserResolver() {
        let scriptingBridge = BrowserMeetingActivityCollector.scriptingBridgeActiveTabBrowserBundleIDs
        let accessibilityOnly = BrowserMeetingActivityCollector.accessibilityOnlyBrowserBundleIDs
        #expect(scriptingBridge.isDisjoint(with: accessibilityOnly))
        #expect(scriptingBridge.union(accessibilityOnly) == Set(MeetingCandidateResolver.browserApps.keys))
    }

    private func zen(isActive: Bool) -> RunningAppSnapshot {
        RunningAppSnapshot(
            bundleID: "app.zen-browser.zen",
            appName: "Zen",
            processIdentifier: 53945,
            isActive: isActive
        )
    }

    private func chrome(isActive: Bool) -> RunningAppSnapshot {
        RunningAppSnapshot(
            bundleID: "com.google.Chrome",
            appName: "Chrome",
            processIdentifier: 1234,
            isActive: isActive
        )
    }

    private func brave(isActive: Bool) -> RunningAppSnapshot {
        RunningAppSnapshot(
            bundleID: "com.brave.Browser",
            appName: "Brave Browser",
            processIdentifier: 4321,
            isActive: isActive
        )
    }

    @Test("automation failure does not invent a meeting and recovers on a later lookup")
    func automationFailureThenRecovery() async {
        var result: BrowserActiveTabProbeResult = .failed(-1743)
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in .noDocumentURL },
            activeTabProbeResultProvider: { _ in result }
        )
        let failed = await collector.collect(runningApps: [chrome(isActive: true)], refresh: true, now: now)
        #expect(failed.isEmpty)
        result = .url("https://meet.google.com/pwm-txwq-txy")
        let recovered = await collector.collect(runningApps: [chrome(isActive: true)], refresh: true, now: now.addingTimeInterval(1))
        #expect(recovered.first?.platform == .googleMeet)
    }

    @Test("refresh probes inactive uncached browsers")
    func refreshProbesInactiveUncachedBrowsers() async {
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { app in
                app.bundleID == "com.google.Chrome" ? "https://meet.google.com/pwm-txwq-txy" : nil
            }
        )

        let meetings = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(meetings.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(meetings.first?.isFocused == false)
    }

    @Test("refresh clears stale cached room when focused document is not a meeting URL")
    func refreshClearsStaleCachedRoomWhenFocusedDocumentIsNotMeetingURL() async {
        var focusedURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in focusedURL }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in false }
        )

        focusedURL = "https://example.com"
        let second = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let cachedAfterFailedRefresh = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterFailedRefresh.isEmpty)
    }

    @Test("refresh falls through to active-tab fallback when document URL is not a meeting")
    func refreshFallsThroughToActiveTabFallbackWhenDocumentURLIsNotMeeting() async {
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in "https://example.com" },
            activeTabURLProvider: { _ in "https://meet.google.com/pwm-txwq-txy" }
        )

        let meetings = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        #expect(meetings.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
    }

    @Test("a browser using the mic finds the call in a background tab")
    func attributedBrowserFindsCallInBackgroundTab() async {
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in "https://www.eftps.gov/eftps/payments" },
            allTabURLsProvider: { _ in [
                "https://www.eftps.gov/eftps/payments",
                "https://admin.teams.microsoft.com/dashboard",
                "https://meet.google.com/qfm-jwnh-ret",
            ] }
        )

        let meetings = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            scanAllTabsBundleIDs: ["com.google.Chrome"]
        )

        #expect(meetings.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(meetings.first?.isFocused == false)
    }

    @Test("a front tab with no URL still lets a browser using the mic find a background call")
    func frontTabWithoutURLStillScansBackgroundTabs() async {
        let collector = BrowserMeetingActivityCollector(
            activeTabProbeResultProvider: { _ in .noURL },
            allTabURLsProvider: { _ in ["https://meet.google.com/qfm-jwnh-ret"] }
        )

        let attributed = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            scanAllTabsBundleIDs: ["com.google.Chrome"]
        )

        #expect(attributed.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(attributed.first?.isFocused == false)
    }

    @Test("only room URLs count when scanning background tabs")
    func backgroundScanRequiresARoomURL() {
        let rooms = [
            "https://meet.google.com/qfm-jwnh-ret",
            "https://us02web.zoom.us/j/81234567890?pwd=abc",
            "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc/0",
            "https://teams.live.com/meet/9312345678901",
            "https://acme.webex.com/acme/j.php?MTID=m1234abcd",
        ]
        let notRooms = [
            "https://admin.teams.microsoft.com/dashboard",
            "https://zoom.us/profile",
            "https://www.eftps.gov/eftps/payments",
            "https://meet.google.com/landing",
        ]
        #expect(rooms.allSatisfy { MeetingURLNormalizer.normalizeRoom($0) != nil })
        #expect(notRooms.allSatisfy { MeetingURLNormalizer.normalizeRoom($0) == nil })
    }

    @Test("a slow tab scan keeps the call it found before instead of reporting no meeting")
    func slowTabScanKeepsTheCachedCall() async {
        var tabs: [String]? = ["https://meet.google.com/qfm-jwnh-ret"]
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in "https://www.eftps.gov/eftps/payments" },
            allTabURLsProvider: { _ in tabs }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            scanAllTabsBundleIDs: ["com.google.Chrome"]
        )
        tabs = nil
        let slow = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(1),
            scanAllTabsBundleIDs: ["com.google.Chrome"]
        )
        tabs = []
        let empty = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(2),
            scanAllTabsBundleIDs: ["com.google.Chrome"]
        )

        #expect(first.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(slow.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(empty.isEmpty)
    }

    @Test("a slow tab scan keeps the call while the focused window shows an ordinary page")
    func slowTabScanKeepsTheCachedCallBehindAnOrdinaryFocusedPage() async {
        var tabs: [String]? = ["https://meet.google.com/qfm-jwnh-ret"]
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in "https://example.com/doc" },
            activeTabURLProvider: { _ in "https://example.com/doc" },
            allTabURLsProvider: { _ in tabs }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            scanAllTabsBundleIDs: ["com.google.Chrome"]
        )
        tabs = nil
        let slow = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(1),
            scanAllTabsBundleIDs: ["com.google.Chrome"]
        )

        #expect(first.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(slow.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
    }

    @Test("a slow front-tab read keeps a background-tab call while the focused window shows an ordinary page")
    func slowActiveTabReadKeepsTheCachedBackgroundCall() async {
        var activeTab: BrowserActiveTabProbeResult = .url("https://example.com/doc")
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in "https://example.com/doc" },
            activeTabProbeResultProvider: { _ in activeTab },
            allTabURLsProvider: { _ in ["https://meet.google.com/qfm-jwnh-ret"] }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            scanAllTabsBundleIDs: ["com.google.Chrome"]
        )
        activeTab = .timedOut
        let slow = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(1),
            scanAllTabsBundleIDs: ["com.google.Chrome"]
        )
        let unattributed = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(2)
        )

        #expect(first.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(slow.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(unattributed.isEmpty)
    }

    @Test("a browser that is not using the mic is not searched tab by tab")
    func unattributedBrowserIsNotScannedTabByTab() async {
        var scanned = false
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in "https://www.eftps.gov/eftps/payments" },
            allTabURLsProvider: { _ in scanned = true; return ["https://meet.google.com/qfm-jwnh-ret"] }
        )

        let meetings = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now
        )

        #expect(meetings.isEmpty)
        #expect(!scanned)
    }

    @Test("refresh prefers listed meeting URL over focused non-meeting document")
    func refreshPrefersListedMeetingURLOverFocusedNonMeetingDocument() async {
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in "https://example.com" },
            documentURLProbeProvider: { _ in
                .meeting(
                    MeetingURLNormalizer.normalize("https://meet.google.com/pwm-txwq-txy")!,
                    isFocused: false
                )
            }
        )

        let meetings = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(meetings.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(meetings.first?.isFocused == false)
    }

    @Test("refresh skips cached room when ordinary active-tab fallback probe is throttled")
    func refreshSkipsCachedRoomWhenOrdinaryActiveTabFallbackProbeIsThrottled() async {
        var activeTabURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in activeTabURL }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        activeTabURL = nil
        let second = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let cachedAfterSkippedRefresh = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterSkippedRefresh.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
    }

    @Test("refresh returns cached room when active-tab fallback times out")
    func refreshReturnsCachedRoomWhenActiveTabFallbackTimesOut() async {
        var activeTabResult: BrowserActiveTabProbeResult = .url("https://meet.google.com/pwm-txwq-txy")
        var documentURLProbe: BrowserDocumentURLProbeResult = .noDocumentURL
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in documentURLProbe },
            activeTabProbeResultProvider: { _ in activeTabResult }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        activeTabResult = .timedOut
        let second = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let cachedAfterTimeout = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let throttledAfterTimeout = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(3),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        documentURLProbe = .nonMeetingDocument(isFocused: false)
        let throttledAfterBackgroundNonMeetingDocument = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(4),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        documentURLProbe = .nonMeetingDocument(isFocused: true)
        let clearedByNonMeetingDocument = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(5),
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let cachedAfterNonMeetingDocument = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(6),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(cachedAfterTimeout.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(throttledAfterTimeout.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(throttledAfterBackgroundNonMeetingDocument.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(clearedByNonMeetingDocument.isEmpty)
        #expect(cachedAfterNonMeetingDocument.isEmpty)
    }

    @Test("refresh clears cache when active-tab fallback probe runs and finds no meeting URL")
    func refreshClearsCacheWhenActiveTabFallbackProbeFindsNoMeetingURL() async {
        var activeTabURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in activeTabURL }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        activeTabURL = "https://example.com"
        let second = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let cachedAfterFailedRefresh = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterFailedRefresh.isEmpty)
    }

    @Test("refresh clears cache when active-tab fallback has no URL")
    func refreshClearsCacheWhenActiveTabFallbackHasNoURL() async {
        var activeTabURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in activeTabURL }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        activeTabURL = nil
        let second = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let cachedAfterMissingURL = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterMissingURL.isEmpty)
    }

    @Test("refresh skips active-tab fallback when fallback is disabled")
    func refreshSkipsActiveTabFallbackWhenFallbackIsDisabled() async {
        var didAttemptActiveTabFallbackProbe = false
        let collector = BrowserMeetingActivityCollector(activeTabFallbackEnabled: false)

        let meetings = await collector.collect(
            runningApps: [brave(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in
                didAttemptActiveTabFallbackProbe = true
                return true
            }
        )

        #expect(meetings.isEmpty)
        #expect(didAttemptActiveTabFallbackProbe == false)
    }

    @Test("refresh preserves cache when fallback is disabled and document URL is unavailable")
    func refreshPreservesCacheWhenFallbackIsDisabledAndDocumentURLIsUnavailable() async {
        var focusedURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in focusedURL },
            activeTabFallbackEnabled: false
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        focusedURL = nil
        let second = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let cachedAfterUnavailableDocument = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterUnavailableDocument.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
    }

    @Test("non-refresh pass can reuse recent cached browser room")
    func nonRefreshPassCanReuseRecentCachedRoom() async {
        var focusedURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in focusedURL }
        )

        _ = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in false }
        )

        focusedURL = nil
        let cached = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(cached.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(cached.first?.isFocused == false)
    }

    @Test("non-refresh pass does not promote cached background room to focused")
    func nonRefreshPassDoesNotPromoteCachedBackgroundRoomToFocused() async {
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in "https://meet.google.com/pwm-txwq-txy" }
        )

        _ = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        let cached = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(cached.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(cached.first?.isFocused == false)
    }

    @Test("throttled refreshes preserve background-tab call behind an ordinary page until a real scan finds none")
    func throttledRefreshesPreserveBackgroundCallBehindOrdinaryPageUntilRealScanClears() async {
        var tabs = [
            "https://www.eftps.gov/eftps/payments",
            "https://meet.google.com/qfm-jwnh-ret",
        ]
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in "https://www.eftps.gov/eftps/payments" },
            activeTabURLProvider: { _ in "https://www.eftps.gov/eftps/payments" },
            allTabURLsProvider: { _ in tabs }
        )

        let initial = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            scanAllTabsBundleIDs: ["com.google.Chrome"],
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let throttled = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(3),
            scanAllTabsBundleIDs: ["com.google.Chrome"],
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let nonRefreshAfterThrottled = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(6),
            scanAllTabsBundleIDs: ["com.google.Chrome"],
            shouldAttemptActiveTabFallback: { _ in false }
        )

        tabs = ["https://www.eftps.gov/eftps/payments"]
        let realScanCleared = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(15),
            scanAllTabsBundleIDs: ["com.google.Chrome"],
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let cachedAfterRealScanCleared = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(16),
            scanAllTabsBundleIDs: ["com.google.Chrome"],
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(initial.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(initial.first?.isFocused == false)
        #expect(throttled.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(throttled.first?.isFocused == false)
        #expect(nonRefreshAfterThrottled.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(realScanCleared.isEmpty)
        #expect(cachedAfterRealScanCleared.isEmpty)
    }

    @Test("throttled refreshes preserve background-tab call without a document URL and clear when browser releases sensors")
    func throttledRefreshesPreserveBackgroundCallWithoutDocumentURLUntilSensorsRelease() async {
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in .noDocumentURL },
            activeTabProbeResultProvider: { _ in .noURL },
            allTabURLsProvider: { _ in ["https://meet.google.com/qfm-jwnh-ret"] }
        )

        let initial = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            scanAllTabsBundleIDs: ["com.google.Chrome"],
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let throttled = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(3),
            scanAllTabsBundleIDs: ["com.google.Chrome"],
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let releasedSensors = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(6),
            scanAllTabsBundleIDs: [],
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let cachedAfterRelease = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(7),
            scanAllTabsBundleIDs: [],
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(initial.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(initial.first?.isFocused == false)
        #expect(throttled.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(throttled.first?.isFocused == false)
        #expect(releasedSensors.isEmpty)
        #expect(cachedAfterRelease.isEmpty)
    }

    @Test("throttled refresh clears background-tab call behind an ordinary page once browser releases sensors")
    func throttledRefreshClearsBackgroundCallWhenBrowserReleasesSensorsBehindOrdinaryPage() async {
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in "https://www.eftps.gov/eftps/payments" },
            activeTabURLProvider: { _ in "https://www.eftps.gov/eftps/payments" },
            allTabURLsProvider: { _ in ["https://meet.google.com/qfm-jwnh-ret"] }
        )

        let initial = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            scanAllTabsBundleIDs: ["com.google.Chrome"],
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let releasedSensors = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(3),
            scanAllTabsBundleIDs: [],
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let cachedAfterRelease = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(4),
            scanAllTabsBundleIDs: [],
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(initial.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(releasedSensors.isEmpty)
        #expect(cachedAfterRelease.isEmpty)
    }

    @Test("classifyDocumentURLs finds meeting URLs across split-view AXWebAreas")
    func classifyDocumentURLsFindsMeetingAcrossMultipleWebAreas() {
        let splitView = BrowserMeetingActivityCollector.classifyDocumentURLs(
            ["https://docs.google.com/document/d/123", "https://meet.google.com/qfm-jwnh-ret"],
            isFocused: true
        )
        switch splitView {
        case .meeting(let normalized, let isFocused):
            #expect(normalized.id == "googleMeet:meet.google.com/qfm-jwnh-ret")
            #expect(isFocused == true)
        default:
            Issue.record("Expected meeting URL from split-view web areas")
        }

        let ordinary = BrowserMeetingActivityCollector.classifyDocumentURLs(
            ["https://example.com"],
            isFocused: false
        )
        switch ordinary {
        case .nonMeetingDocument(let isFocused):
            #expect(isFocused == false)
        default:
            Issue.record("Expected nonMeetingDocument for ordinary URL")
        }

        let empty = BrowserMeetingActivityCollector.classifyDocumentURLs(["   "], isFocused: true)
        switch empty {
        case .noDocumentURL:
            break
        default:
            Issue.record("Expected noDocumentURL for blank URLs")
        }
    }

    @Test("accessibility-only browser (Zen) skips ScriptingBridge, keeps cached room while sensors are active, and clears on release")
    func zenPreservesCachedRoomWhileSensorsActiveAndClearsOnRelease() async {
        let meet = MeetingURLNormalizer.normalize("https://meet.google.com/qfm-jwnh-ret")!
        var probe: BrowserDocumentURLProbeResult = .meeting(meet, isFocused: true)
        var attemptedActiveTabFallback = false
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in probe }
        )

        let initial = await collector.collect(
            runningApps: [zen(isActive: true)],
            refresh: true,
            now: now,
            scanAllTabsBundleIDs: ["app.zen-browser.zen"],
            shouldAttemptActiveTabFallback: { _ in
                attemptedActiveTabFallback = true
                return true
            }
        )

        // User switches to another tab in Zen while still on the call (mic/camera held).
        probe = .nonMeetingDocument(isFocused: true)
        let switchedTabDuringCall = await collector.collect(
            runningApps: [zen(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(3),
            scanAllTabsBundleIDs: ["app.zen-browser.zen"],
            shouldAttemptActiveTabFallback: { _ in
                attemptedActiveTabFallback = true
                return true
            }
        )

        // Call ends: Zen releases mic/camera, and even an unfocused window's non-meeting page clears the cache.
        probe = .nonMeetingDocument(isFocused: false)
        let afterCallEnded = await collector.collect(
            runningApps: [zen(isActive: false)],
            refresh: true,
            now: now.addingTimeInterval(6),
            scanAllTabsBundleIDs: [],
            shouldAttemptActiveTabFallback: { _ in
                attemptedActiveTabFallback = true
                return true
            }
        )
        let cachedAfterCallEnded = await collector.collect(
            runningApps: [zen(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(7),
            scanAllTabsBundleIDs: [],
            shouldAttemptActiveTabFallback: { _ in
                attemptedActiveTabFallback = true
                return true
            }
        )

        #expect(attemptedActiveTabFallback == false)
        #expect(initial.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(initial.first?.isFocused == true)
        #expect(switchedTabDuringCall.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(switchedTabDuringCall.first?.isFocused == false)
        #expect(afterCallEnded.isEmpty)
        #expect(cachedAfterCallEnded.isEmpty)
    }

    @Test("wedged browser probe pins at most one worker thread, does not block other browsers, and recovers when unblocked")
    func wedgedBrowserProbeDoesNotLeakThreadsAndRecovers() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() -> Int {
                lock.withLock {
                    value += 1
                    return value
                }
            }
            var current: Int { lock.withLock { value } }
        }

        let runner = BrowserScriptingBridgeProbeRunner()
        let arcEntered = DispatchSemaphore(value: 0)
        let releaseArc = DispatchSemaphore(value: 0)
        let arcFinished = DispatchSemaphore(value: 0)
        let arcInvocations = Counter()

        // First Arc probe blocks indefinitely past the 50ms deadline.
        let firstArc = await runner.run(
            bundleID: "company.thebrowser.Browser",
            deadline: 0.05,
            timedOutValue: BrowserActiveTabProbeResult.timedOut
        ) {
            _ = arcInvocations.increment()
            arcEntered.signal()
            releaseArc.wait()
            arcFinished.signal()
            return .url("https://meet.google.com/aaa-bbbb-ccc")
        }
        #expect(firstArc.logLabel == "timedOut")
        #expect(arcEntered.wait(timeout: .now() + 2) == .success)
        #expect(runner.isInFlight(bundleID: "company.thebrowser.Browser"))

        // Repeated polls (both active-tab and background-tab) must short-circuit immediately
        // without spawning additional threads or invoking the blocked operation again.
        let burstStart = Date()
        for _ in 0..<25 {
            let skippedActive = await runner.run(
                bundleID: "company.thebrowser.Browser",
                deadline: 1.0,
                timedOutValue: BrowserActiveTabProbeResult.timedOut
            ) {
                _ = arcInvocations.increment()
                return .noURL
            }
            #expect(skippedActive.logLabel == "timedOut")

            let skippedAllTabs = await runner.run(
                bundleID: "company.thebrowser.Browser",
                deadline: 1.0,
                timedOutValue: [String]?.none
            ) {
                _ = arcInvocations.increment()
                return ["https://meet.google.com/aaa-bbbb-ccc"]
            }
            #expect(skippedAllTabs == nil)
        }
        #expect(Date().timeIntervalSince(burstStart) < 0.5)
        #expect(arcInvocations.current == 1)

        // Meanwhile, another browser on a different bundleID probes normally without blocking.
        let chromeResult = await runner.run(
            bundleID: "com.google.Chrome",
            deadline: 1.0,
            timedOutValue: BrowserActiveTabProbeResult.timedOut
        ) {
            .url("https://meet.google.com/qfm-jwnh-ret")
        }
        if case .url(let url) = chromeResult {
            #expect(url == "https://meet.google.com/qfm-jwnh-ret")
        } else {
            Issue.record("Expected Chrome probe to succeed while Arc is wedged, got \(chromeResult.logLabel)")
        }

        // Unblock the original wedged Arc call and wait for its defer to clear the gate.
        releaseArc.signal()
        #expect(arcFinished.wait(timeout: .now() + 2) == .success)
        for _ in 0..<100 where runner.isInFlight(bundleID: "company.thebrowser.Browser") {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(!runner.isInFlight(bundleID: "company.thebrowser.Browser"))

        // Recovery: the next Arc probe runs and returns fresh data.
        let recovered = await runner.run(
            bundleID: "company.thebrowser.Browser",
            deadline: 1.0,
            timedOutValue: BrowserActiveTabProbeResult.timedOut
        ) {
            _ = arcInvocations.increment()
            return .url("https://meet.google.com/xyz-uvwx-rst")
        }
        if case .url(let url) = recovered {
            #expect(url == "https://meet.google.com/xyz-uvwx-rst")
        } else {
            Issue.record("Expected Arc probe to recover after unblock, got \(recovered.logLabel)")
        }
        #expect(arcInvocations.current == 2)
    }

    // MARK: - Objective-C ScriptingBridge Exception Boundary

    private final class MockScriptingBridgeBrowser: NSObject {
        @objc let windows: Any
        init(windows: Any) {
            self.windows = windows
        }
    }

    private final class MockChromiumWindow: NSObject {
        @objc let activeTab: Any?
        init(activeTab: Any?) {
            self.activeTab = activeTab
        }
    }

    private final class MockSafariWindow: NSObject {
        @objc let currentTab: Any?
        init(currentTab: Any?) {
            self.currentTab = currentTab
        }
    }

    private final class MockBrowserTab: NSObject {
        @objc let URL: Any?
        init(url: Any?) {
            self.URL = url
        }
    }

    private final class ThrowingScriptingBridgeBrowser: NSObject {
        @objc var windows: Any {
            NSException(name: .genericException, reason: "Simulated ScriptingBridge failure").raise()
            return []
        }
    }

    @Test("ScriptingBridge bridge catches NSUndefinedKeyException on missing windows key")
    func scriptingBridgeCatchesMissingWindowsKey() {
        let bareObject = NSObject()
        let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            bareObject,
            bundleID: "com.google.Chrome"
        )

        guard case .exception(let name, _) = result else {
            Issue.record("Expected .exception, got \(result)")
            return
        }
        #expect(name == NSExceptionName.undefinedKeyException.rawValue)
    }

    @Test("ScriptingBridge bridge catches NSUndefinedKeyException on missing tab key",
          arguments: ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser"])
    func scriptingBridgeCatchesMissingTabKey(bundleID: String) {
        let browser = MockScriptingBridgeBrowser(windows: [NSObject()])
        let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            browser,
            bundleID: bundleID
        )

        guard case .exception(let name, _) = result else {
            Issue.record("Expected .exception for \(bundleID), got \(result)")
            return
        }
        #expect(name == NSExceptionName.undefinedKeyException.rawValue)
    }

    @Test("ScriptingBridge bridge catches NSUndefinedKeyException on missing URL key")
    func scriptingBridgeCatchesMissingURLKey() {
        let browser = MockScriptingBridgeBrowser(windows: [MockChromiumWindow(activeTab: NSObject())])
        let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            browser,
            bundleID: "com.google.Chrome"
        )

        guard case .exception(let name, _) = result else {
            Issue.record("Expected .exception, got \(result)")
            return
        }
        #expect(name == NSExceptionName.undefinedKeyException.rawValue)
    }

    @Test("ScriptingBridge bridge catches arbitrary NSException from dynamic getter")
    func scriptingBridgeCatchesDynamicGetterException() {
        let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            ThrowingScriptingBridgeBrowser(),
            bundleID: "com.apple.Safari"
        )

        guard case .exception(let name, let reason) = result else {
            Issue.record("Expected .exception, got \(result)")
            return
        }
        #expect(name == NSExceptionName.genericException.rawValue)
        #expect(reason.contains("Simulated ScriptingBridge failure"))
    }

    @Test("ScriptingBridge bridge handles empty windows, NSNull entries, and valid Chrome/Safari tabs")
    func scriptingBridgeHandlesEmptyNullAndValidTabs() {
        let emptyResult = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            MockScriptingBridgeBrowser(windows: []),
            bundleID: "com.google.Chrome"
        )
        #expect(emptyResult == .noURL)

        let nullWindowResult = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            MockScriptingBridgeBrowser(windows: [NSNull()]),
            bundleID: "com.google.Chrome"
        )
        #expect(nullWindowResult == .noURL)

        let chromeBrowser = MockScriptingBridgeBrowser(
            windows: [MockChromiumWindow(activeTab: MockBrowserTab(url: "https://meet.google.com/abc-defg-hij"))]
        )
        #expect(
            BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
                chromeBrowser,
                bundleID: "com.google.Chrome"
            ) == .url("https://meet.google.com/abc-defg-hij")
        )

        let safariBrowser = MockScriptingBridgeBrowser(
            windows: [MockSafariWindow(currentTab: MockBrowserTab(url: "https://meet.google.com/xyz-uvwx-rst"))]
        )
        #expect(
            BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
                safariBrowser,
                bundleID: "com.apple.Safari"
            ) == .url("https://meet.google.com/xyz-uvwx-rst")
        )
    }

    @Test("collector treats ScriptingBridge exception as non-fatal and recovers on later lookup")
    func exceptionProbeDoesNotInventMeetingAndRecovers() async {
        var result: BrowserActiveTabProbeResult = .exception(
            name: NSExceptionName.undefinedKeyException.rawValue,
            reason: "undefined key"
        )
        let collector = BrowserMeetingActivityCollector(
            activeTabProbeResultProvider: { _ in result }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )
        #expect(first.isEmpty)

        result = .url("https://meet.google.com/abc-defg-hij")
        let second = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(15),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        #expect(second.map(\.normalizedID) == ["googleMeet:meet.google.com/abc-defg-hij"])
    }

    @Test("ScriptingBridge bridge releases intermediate proxies when a later KVC getter throws")
    func scriptingBridgeReleasesProxiesWhenGetterThrows() {
        weak var weakBrowser: MockScriptingBridgeBrowser?
        weak var weakWindow: NSObject?
        weak var weakTab: NSObject?

        autoreleasepool {
            let throwingWindow = NSObject()
            let browser = MockScriptingBridgeBrowser(windows: [throwingWindow])
            weakBrowser = browser
            weakWindow = throwingWindow

            let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
                browser,
                bundleID: "com.google.Chrome"
            )
            guard case .exception(let name, _) = result else {
                Issue.record("Expected .exception on missing activeTab, got \(result)")
                return
            }
            #expect(name == NSExceptionName.undefinedKeyException.rawValue)
        }
        #expect(weakBrowser == nil)
        #expect(weakWindow == nil)

        autoreleasepool {
            let throwingTab = NSObject()
            let window = MockChromiumWindow(activeTab: throwingTab)
            let browser = MockScriptingBridgeBrowser(windows: [window])
            weakBrowser = browser
            weakWindow = window
            weakTab = throwingTab

            let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
                browser,
                bundleID: "com.google.Chrome"
            )
            guard case .exception(let name, _) = result else {
                Issue.record("Expected .exception on missing URL, got \(result)")
                return
            }
            #expect(name == NSExceptionName.undefinedKeyException.rawValue)
        }
        #expect(weakBrowser == nil)
        #expect(weakWindow == nil)
        #expect(weakTab == nil)
    }

    @Test("live PID ScriptingBridge probe against non-scriptable process catches real SBObject NSUndefinedKeyException")
    func livePIDScriptingBridgeProbeCatchesRealSBObjectException() {
        let result = MuesliScriptingBridgeReadActiveTabURLForPID(
            getpid(),
            "activeTab",
            120,
            nil
        )

        #expect(result.url == nil)
        #expect(result.exceptionName == NSExceptionName.undefinedKeyException.rawValue)
    }
}
