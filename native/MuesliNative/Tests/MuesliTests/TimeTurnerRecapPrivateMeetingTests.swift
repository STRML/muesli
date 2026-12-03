import Foundation
import Testing
import MuesliCore
@testable import MuesliCLI
@testable import MuesliNativeApp

/// Time Turner recaps and `muesli-cli history` expose meeting and saved-chat excerpts.
/// A private meeting (or a saved chat about one) reaches a recap backend only when trusted,
/// and never leaves through CLI history commands.
@Suite("Time Turner recaps and private meetings")
struct TimeTurnerRecapPrivateMeetingTests {
    private let privateMarker = "quokka-private-marker"
    private let folderMarker = "numbat-folder-private-marker"
    private let publicMarker = "wombat-public-marker"
    private let now = Date()
    private var interval: DateInterval { Calendar.current.dateInterval(of: .day, for: now)! }

    private struct Fixture {
        let root: URL
        let store: DictationStore
        var databaseURL: URL { store.resolvedDatabaseURL }
        let privateID: Int64
        let folderPrivateID: Int64
        let publicID: Int64
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recap-private-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = DictationStore(databaseURL: root.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        func meeting(_ title: String, _ text: String) throws -> Int64 {
            try store.insertMeeting(title: title, calendarEventID: nil, startTime: now, endTime: now.addingTimeInterval(60),
                rawTranscript: "[00:00:05] zanzibar \(text) budget review.", formattedNotes: "zanzibar \(text)",
                micAudioPath: nil, systemAudioPath: nil)
        }
        let privateID = try meeting("Merger", privateMarker)
        try store.setMeetingPrivate(id: privateID, isPrivate: true)
        let folder = try store.createFolder(name: "Legal")
        let folderPrivateID = try meeting("Settlement", folderMarker)
        try store.moveMeeting(id: folderPrivateID, toFolder: folder)
        try store.setFolderPrivate(id: folder, isPrivate: true)
        let publicID = try meeting("Standup", publicMarker)
        return Fixture(root: root, store: store, privateID: privateID, folderPrivateID: folderPrivateID, publicID: publicID)
    }

    /// A finished saved chat about one meeting; chats about a private meeting are private too.
    @discardableResult
    private func savedChat(_ f: Fixture, meetingID: Int64, title: String, answer: String) throws -> UUID {
        let chats = MeetingChatStore(databaseURL: f.databaseURL)
        let scope = MeetingChatScope(selection: .meetings([meetingID]))
        let session = try chats.createSession(scope: scope, title: title)
        let turn = try chats.beginTurn(sessionID: session.id, question: "zanzibar summary", scope: scope, provider: "test", model: "test")
        let snapshot = try #require(try chats.sourceSnapshots(scope: scope).first)
        #expect(try chats.finishTurn(turnID: turn.id, answer: answer, citations: [],
            dependencies: [.init(meetingID: meetingID, revision: snapshot.revision)]))
        return session.id
    }

    private func trusted(_ config: AppConfig) -> AppConfig {
        var config = config
        config.privateTrustedBackends = [PrivateMeetingPolicy.effectiveBackend(of: config.timeTurnerGenerationConfig)]
        return config
    }

    /// Runs one recap generation and returns every request the backend received.
    @MainActor private func requests(_ f: Fixture, config: AppConfig) async throws -> [String] {
        let generator = RecapRequestSpy()
        let model = TimeTurnerRecapModel()
        model.generate(day: now, root: nil, databaseURL: f.databaseURL, config: config, generator: generator,
            template: .resumeWork, skillPrompt: "What happened today?")
        for _ in 0..<300 {
            if !model.isGenerating { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.isGenerating)
        let sent = await generator.requests
        #expect(!sent.isEmpty)
        return sent
    }

    // MARK: - Opening sample

    @MainActor @Test func untrustedRecapBackendNeverSeesPrivateMeetings() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let sent = try await requests(f, config: AppConfig()).joined(separator: "\n")
        #expect(sent.contains(publicMarker))
        #expect(!sent.contains(privateMarker))
        #expect(!sent.contains(folderMarker))
    }

    @MainActor @Test func trustedRecapBackendSeesPrivateMeetings() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let sent = try await requests(f, config: trusted(AppConfig())).joined(separator: "\n")
        #expect(sent.contains(publicMarker))
        #expect(sent.contains(privateMarker))
        #expect(sent.contains(folderMarker))
    }

    /// Trust follows the backend the recap actually calls, not the meeting summary backend.
    @MainActor @Test func trustingTheMeetingBackendDoesNotCoverAnUntrustedRecapOverride() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        var config = trusted(AppConfig())
        config.recapModelSelection = .init(backend: MeetingSummaryBackendOption.ollama.backend, model: "synthetic-local")
        #expect(!PrivateMeetingPolicy.allowsBackend(config.timeTurnerGenerationConfig))
        let sent = try await requests(f, config: config).joined(separator: "\n")
        #expect(sent.contains(publicMarker))
        #expect(!sent.contains(privateMarker))
    }

    @MainActor @Test func untrustedRecapBackendNeverSeesSavedChatsAboutPrivateMeetings() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try savedChat(f, meetingID: f.privateID, title: "Private chat", answer: "zanzibar chat \(privateMarker)")
        try savedChat(f, meetingID: f.publicID, title: "Public chat", answer: "zanzibar chat \(publicMarker)-chat")
        var config = AppConfig(); config.recapIncludeMeetings = false; config.recapIncludeChat = true
        let untrusted = try await requests(f, config: config).joined(separator: "\n")
        #expect(untrusted.contains(publicMarker + "-chat"))
        #expect(!untrusted.contains(privateMarker))
        let allowed = try await requests(f, config: trusted(config)).joined(separator: "\n")
        #expect(allowed.contains(privateMarker))
    }

    // MARK: - search_history tool

    @Test func searchToolNeverReturnsPrivateMeetingsToAnUntrustedBackend() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        func excerpts(_ config: AppConfig) throws -> String {
            let search = TimeTurnerRecapSearch(access: .init(databaseURL: f.databaseURL, screenRoot: nil),
                interval: interval, config: config.timeTurnerGenerationConfig, meetingScope: nil)
            return try search.results(for: .init(kind: .meeting, phrase: "zanzibar")).map(\.excerpt).joined(separator: "\n")
        }
        let untrusted = try excerpts(AppConfig())
        #expect(untrusted.contains(publicMarker))
        #expect(!untrusted.contains(privateMarker))
        #expect(!untrusted.contains(folderMarker))
        #expect(try excerpts(trusted(AppConfig())).contains(privateMarker))
    }

    @Test func searchToolNeverReturnsSavedChatsAboutPrivateMeetingsToAnUntrustedBackend() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try savedChat(f, meetingID: f.privateID, title: "Private chat", answer: "zanzibar chat \(privateMarker)")
        try savedChat(f, meetingID: f.publicID, title: "Public chat", answer: "zanzibar chat \(publicMarker)")
        func excerpts(_ config: AppConfig) throws -> String {
            var config = config; config.recapIncludeChat = true
            let search = TimeTurnerRecapSearch(access: .init(databaseURL: f.databaseURL, screenRoot: nil),
                interval: interval, config: config.timeTurnerGenerationConfig, meetingScope: nil)
            return try search.results(for: .init(kind: .chat, phrase: "zanzibar")).map(\.excerpt).joined(separator: "\n")
        }
        let untrusted = try excerpts(AppConfig())
        #expect(untrusted.contains(publicMarker))
        #expect(!untrusted.contains(privateMarker))
        #expect(try excerpts(trusted(AppConfig())).contains(privateMarker))
    }

    // MARK: - Source revalidation & recap-via-chat privacy

    /// A source cited while a trusted backend ran stays private. It must not pass the checks
    /// that guard every later request to an untrusted backend, even with an unchanged revision.
    @Test func privateSourcesFailRevalidationForAnUntrustedBackend() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try savedChat(f, meetingID: f.privateID, title: "Private chat", answer: "zanzibar chat \(privateMarker)")
        let sampled = try MuesliHistoryAccess(databaseURL: f.databaseURL, screenRoot: nil)
            .sample(interval: interval, kinds: [.meetings, .chat], excludePrivateMeetings: false)
        var config = AppConfig(); config.recapIncludeChat = true
        let sources = try TimeTurnerRecap.packet(captures: [], passages: sampled.meetings, history: sampled.history,
            interval: interval, config: config).sources
        let privateMeeting = sources.filter { $0.meeting?.meetingID == f.privateID }
        let privateChat = sources.filter { $0.history?.kind == .chat }
        let publicMeeting = sources.filter { $0.meeting?.meetingID == f.publicID }
        #expect(!privateMeeting.isEmpty && !privateChat.isEmpty && !publicMeeting.isEmpty)
        for group in [privateMeeting, privateChat] {
            #expect(try TimeTurnerRecap.sourcesAreCurrent(group, root: nil, databaseURL: f.databaseURL))
            #expect(try !TimeTurnerRecap.sourcesAreCurrent(group, root: nil, databaseURL: f.databaseURL, excludePrivateMeetings: true))
        }
        #expect(try TimeTurnerRecap.sourcesAreCurrent(publicMeeting, root: nil, databaseURL: f.databaseURL, excludePrivateMeetings: true))
    }

    @Test func chatAndHistoryDependenciesTrackRecapsCitingPrivateChats() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let privateChatID = try savedChat(f, meetingID: f.privateID, title: "Private chat", answer: "zanzibar \(privateMarker)")
        let sampled = try MuesliHistoryAccess(databaseURL: f.databaseURL, screenRoot: nil)
            .sample(interval: interval, kinds: [.chat], excludePrivateMeetings: false)
        let privateChatSource = try #require(sampled.history.first { $0.id == privateChatID.uuidString })
        let recapSource = TimeTurnerRecapSource(
            id: "R1", title: "Private chat", date: now, excerpt: privateChatSource.text,
            capture: nil, meeting: nil, history: privateChatSource
        )
        let recap = SavedTimeTurnerRecap(
            version: 1, dayStart: interval.start, dayEnd: interval.end, timeZone: TimeZone.current.identifier,
            generatedAt: now, provider: "Custom LLM", model: "local",
            insights: [TimeTurnerRecapInsight(section: .followUps, text: "Follow up on \(privateMarker)", sources: ["R1"], action: "Follow up on \(privateMarker)")],
            sources: [recapSource], includedInputs: [.chat], inputFingerprint: "fp-private-chat-recap"
        )
        let recapStore = try TimeTurnerRecapStore(databaseURL: f.databaseURL)
        try recapStore.save(recap)

        // taskContext hides todos from the private recap for untrusted backends without deleting the recap.
        #expect(try recapStore.taskContext(root: nil, databaseURL: f.databaseURL, excludePrivateMeetings: true).isEmpty)
        #expect(try recapStore.taskContext(root: nil, databaseURL: f.databaseURL, excludePrivateMeetings: false).count == 1)
        #expect(try recapStore.load(key: recap.key) != nil)

        // A chat turn that depends on that recap is flagged private by both MeetingChatStore and DictationStore.
        let chats = MeetingChatStore(databaseURL: f.databaseURL)
        let general = try chats.createSession(scope: MeetingChatScope(selection: .all), title: "Recap reader")
        let turn = try chats.beginTurn(sessionID: general.id, question: "Recap?", scope: MeetingChatScope(selection: .all), provider: "test", model: "test")
        try chats.recordHistory([.init(kind: "recap", id: recap.key, parent: recap.key)], turn: turn) { true }
        let privateMeetings = try f.store.privateMeetingIDs()
        let privateChats = try f.store.privateChatSessionIDs()
        #expect(privateChats.contains(privateChatID.uuidString))
        #expect(privateChats.contains(general.id.uuidString))
        #expect(try chats.hasPrivateHistoryDependency(
            turnID: turn.id,
            privateMeetingIDs: privateMeetings,
            privateChatSessionIDs: privateChats
        ))
    }

    // MARK: - CLI history commands

    /// The CLI serves external agents, and agents never read private meetings or chats about them.
    @Test func cliHistorySampleAndReadWithholdPrivateMeetingsAndChats() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let privateChatID = try savedChat(f, meetingID: f.privateID, title: "Private chat", answer: "zanzibar \(privateMarker)")
        let publicChatID = try savedChat(f, meetingID: f.publicID, title: "Public chat", answer: "zanzibar \(publicMarker)")

        let access = MuesliHistoryAccess(databaseURL: f.databaseURL, screenRoot: nil)
        // Default fails closed, matching CLI behavior.
        let excludedDefault = try access.sample(interval: interval, kinds: [.meetings, .chat])
        #expect(Set(excludedDefault.meetings.map(\.meetingID)) == [f.publicID])
        #expect(Set(excludedDefault.history.map(\.id)) == [publicChatID.uuidString])

        let all = try access.sample(interval: interval, kinds: [.meetings, .chat], excludePrivateMeetings: false)
        #expect(Set(all.meetings.map(\.meetingID)) == [f.privateID, f.folderPrivateID, f.publicID])
        #expect(Set(all.history.map(\.id)) == [privateChatID.uuidString, publicChatID.uuidString])

        // `muesli-cli history read chat <id>` withholds private chats and serves public ones.
        #expect(try HistoryRead.readSource(kind: .chat, id: privateChatID.uuidString, databaseURL: f.databaseURL) == nil)
        #expect(try HistoryRead.readSource(kind: .chat, id: publicChatID.uuidString, databaseURL: f.databaseURL)?.id == publicChatID.uuidString)
    }
}

private actor RecapRequestSpy: MeetingTextGenerating {
    var requests: [String] = []
    func generate(_ request: MeetingTextGenerationRequest) async throws -> String {
        requests.append(request.system + "\n" + request.user)
        return request.user.contains("USER-SELECTED TEMPLATE") ? #"{"answer":"","sources":[]}"# : #"{"insights":[]}"#
    }
}
