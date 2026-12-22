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
        let time: String
        let speaker: String
        let startSeconds: Double
        let endSeconds: Double
        let text: String
    }

    let state: State
    var meeting: Meeting?
    var throughSeconds: Double?
    var lines: [Line] = []

    static func read(_ store: DictationStore, sinceSeconds: Double) throws -> LiveMeetingPayload {
        guard let id = try store.currentLiveMeetingID() else { return .init(state: .none) }
        guard !CLIPrivacy.isPrivate(store, id: id) else { return .init(state: .isPrivate) }
        guard let live = try store.liveMeetingTranscript(id: id, sinceSeconds: sinceSeconds) else {
            return .init(state: .none)
        }
        // The user can mark the meeting private while the transcript is being read.
        guard !CLIPrivacy.isPrivate(store, id: id) else { return .init(state: .isPrivate) }
        return .init(
            state: .live,
            meeting: .init(id: live.meetingID, title: live.title, startTime: live.startTime, status: live.status.rawValue),
            throughSeconds: live.throughSeconds,
            lines: live.entries.map {
                .init(time: $0.timestampLabel, speaker: $0.speaker, startSeconds: $0.startSeconds, endSeconds: $0.endSeconds, text: $0.text)
            }
        )
    }
}

struct MeetingsLiveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "live", abstract: "Read the transcript of the meeting being recorded now.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Return only lines that end after this many seconds of audio.") var sinceSeconds: Double = 0

    func run() throws {
        guard sinceSeconds >= 0 else {
            throw CLIError.invalidInput("--since-seconds must be zero or greater.", fix: "Pass the endSeconds of the last line you read.")
        }
        let context = CLIContext(options: global)
        try ensureDatabaseAvailable(context, command: "muesli-cli meetings live")
        let (payload, warnings) = try withMigration(context) {
            try LiveMeetingPayload.read(context.store, sinceSeconds: sinceSeconds)
        }
        emitSuccess(command: "muesli-cli meetings live", data: payload, dbPath: context.databaseURL, warnings: warnings)
    }
}
