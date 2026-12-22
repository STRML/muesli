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

    static func read(_ store: DictationStore, afterLine: Int64) throws -> LiveMeetingPayload {
        guard let id = try store.currentLiveMeetingID() else { return .init(state: .none) }
        guard !CLIPrivacy.isPrivate(store, id: id) else { return .init(state: .isPrivate) }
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
    @Option(name: .long, help: "Return only lines written after the line with this id.") var afterLine: Int64 = 0

    func run() throws {
        guard afterLine >= 0 else {
            throw CLIError.invalidInput("--after-line must be zero or greater.", fix: "Pass the id of the last line you read.")
        }
        let context = CLIContext(options: global)
        try ensureDatabaseAvailable(context, command: "muesli-cli meetings live")
        let (payload, warnings) = try withMigration(context) {
            try LiveMeetingPayload.read(context.store, afterLine: afterLine)
        }
        emitSuccess(command: "muesli-cli meetings live", data: payload, dbPath: context.databaseURL, warnings: warnings)
    }
}
