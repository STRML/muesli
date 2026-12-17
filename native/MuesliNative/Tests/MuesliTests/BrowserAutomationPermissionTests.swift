import ApplicationServices
import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("Browser automation permission")
struct BrowserAutomationPermissionTests {
    @Test("macOS statuses map to the four consent states")
    func statusMapping() {
        #expect(BrowserAutomationPermission.state(forStatus: noErr) == .granted)
        #expect(BrowserAutomationPermission.state(forStatus: OSStatus(errAEEventNotPermitted)) == .denied)
        #expect(BrowserAutomationPermission.state(forStatus: OSStatus(errAEEventWouldRequireUserConsent)) == .undetermined)
        #expect(BrowserAutomationPermission.state(forStatus: OSStatus(procNotFound)) == .unavailable)
    }

    @Test("state short-circuits to undetermined while a consent prompt is pending for that browser")
    func stateShortCircuitsWhilePromptIsPending() {
        let pending = BrowserAutomationPermission.PendingRequests()
        let promptEntered = DispatchSemaphore(value: 0)
        let releasePrompt = DispatchSemaphore(value: 0)
        let promptFinished = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "test.browser-automation-prompt")

        let promptCountLock = NSLock()
        var promptCalls = 0
        BrowserAutomationPermission.requestOnce(
            bundleID: "company.thebrowser.Browser",
            pendingRequests: pending,
            queue: queue
        ) { _, askUserIfNeeded in
            #expect(askUserIfNeeded == true)
            promptCountLock.withLock { promptCalls += 1 }
            promptEntered.signal()
            releasePrompt.wait()
            return noErr
        }

        #expect(promptEntered.wait(timeout: .now() + 2) == .success)

        // Duplicate requestOnce while pending must not enqueue a second prompt.
        BrowserAutomationPermission.requestOnce(
            bundleID: "company.thebrowser.Browser",
            pendingRequests: pending,
            queue: queue
        ) { _, _ in
            promptCountLock.withLock { promptCalls += 1 }
            return noErr
        }

        // state() for the pending browser must not call determine() (which can block in tccd).
        var probeCalls = 0
        let whilePending = BrowserAutomationPermission.state(
            bundleID: "company.thebrowser.Browser",
            pendingRequests: pending
        ) { _, _ in
            probeCalls += 1
            return noErr
        }
        #expect(whilePending == .undetermined)
        #expect(probeCalls == 0)

        // Another browser is unaffected and still queries determine().
        let otherBrowser = BrowserAutomationPermission.state(
            bundleID: "com.google.Chrome",
            pendingRequests: pending
        ) { _, askUserIfNeeded in
            #expect(askUserIfNeeded == false)
            probeCalls += 1
            return noErr
        }
        #expect(otherBrowser == .granted)
        #expect(probeCalls == 1)

        // Once the prompt finishes, state() queries determine() again.
        releasePrompt.signal()
        queue.async { promptFinished.signal() }
        #expect(promptFinished.wait(timeout: .now() + 2) == .success)

        let afterPrompt = BrowserAutomationPermission.state(
            bundleID: "company.thebrowser.Browser",
            pendingRequests: pending
        ) { _, _ in
            probeCalls += 1
            return noErr
        }
        #expect(afterPrompt == .granted)
        #expect(probeCalls == 2)
        #expect(promptCountLock.withLock { promptCalls } == 1)
    }
}
