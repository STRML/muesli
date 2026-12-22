import ArgumentParser
import Foundation
import MuesliCore

struct LiveMeetingPayload: Encodable {
    enum State: String, Encodable {
        case live, none
        /// Nothing about the meeting is reported, not even its ID or title.
        case isPrivate = "private"
    }

    struct Meeting: Encodable {
        let id: Int64
        let title: String
        let startTime: String
        let status: String
    }

    struct Line: Encodable {
        let id: Int64
        let time: String
        let speaker: String
        let startSeconds: Double
        let endSeconds: Double
        let text: String
    }

    let state: State
    var meeting: Meeting?
    var lines: [Line] = []

    /// With `meeting`, reports on that meeting alone, also after it ends: `isPrivate` if it is private now, `live` while
    /// it records, else `none`. Another meeting's transcript is never read.
    static func read(_ store: DictationStore, meeting: Int64? = nil, afterLine: Int64) throws -> LiveMeetingPayload {
        let current = try store.currentLiveMeetingID()
        guard let id = meeting ?? current else { return .init(state: .none) }
        guard !CLIPrivacy.isPrivate(store, id: id) else { return .init(state: .isPrivate) }
        guard id == current else { return .init(state: .none) }
        guard let live = try store.liveMeetingTranscript(id: id, afterLine: afterLine) else {
            return .init(state: .none)
        }
        // The user can mark the meeting private while the transcript is being read.
        guard !CLIPrivacy.isPrivate(store, id: id) else { return .init(state: .isPrivate) }
        return .init(
            state: .live,
            meeting: .init(id: live.meetingID, title: live.title, startTime: live.startTime, status: live.status.rawValue),
            lines: live.lines.map { line in
                let entry = line.entry
                return .init(id: line.id, time: entry.timestampLabel, speaker: entry.speaker, startSeconds: entry.startSeconds, endSeconds: entry.endSeconds, text: entry.text)
            }
        )
    }
}

struct MeetingsLiveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "live", abstract: "Read the transcript of the meeting being recorded now.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Report on this meeting only, by id, also after it ends.") var meeting: Int64?
    @Option(name: .long, help: "Return only lines written after the line with this id.") var afterLine: Int64 = 0

    func run() throws {
        guard afterLine >= 0 else {
            throw CLIError.invalidInput("--after-line must be zero or greater.", fix: "Pass the id of the last line you read.")
        }
        let context = CLIContext(options: global)
        try ensureDatabaseAvailable(context, command: "muesli-cli meetings live")
        // Polled while the app records, so it only reads: a migration rebuilds indexes the app is writing through.
        let store = DictationStore(databaseURL: context.databaseURL, readOnly: true)
        let payload = try LiveMeetingPayload.read(store, meeting: meeting, afterLine: afterLine)
        emitSuccess(command: "muesli-cli meetings live", data: payload, dbPath: context.databaseURL)
    }
}
