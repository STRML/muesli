import ApplicationServices
import Foundation

/// macOS Automation consent for reading a browser's active tab.
///
/// An Apple Event raises the consent dialog only while the event is waiting. The tab lookup gives
/// up after 1.8 s, so the dialog was withdrawn before anyone could click it. The consent request
/// here has no deadline, runs once per browser, and the lookup stays off until the answer is in.
enum BrowserAutomationPermission {
    enum State: Equatable {
        case granted
        case denied
        case undetermined
        /// The browser is not running, so macOS cannot say.
        case unavailable
    }

    static func state(forStatus status: OSStatus) -> State {
        switch status {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .undetermined
        default: return .unavailable
        }
    }

    static func state(bundleID: String) -> State {
        state(bundleID: bundleID, pendingRequests: pending, determine: determine)
    }

    static func state(
        bundleID: String,
        pendingRequests: PendingRequests,
        determine: (String, Bool) -> OSStatus
    ) -> State {
        // While a consent prompt is already open for this browser, `AEDeterminePermissionToAutomateTarget`
        // with `askUserIfNeeded: false` can block behind it in `appleeventsd`/`tccd`.
        if pendingRequests.contains(bundleID) {
            return .undetermined
        }
        return state(forStatus: determine(bundleID, false))
    }

    /// Shows the macOS consent dialog for `bundleID` unless one is already open for it.
    /// Returns immediately; the dialog waits for the user on a background queue.
    static func requestOnce(bundleID: String) {
        requestOnce(bundleID: bundleID, pendingRequests: pending, queue: promptQueue, determine: determine)
    }

    static func requestOnce(
        bundleID: String,
        pendingRequests: PendingRequests,
        queue: DispatchQueue,
        determine: @escaping @Sendable (String, Bool) -> OSStatus
    ) {
        guard pendingRequests.begin(bundleID) else { return }
        queue.async {
            let status = determine(bundleID, true)
            pendingRequests.finish(bundleID)
            fputs("[meeting-monitor] browser_automation_prompt app=\(bundleID) status=\(status)\n", stderr)
        }
    }

    private static let pending = PendingRequests()
    private static let promptQueue = DispatchQueue(
        label: "com.muesli.browser-automation-prompt",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static func determine(bundleID: String, askUserIfNeeded: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        return AEDeterminePermissionToAutomateTarget(
            target.aeDesc, typeWildCard, typeWildCard, askUserIfNeeded
        )
    }

    final class PendingRequests: @unchecked Sendable {
        private let lock = NSLock()
        private var bundleIDs: Set<String> = []

        func contains(_ bundleID: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return bundleIDs.contains(bundleID)
        }

        func begin(_ bundleID: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return bundleIDs.insert(bundleID).inserted
        }

        func finish(_ bundleID: String) {
            lock.lock()
            bundleIDs.remove(bundleID)
            lock.unlock()
        }
    }
}
