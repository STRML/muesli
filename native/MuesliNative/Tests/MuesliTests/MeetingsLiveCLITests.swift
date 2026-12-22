import Foundation
import Testing
import MuesliCore
@testable import MuesliCLI

@Suite("muesli-cli meetings live")
struct MeetingsLiveCLITests {
    private func makeStore() throws -> DictationStore {
        let store = DictationStore(databaseURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("live-cli-\(UUID()).db"))
        try store.migrateIfNeeded()
        return store
    }

    private func line(_ text: String, _ start: Double, _ end: Double, speaker: String = "Others") -> LiveTranscriptCheckpointEntry {
        .init(timestampLabel: "10:00:00", speaker: speaker, startSeconds: start, endSeconds: end, text: text)
    }

    @Test("returns only the lines that end after the cursor, oldest first")
    func readsNewLines() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Bakery supplier", calendarEventID: nil, startTime: Date())
        try store.appendLiveTranscriptCheckpoints(meetingID: id, entries: [
            line("third", 20, 25), line("first", 0, 5), line("second", 5, 12, speaker: "You"),
        ])
        let all = try LiveMeetingPayload.read(store, sinceSeconds: 0)
        #expect(all.state == .live)
        #expect(all.meeting?.id == id)
        #expect(all.meeting?.title == "Bakery supplier")
        #expect(all.lines.map(\.text) == ["first", "second", "third"])
        #expect(try LiveMeetingPayload.read(store, sinceSeconds: 12).lines.map(\.text) == ["third"])
        let caughtUp = try LiveMeetingPayload.read(store, sinceSeconds: 25)
        #expect(caughtUp.lines.isEmpty)
        #expect(caughtUp.throughSeconds == 25)
    }

    @Test("a private meeting reports its state and nothing else")
    func withholdsPrivateMeeting() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Secret title", calendarEventID: nil, startTime: Date())
        try store.appendLiveTranscriptCheckpoints(meetingID: id, entries: [line("secret words", 0, 5)])
        try store.setMeetingPrivate(id: id, isPrivate: true)
        let payload = try LiveMeetingPayload.read(store, sinceSeconds: 0)
        #expect(payload.state == .isPrivate)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        #expect(!json.contains("ecret"))
        #expect(!json.contains("meeting"))
        #expect(!json.contains("throughSeconds"))
    }

    @Test("a recording abandoned by a crash is not live")
    func ignoresAbandonedRecording() throws {
        let store = try makeStore()
        _ = try store.createLiveMeeting(title: "Old", calendarEventID: nil, startTime: Date().addingTimeInterval(-3600))
        #expect(try LiveMeetingPayload.read(store, sinceSeconds: 0).state == .none)
    }

    @Test("a long meeting stays live while transcript keeps arriving")
    func longMeetingStaysLive() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Long", calendarEventID: nil, startTime: Date().addingTimeInterval(-7200))
        try store.appendLiveTranscriptCheckpoints(meetingID: id, entries: [line("still talking", 7190, 7198)])
        #expect(try LiveMeetingPayload.read(store, sinceSeconds: 0).meeting?.id == id)
    }

    @Test("the command is discoverable and rejects a negative cursor")
    func surface() throws {
        #expect(MuesliCLI.specPayload().commands.contains { $0.name == "meetings live" })
        #expect(throws: CLIError.self) { try MeetingsLiveCommand.parse(["--since-seconds=-1"]).run() }
    }
}
