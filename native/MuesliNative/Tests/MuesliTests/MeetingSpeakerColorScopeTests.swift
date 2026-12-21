import AppKit
import Foundation
import MuesliCore
import SwiftUI
import Testing
@testable import MuesliNativeApp

/// Drives `MeetingSpeakerColorScope` through a hosted (never shown) view: the roster it puts in
/// the environment must follow the meeting's saved participants and, while it records, the live bar.
@MainActor
@Suite("Meeting speaker color scope", .serialized)
struct MeetingSpeakerColorScopeTests {
    private final class RosterBox {
        var roster: SpeakerColorRoster?
    }

    private struct RosterProbe: View {
        let box: RosterBox
        @Environment(\.speakerColorRoster) private var roster

        var body: some View {
            Color.clear.onChange(of: roster, initial: true) { _, roster in box.roster = roster }
        }
    }

    /// Runs the main run loop for SwiftUI and yields the main actor so the scope's task can load.
    private func pump(_ hosting: NSView, until condition: () -> Bool) async throws {
        for _ in 0..<80 where !condition() {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    @Test("the roster follows saved participants, then the live bar while recording")
    func rosterFollowsSavedAndLiveNames() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("speaker-color-scope-\(UUID())")
        let store = DictationStore(databaseURL: directory.appendingPathComponent("test.db"))
        try store.migrateIfNeeded()
        let meetingID = try store.createLiveMeeting(title: "Weekly", calendarEventID: nil, startTime: Date())
        let saved = ["Alex Lindqvist", "Dana Hosie", "Frankie Chen"]
        for (offset, name) in saved.enumerated() {
            try store.attachMeetingParticipant(
                meetingID: meetingID,
                participant: MeetingParticipantDraft(participantIdentifier: "manual:\(offset)", displayName: name)
            )
        }
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store,
            configStore: makeTestConfigStore(supportDirectory: directory)
        )
        let appState = controller.appState
        let loaded = try await controller.meetingParticipants(meetingID: meetingID)
        #expect(loaded.count == saved.count)

        let box = RosterBox()
        let view = RosterProbe(box: box)
            .modifier(MeetingSpeakerColorScope(meetingID: meetingID, controller: controller, appState: appState))
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: 40, height: 40)

        let savedRoster = SpeakerColorRoster(names: saved)
        try await pump(hosting) { box.roster == savedRoster }
        #expect(box.roster == savedRoster, "\(String(describing: box.roster))")

        appState.liveMeetingTranscriptOwnerID = meetingID
        let typo = try appState.liveMeetingSpeakerStore.addSpeaker(name: "Frankie Okafor")
        let liveRoster = savedRoster.extended(with: ["Frankie Okafor"])
        #expect(liveRoster != savedRoster)
        try await pump(hosting) { box.roster == liveRoster }
        #expect(box.roster == liveRoster, "\(String(describing: box.roster))")

        // Removing an unspoken entry frees its swatch while keeping existing people on theirs.
        #expect(appState.liveMeetingSpeakerStore.removeUnspokenEntry(typo.id) != nil)
        try await pump(hosting) { box.roster == savedRoster }
        #expect(box.roster == savedRoster, "\(String(describing: box.roster))")
    }

    @Test("two email-only participants sharing a local part keep distinct colors in the scope")
    func scopeSeparatesEmailsSharingLocalPart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("speaker-color-emails-\(UUID())")
        let store = DictationStore(databaseURL: directory.appendingPathComponent("test.db"))
        try store.migrateIfNeeded()
        let meetingID = try store.createLiveMeeting(title: "Email call", calendarEventID: nil, startTime: Date())
        for email in ["pat@example.com", "pat@example.org"] {
            try store.attachMeetingParticipant(
                meetingID: meetingID,
                participant: MeetingParticipantDraft(
                    participantIdentifier: "email:\(email)",
                    displayName: email,
                    emailAddress: email
                )
            )
        }
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store,
            configStore: makeTestConfigStore(supportDirectory: directory)
        )
        let box = RosterBox()
        let view = RosterProbe(box: box)
            .modifier(MeetingSpeakerColorScope(meetingID: meetingID, controller: controller, appState: controller.appState))
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: 40, height: 40)

        let expected = SpeakerColorRoster(names: ["pat@example.com", "pat@example.org"])
        try await pump(hosting) { box.roster == expected }
        let roster = try #require(box.roster)
        #expect(roster.color(for: "pat@example.com") != roster.color(for: "pat@example.org"))
    }
}
