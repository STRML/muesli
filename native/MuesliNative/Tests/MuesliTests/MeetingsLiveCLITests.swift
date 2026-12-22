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

    @Test("returns only the lines written after the cursor, in the order they were written")
    func readsNewLines() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Bakery supplier", calendarEventID: nil, startTime: Date())
        try store.appendLiveTranscriptCheckpoints(meetingID: id, entries: [line("first", 0, 5), line("second", 20, 60)])
        let all = try LiveMeetingPayload.read(store, afterLine: 0)
        #expect(all.state == .live)
        #expect(all.meeting?.id == id)
        #expect(all.meeting?.title == "Bakery supplier")
        #expect(all.lines.map(\.text) == ["first", "second"])
        let last = try #require(all.lines.last?.id)
        #expect(try LiveMeetingPayload.read(store, afterLine: last).lines.isEmpty)

        // The microphone track can be transcribed after the other side's later words.
        try store.appendLiveTranscriptCheckpoints(meetingID: id, entries: [line("late", 21, 29, speaker: "You")])
        let reader = DictationStore(databaseURL: store.resolvedDatabaseURL, readOnly: true)
        #expect(try LiveMeetingPayload.read(reader, afterLine: last).lines.map(\.text) == ["late"])
    }

    @Test("a private meeting reports its state and nothing else")
    func withholdsPrivateMeeting() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Secret title", calendarEventID: nil, startTime: Date())
        try store.appendLiveTranscriptCheckpoints(meetingID: id, entries: [line("secret words", 0, 5)])
        try store.setMeetingPrivate(id: id, isPrivate: true)
        let payload = try LiveMeetingPayload.read(store, afterLine: 0)
        #expect(payload.state == .isPrivate)
        let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        #expect(!json.contains("ecret"))
        #expect(!json.contains("meeting"))
    }

    @Test("a recording abandoned by a crash is not live")
    func ignoresAbandonedRecording() throws {
        let store = try makeStore()
        _ = try store.createLiveMeeting(title: "Old", calendarEventID: nil, startTime: Date().addingTimeInterval(-3600))
        #expect(try LiveMeetingPayload.read(store, afterLine: 0).state == .none)
    }

    @Test("a long meeting stays live while transcript keeps arriving")
    func longMeetingStaysLive() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Long", calendarEventID: nil, startTime: Date().addingTimeInterval(-7200))
        try store.appendLiveTranscriptCheckpoints(meetingID: id, entries: [line("still talking", 7190, 7198)])
        #expect(try LiveMeetingPayload.read(store, afterLine: 0).meeting?.id == id)
    }

    @Test("asking about one meeting never reads another, and still reports its privacy after it ends")
    func followsOneMeeting() throws {
        let store = try makeStore()
        let start = Date()
        let first = try store.createLiveMeeting(title: "First", calendarEventID: nil, startTime: start)
        try store.completeLiveMeeting(
            id: first, title: "First", calendarEventID: nil, startTime: start, endTime: start.addingTimeInterval(60),
            rawTranscript: "before", formattedNotes: "", micAudioPath: nil, systemAudioPath: nil
        )
        let second = try store.createLiveMeeting(title: "Second", calendarEventID: nil, startTime: start.addingTimeInterval(1))
        try store.appendLiveTranscriptCheckpoints(meetingID: second, entries: [line("for the second", 0, 5)])

        let ended = try LiveMeetingPayload.read(store, meeting: first, afterLine: 0)
        #expect(ended.state == .none)
        #expect(ended.lines.isEmpty)
        #expect(try LiveMeetingPayload.read(store, meeting: second, afterLine: 0).lines.count == 1)
        try store.setMeetingPrivate(id: first, isPrivate: true)
        #expect(try LiveMeetingPayload.read(store, meeting: first, afterLine: 0).state == .isPrivate)
    }

    @Test("an old meeting that is resumed is live before its first new line")
    func resumedMeetingIsLive() throws {
        let store = try makeStore()
        let start = Date().addingTimeInterval(-7200)
        let id = try store.createLiveMeeting(title: "Resumed", calendarEventID: nil, startTime: start)
        try store.completeLiveMeeting(
            id: id, title: "Resumed", calendarEventID: nil, startTime: start, endTime: start.addingTimeInterval(60),
            rawTranscript: "before", formattedNotes: "", micAudioPath: nil, systemAudioPath: nil
        )
        #expect(try LiveMeetingPayload.read(store, afterLine: 0).state == .none)
        _ = try store.prepareMeetingForResume(id: id)
        #expect(try LiveMeetingPayload.read(store, afterLine: 0).meeting?.id == id)
    }

    @Test("a bundled CLI reads its own app's data, also through a symlink")
    func readsItsOwnApp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-lane-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let binaries = root.appendingPathComponent("MuesliDev.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        let cli = binaries.appendingPathComponent("muesli-cli")
        try Data().write(to: cli)
        let info = ["CFBundleIdentifier": "test.lane", "MuesliSupportDirectoryName": "MuesliDev"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: root.appendingPathComponent("MuesliDev.app/Contents/Info.plist"))
        let link = root.appendingPathComponent("muesli-cli")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: cli)

        #expect(AppLane.defaultSupportDirectoryURL(executable: cli).lastPathComponent == "MuesliDev")
        #expect(AppLane.defaultSupportDirectoryURL(executable: link).lastPathComponent == "MuesliDev")
        #expect(AppLane.defaultSupportDirectoryURL(executable: root.appendingPathComponent("bin/muesli-cli")).lastPathComponent == "Muesli")
    }

    @Test("the command is discoverable and rejects a negative cursor")
    func surface() throws {
        #expect(MuesliCLI.specPayload().commands.contains { $0.name == "meetings live" })
        #expect(throws: CLIError.self) { try MeetingsLiveCommand.parse(["--after-line=-1"]).run() }
    }
}
