import Foundation
import MuesliCore
@testable import MuesliNativeApp
import SQLite3
import Testing

@Suite("Meeting participants", .serialized)
struct MeetingParticipantStoreTests {
    private func makeStore() throws -> DictationStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-participants-\(UUID().uuidString).db")
        let store = DictationStore(databaseURL: url)
        try store.migrateIfNeeded()
        return store
    }

    private func makeMeeting(in store: DictationStore, title: String = "Participants") throws -> Int64 {
        let start = Date(timeIntervalSince1970: 1_775_000_000)
        return try store.insertMeeting(
            title: title,
            calendarEventID: nil,
            startTime: start,
            endTime: start.addingTimeInterval(60),
            rawTranscript: "",
            formattedNotes: "",
            micAudioPath: nil,
            systemAudioPath: nil
        )
    }

    private func participant(
        _ identifier: String,
        name: String,
        email: String? = nil
    ) -> MeetingParticipantDraft {
        MeetingParticipantDraft(
            participantIdentifier: identifier,
            displayName: name,
            emailAddress: email
        )
    }

    @Test("People search finds a surname through the existing meeting index")
    func peopleSearchBySurname() throws {
        let store = try makeStore()
        let id = try makeMeeting(in: store)
        try store.attachMeetingParticipant(meetingID: id, participant: participant("contact:alice", name: "Alice Example", email: "alice@example.test"))
        _ = try GlobalSearchIndex(databaseURL: store.databasePath())
        #expect(try store.searchMeetingPeople(query: "Exam").map(\.displayName) == ["Alice Example"])
        #expect(try store.searchMeetingPeople(query: "missing").isEmpty)
        try store.removeMeetingParticipant(meetingID: id, participantIdentifier: "contact:alice")
        #expect(try store.searchMeetingPeople(query: "Exam").isEmpty)
    }

    @Test("Related meetings use stable identities and ignore suppressed participants")
    func relatedMeetings() throws {
        let store = try makeStore()
        let first = try makeMeeting(in: store, title: "First")
        let second = try makeMeeting(in: store, title: "Second")
        let unrelated = try makeMeeting(in: store, title: "Different Alex")
        try store.attachMeetingParticipant(meetingID: first, participant: participant("contact:alex", name: "Alex"))
        try store.attachMeetingParticipant(meetingID: second, participant: participant("contact:alex", name: "Alex"))
        try store.attachMeetingParticipant(meetingID: unrelated, participant: participant("contact:other", name: "Alex"))
        #expect(try store.relatedMeetings(meetingID: first).map(\.meetingID) == [second])
        try store.removeMeetingParticipant(meetingID: second, participantIdentifier: "contact:alex")
        #expect(try store.relatedMeetings(meetingID: first).isEmpty)
    }

    @Test("Exact email duplicates require confirmation and merges can be undone")
    func multipleContactEmails() throws {
        let store = try makeStore()
        let first = try makeMeeting(in: store, title: "Work")
        let second = try makeMeeting(in: store, title: "Personal")
        try store.attachCalendarMeetingParticipants(meetingID: first, participants: [participant("email:work@example.test", name: "Alex", email: "work@example.test")])
        try store.attachCalendarMeetingParticipants(meetingID: second, participants: [participant("email:home@example.test", name: "Alex", email: "home@example.test")])
        try store.attachMeetingParticipant(meetingID: first, participant: .init(participantIdentifier: "contact:alex", displayName: "Alex Smith", emailAddress: "work@example.test", emailAddresses: ["work@example.test", "home@example.test"]))
        #expect(try store.duplicateMeetingPeople().count == 2)
        #expect(try store.relatedMeetings(meetingID: first).isEmpty)
        let person = try #require(store.searchMeetingPeople(query: "Alex Smith").first)
        let target = try #require(person.personID)
        for candidate in try store.duplicateMeetingPeople() {
            let source = candidate.first.personID == target ? candidate.second.personID : candidate.first.personID
            try store.mergeMeetingPeople(targetID: target, sourceID: try #require(source))
        }
        #expect(try store.listMeetingParticipants(meetingID: first).count == 1)
        #expect(try store.relatedMeetings(meetingID: first).map(\.meetingID) == [second])
        let index = try GlobalSearchIndex(databaseURL: store.databasePath())
        let results = try index.search(.init(text: "", kinds: [.meeting], person: person))
        #expect(Set(results.map(\.sourceID)) == Set([String(first), String(second)]))
        let history = try store.meetingPeopleMergeHistory()
        #expect(history.count == 2)
        #expect(throws: DictationStoreError.self) { try store.undoMeetingPeopleMerge(id: history[1].id) }
        try store.undoMeetingPeopleMerge(id: history[0].id)
        try store.undoMeetingPeopleMerge(id: history[1].id)
        #expect(try store.duplicateMeetingPeople().count == 2)
        #expect(try store.listMeetingParticipants(meetingID: first).count == 2)
        #expect(try store.relatedMeetings(meetingID: first).isEmpty)
    }

    @Test("People with the same name remain separate")
    func distinctNamesakes() throws {
        let store = try makeStore()
        let first = try makeMeeting(in: store)
        let second = try makeMeeting(in: store)
        try store.attachMeetingParticipant(meetingID: first, participant: participant("contact:1", name: "Alex"))
        try store.attachMeetingParticipant(meetingID: second, participant: participant("contact:2", name: "Alex"))
        let namesakes = try store.searchMeetingPeople(query: "Alex")
        #expect(namesakes.count == 2)
        #expect(try store.duplicateMeetingPeople().isEmpty)
        #expect(throws: DictationStoreError.self) {
            try store.mergeMeetingPeople(targetID: try #require(namesakes[0].personID), sourceID: try #require(namesakes[1].personID))
        }
        #expect(try store.relatedMeetings(meetingID: first).isEmpty)
    }

    @Test("Shared email does not identify either contact")
    func ambiguousEmail() throws {
        let store = try makeStore()
        let calendar = try makeMeeting(in: store)
        let first = try makeMeeting(in: store)
        let second = try makeMeeting(in: store)
        try store.attachCalendarMeetingParticipants(meetingID: calendar, participants: [participant("email:team@example.test", name: "Team", email: "team@example.test")])
        try store.attachMeetingParticipant(meetingID: first, participant: participant("contact:1", name: "One", email: "team@example.test"))
        try store.attachMeetingParticipant(meetingID: second, participant: participant("contact:2", name: "Two", email: "team@example.test"))
        #expect(try store.relatedMeetings(meetingID: first).isEmpty)
        #expect(try store.relatedMeetings(meetingID: second).isEmpty)
        #expect(try store.searchMeetingPeople(query: "team@example.test").count == 3)
    }

    @Test("Undo restores new source-identifier associations without restoring removed ones")
    func undoHonorsSubsequentEdits() throws {
        let store = try makeStore()
        let first = try makeMeeting(in: store)
        let second = try makeMeeting(in: store)
        let later = try makeMeeting(in: store)
        try store.attachMeetingParticipant(meetingID: first, participant: participant("contact:one", name: "One", email: "shared@example.test"))
        try store.attachMeetingParticipant(meetingID: second, participant: participant("email:shared@example.test", name: "Two", email: "shared@example.test"))
        let candidate = try #require(store.duplicateMeetingPeople().first)
        let target = try #require(candidate.first.displayName == "One" ? candidate.first.personID : candidate.second.personID)
        let source = try #require(candidate.first.personID == target ? candidate.second.personID : candidate.first.personID)
        try store.mergeMeetingPeople(targetID: target, sourceID: source)
        try store.attachMeetingParticipant(meetingID: later, participant: .init(participantIdentifier: "email:shared@example.test", displayName: "Two", emailAddress: "shared@example.test", emailAddresses: ["new-address@example.test"]))
        try store.removeMeetingParticipant(meetingID: second, participantIdentifier: "email:shared@example.test")
        try store.undoMeetingPeopleMerge(id: try #require(store.meetingPeopleMergeHistory().first?.id))
        #expect(try store.listMeetingParticipants(meetingID: second).isEmpty)
        #expect(try store.relatedMeetings(meetingID: first).isEmpty)
        #expect(try store.listMeetingParticipants(meetingID: later).count == 1)
        #expect(try store.searchMeetingPeople(query: "new-address@example.test").first?.personID == source)
        #expect(try store.duplicateMeetingPeople().count == 1)
    }

    @Test("Refreshing a merged source contact preserves the chosen name")
    func mergeKeepsChosenName() throws {
        let store = try makeStore()
        let first = try makeMeeting(in: store)
        let second = try makeMeeting(in: store)
        try store.attachMeetingParticipant(meetingID: first, participant: participant("contact:first", name: "Preferred", email: "shared@example.test"))
        try store.attachMeetingParticipant(meetingID: second, participant: participant("contact:second", name: "Other", email: "shared@example.test"))
        let pair = try #require(store.duplicateMeetingPeople().first)
        let target = try #require(pair.first.displayName == "Preferred" ? pair.first.personID : pair.second.personID)
        let source = try #require(pair.first.personID == target ? pair.second.personID : pair.first.personID)
        try store.mergeMeetingPeople(targetID: target, sourceID: source)
        try store.attachMeetingParticipant(meetingID: second, participant: participant("contact:second", name: "Updated Other", email: "shared@example.test"))
        #expect(try store.searchMeetingPeople(query: "Preferred").first?.personID == target)
        try store.undoMeetingPeopleMerge(id: try #require(store.meetingPeopleMergeHistory().first?.id))
        #expect(try store.searchMeetingPeople(query: "Preferred").first?.personID == target)
        #expect(try store.searchMeetingPeople(query: "Updated Other").first?.personID == source)
    }

    @Test("Suggestions require current evidence and explicit confirmation")
    func suggestionEvidenceAndConfirmation() throws {
        let store = try makeStore()
        let id = try makeMeeting(in: store)
        let transcript = "Welcome Maya, thanks for joining us today."
        try store.updateMeetingTranscript(id: id, rawTranscript: transcript)
        let fingerprint = DictationStore.participantEvidenceFingerprint(transcript: transcript, notes: "")
        let supported = MeetingParticipantSuggestion(id: "Maya", name: "Maya", source: "transcript", excerpt: "Welcome Maya, thanks for joining")
        let unsupported = MeetingParticipantSuggestion(id: "Lee", name: "Lee", source: "transcript", excerpt: "Lee joined the discussion")
        let unrelated = MeetingParticipantSuggestion(id: "Lee", name: "Lee", source: "transcript", excerpt: "Welcome Maya, thanks for joining")
        try store.saveParticipantSuggestions(meetingID: id, fingerprint: fingerprint, suggestions: [supported, unsupported, unrelated])
        #expect(try store.listMeetingParticipants(meetingID: id).isEmpty)
        #expect(try store.participantSuggestions(meetingID: id).map(\.name) == ["Maya"])
        try store.updateMeetingTranscript(id: id, rawTranscript: "Changed transcript")
        #expect(try store.participantSuggestions(meetingID: id).isEmpty)
        #expect(throws: DictationStoreError.self) {
            try store.resolveParticipantSuggestion(meetingID: id, fingerprint: fingerprint, name: "Maya", add: true)
        }
        #expect(try store.listMeetingParticipants(meetingID: id).isEmpty)
        try store.updateMeetingTranscript(id: id, rawTranscript: transcript)
        try store.saveParticipantSuggestions(meetingID: id, fingerprint: fingerprint, suggestions: [supported])
        try store.resolveParticipantSuggestion(meetingID: id, fingerprint: fingerprint, name: "Maya", add: true)
        #expect(try store.listMeetingParticipants(meetingID: id).map(\.displayName) == ["Maya"])
        #expect(try store.participantSuggestions(meetingID: id).isEmpty)
        try store.saveParticipantSuggestions(meetingID: id, fingerprint: fingerprint, suggestions: [supported])
        #expect(try store.participantSuggestions(meetingID: id).isEmpty)
    }

    @Test("Confirming a suggested existing person links its canonical identity")
    func confirmExistingPerson() throws {
        let store = try makeStore()
        let earlier = try makeMeeting(in: store)
        let current = try makeMeeting(in: store)
        try store.attachMeetingParticipant(meetingID: earlier, participant: participant("contact:maya", name: "Maya"))
        let person = try #require(store.searchMeetingPeople(query: "Maya").first)
        let transcript = "Welcome Maya, thanks for joining us today."
        try store.updateMeetingTranscript(id: current, rawTranscript: transcript)
        let fingerprint = DictationStore.participantEvidenceFingerprint(transcript: transcript, notes: "")
        let suggestion = MeetingParticipantSuggestion(id: "Maya", name: "Maya", source: "transcript", excerpt: "Welcome Maya, thanks for joining")
        try store.saveParticipantSuggestions(meetingID: current, fingerprint: fingerprint, suggestions: [suggestion])
        #expect(try store.relatedMeetings(meetingID: earlier).isEmpty)
        try store.resolveParticipantSuggestion(meetingID: current, fingerprint: fingerprint, name: "Maya", add: true, existingPerson: person)
        #expect(try store.relatedMeetings(meetingID: earlier).map(\.meetingID) == [current])
    }

    @Test("participant migration is idempotent and creates the expected columns")
    func migrationIsIdempotent() throws {
        let store = try makeStore()

        try store.migrateIfNeeded()

        var database: OpaquePointer?
        #expect(sqlite3_open(store.databasePath().path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }

        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(
            database,
            "PRAGMA table_info(meeting_participants)",
            -1,
            &statement,
            nil
        ) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }

        var columns: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1) {
                columns.append(String(cString: name))
            }
        }
        #expect(columns == [
            "meeting_id",
            "participant_identifier",
            "display_name",
            "email_address",
            "insertion_order",
            "source",
            "is_suppressed",
            "person_id",
        ])
    }

    @Test("Legacy participant snapshots get stable person identities on migration")
    func legacyPeopleMigration() throws {
        let store = try makeStore()
        let first = try makeMeeting(in: store)
        let second = try makeMeeting(in: store)
        var db: OpaquePointer?
        #expect(sqlite3_open(store.databasePath().path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
          DELETE FROM local_migrations WHERE identifier='meeting_people_v1';
          INSERT INTO meeting_participants(meeting_id,participant_identifier,display_name,email_address,insertion_order)
          VALUES(\(first),'email:legacy@example.test','Legacy Person','legacy@example.test',0),
                (\(second),'email:legacy@example.test','Legacy Person','legacy@example.test',0);
          """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        try store.migrateIfNeeded()
        let id = try #require(store.searchMeetingPeople(query: "Legacy").first?.personID)
        #expect(try store.relatedMeetings(meetingID: first).map(\.meetingID) == [second])
        try store.migrateIfNeeded()
        #expect(try store.searchMeetingPeople(query: "Legacy").first?.personID == id)
    }

    @Test("Calendar attendee renames update the People search index", arguments: ["calendar:alice", "email:alice@example.test"])
    func calendarRenameUpdatesPeopleSearch(identifier: String) throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)
        try store.attachCalendarMeetingParticipants(meetingID: meetingID, participants: [participant(identifier, name: "Alice Old")])
        let original = try #require(store.searchMeetingPeople(query: "Alice Old").first?.personID)
        try store.attachCalendarMeetingParticipants(meetingID: meetingID, participants: [participant(identifier, name: "Alice New")])
        #expect(try store.searchMeetingPeople(query: "Alice New").first?.personID == original)
        #expect(try store.searchMeetingPeople(query: "Alice Old").isEmpty)
    }

    @Test("Calendar updates do not overwrite a manually curated identity")
    func calendarRenamePreservesManualName() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)
        let id = "email:alice@example.test"
        try store.attachMeetingParticipant(meetingID: meetingID, participant: participant(id, name: "Alice Preferred"))
        try store.attachCalendarMeetingParticipants(meetingID: meetingID, participants: [participant(id, name: "Alice Calendar")])
        #expect(try store.searchMeetingPeople(query: "Alice Preferred").count == 1)
        #expect(try store.searchMeetingPeople(query: "Alice Calendar").isEmpty)
    }

    @Test("Calendar renames preserve the chosen merged contact name")
    func calendarRenamePreservesMergedContact() throws {
        let store = try makeStore()
        let calendar = try makeMeeting(in: store)
        let contact = try makeMeeting(in: store)
        let email = "alice@example.test"
        try store.attachCalendarMeetingParticipants(meetingID: calendar, participants: [participant("email:\(email)", name: "Alice Calendar", email: email)])
        try store.attachMeetingParticipant(meetingID: contact, participant: participant("contact:alice", name: "Alice Preferred", email: email))
        let pair = try #require(store.duplicateMeetingPeople().first)
        let target = try #require(pair.first.displayName == "Alice Preferred" ? pair.first.personID : pair.second.personID)
        let source = try #require(pair.first.personID == target ? pair.second.personID : pair.first.personID)
        try store.mergeMeetingPeople(targetID: target, sourceID: source)
        try store.reconcileCalendarMeetingParticipants(meetingID: calendar, participants: [participant("email:\(email)", name: "Alice Renamed", email: email)])
        #expect(try store.searchMeetingPeople(query: "Alice Preferred").first?.personID == target)
        #expect(try store.searchMeetingPeople(query: "Alice Renamed").isEmpty)
    }

    @Test("calendar attendee snapshots retain their names and emails")
    func calendarAttendeeReadback() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)

        try store.attachCalendarMeetingParticipants(
            meetingID: meetingID,
            participants: [participant(
                "email:alice@example.test",
                name: "Alice Example",
                email: "alice@example.test"
            )]
        )

        let saved = try #require(store.listMeetingParticipants(meetingID: meetingID).first)
        #expect(saved.participantIdentifier == "email:alice@example.test")
        #expect(saved.displayName == "Alice Example")
        #expect(saved.emailAddress == "alice@example.test")
    }

    @Test("manual contacts do not require an email address")
    func manualContactWithoutEmail() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)

        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: participant("contact:local-id", name: "Local Person")
        )

        let saved = try #require(store.listMeetingParticipants(meetingID: meetingID).first)
        #expect(saved.displayName == "Local Person")
        #expect(saved.emailAddress == nil)
    }

    @Test("re-adding a participant refreshes its snapshot without changing order")
    func duplicateRefreshesSnapshot() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)

        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: participant("contact:alice", name: "Alice")
        )
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: participant(
                "contact:alice",
                name: "Alice Example",
                email: "alice@example.test"
            )
        )

        let saved = try #require(store.listMeetingParticipants(meetingID: meetingID).first)
        #expect(saved.displayName == "Alice Example")
        #expect(saved.emailAddress == "alice@example.test")
        #expect(saved.insertionOrder == 0)
    }

    @Test("participants preserve insertion order and can be removed")
    func insertionOrderAndRemoval() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)

        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: participant("contact:b", name: "B")
        )
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: participant("contact:a", name: "A")
        )

        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == ["B", "A"])

        try store.removeMeetingParticipant(
            meetingID: meetingID,
            participantIdentifier: "contact:b"
        )
        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == ["A"])
    }

    @Test("participant batches preserve order and refresh existing snapshots")
    func batchInsertAndRefresh() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)

        try store.attachCalendarMeetingParticipants(
            meetingID: meetingID,
            participants: [
                participant("calendar:alice", name: "Alice"),
                participant("calendar:bob", name: "Bob", email: "bob@example.test"),
                participant("calendar:carol", name: "Carol"),
            ]
        )
        try store.attachCalendarMeetingParticipants(
            meetingID: meetingID,
            participants: [
                participant("calendar:bob", name: "Bob Example"),
                participant("calendar:dana", name: "Dana"),
            ]
        )

        let saved = try store.listMeetingParticipants(meetingID: meetingID)
        #expect(saved.map(\.displayName) == ["Alice", "Bob Example", "Carol", "Dana"])
        #expect(saved.map(\.insertionOrder) == [0, 1, 2, 3])
        #expect(saved[1].emailAddress == "bob@example.test")
    }

    @Test("calendar reconciliation preserves local curation while refreshing the event snapshot")
    func calendarReconciliationPreservesLocalCuration() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)

        try store.attachCalendarMeetingParticipants(
            meetingID: meetingID,
            participants: [
                participant("email:alice@example.test", name: "Alice"),
                participant("email:carol@example.test", name: "Carol"),
            ]
        )
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: participant("contact:local-id", name: "Local Person")
        )
        try store.removeMeetingParticipant(
            meetingID: meetingID,
            participantIdentifier: "email:alice@example.test"
        )

        try store.reconcileCalendarMeetingParticipants(
            meetingID: meetingID,
            participants: [
                participant("email:alice@example.test", name: "Alice Renamed"),
                participant("email:carol@example.test", name: "Carol Renamed"),
                participant("email:bob@example.test", name: "Bob"),
            ]
        )

        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == [
            "Carol Renamed",
            "Local Person",
            "Bob",
        ])

        try store.reconcileCalendarMeetingParticipants(
            meetingID: meetingID,
            participants: [
                participant("email:alice@example.test", name: "Alice Renamed Again"),
            ]
        )
        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == [
            "Local Person",
        ])
    }

    @Test("manual contact replaces the matching calendar attendee and survives later event changes")
    func manualContactWinsEmailDeduplication() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)

        try store.attachCalendarMeetingParticipants(
            meetingID: meetingID,
            participants: [participant(
                "email:alice@example.test",
                name: "Alice from Calendar",
                email: "alice@example.test"
            )]
        )
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: participant(
                "email:alice@example.test",
                name: "Alice from Contacts",
                email: "alice@example.test"
            )
        )

        try store.reconcileCalendarMeetingParticipants(meetingID: meetingID, participants: [])

        let saved = try store.listMeetingParticipants(meetingID: meetingID)
        #expect(saved.count == 1)
        #expect(saved.first?.displayName == "Alice from Contacts")
    }

    @Test("participants cannot be attached to a missing meeting")
    func missingMeetingIsRejected() throws {
        let store = try makeStore()

        #expect(throws: Error.self) {
            try store.attachMeetingParticipant(
                meetingID: 999,
                participant: participant("calendar:missing", name: "Missing")
            )
        }
    }

    @Test("deleting a meeting removes its local participant snapshots")
    func meetingDeletionRemovesParticipants() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(in: store)
        try store.attachMeetingParticipant(
            meetingID: meetingID,
            participant: participant("contact:alice", name: "Alice")
        )
        try store.removeMeetingParticipant(
            meetingID: meetingID,
            participantIdentifier: "contact:alice"
        )

        try store.deleteMeeting(id: meetingID)

        #expect(try store.listMeetingParticipants(meetingID: meetingID).isEmpty)
    }

    @Test("3-way merge into richest contact combines emails, phones, aliases, voiceprints, and reverses atomically")
    func nWayContactsMergeAndBatchUndo() throws {
        let store = try makeStore()
        let m1 = try makeMeeting(in: store)
        let m2 = try makeMeeting(in: store)
        let m3 = try makeMeeting(in: store)
        let m4 = try makeMeeting(in: store)

        // Contact-backed richest person + two separate email attendees + plain first-name attendee
        try store.attachMeetingParticipant(
            meetingID: m1,
            participant: MeetingParticipantDraft(
                participantIdentifier: "contact:brian-1",
                displayName: "Brian Appelman",
                emailAddress: "brian@baboston.com",
                emailAddresses: ["brian@baboston.com"],
                phoneNumbers: [MeetingPersonPhoneDraft(displayPhone: "+1 (617) 555-0199", label: "mobile")],
                aliases: ["BA"]
            )
        )
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m2,
            participants: [participant("email:brian@v12investments.com", name: "brian@v12investments.com", email: "brian@v12investments.com")]
        )
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m3,
            participants: [participant("calendar:plain-brian", name: "Brian")]
        )
        // Speaker profile on m4 (separate voiceprint-backed person)
        _ = try store.recordMeetingSpeakers(
            meetingID: m4,
            observations: [MeetingSpeakerObservation(label: "Speaker 1", centroid: [1, 0, 0, 0], speechSeconds: 20)],
            renderNames: true
        )
        _ = try store.assignSpeaker(meetingID: m4, label: "Speaker 1", name: "Brian Appelman")

        let before = try store.listMeetingPeople(matching: "Brian")
        #expect(before.count == 4)

        let recommendation = try store.recommendedMergePlan(for: before.map(\.id))
        #expect(recommendation.canonicalDisplayName == "Brian Appelman")
        let targetID = recommendation.targetID
        let sourceIDs = before.map(\.id).filter { $0 != targetID }

        let batchID = try store.mergeMeetingPeople(
            targetID: targetID,
            sourceIDs: sourceIDs,
            canonicalDisplayName: "Brian Appelman",
            requireEvidence: false
        )

        // Merged shells never resurface; only one canonical Brian Appelman appears.
        let after = try store.listMeetingPeople(matching: "Brian")
        #expect(after.count == 1)
        #expect(after[0].id == targetID)
        #expect(after[0].displayName == "Brian Appelman")
        #expect(after[0].meetingCount == 4)
        #expect(after[0].voiceprintCount == 1)
        #expect(after[0].emailCount == 2)
        #expect(after[0].phoneCount == 1)

        // Search finds merged person by secondary email, national phone digits, alias, and multi-token query.
        #expect(try store.listMeetingPeople(matching: "v12investments").map(\.id) == [targetID])
        #expect(try store.listMeetingPeople(matching: "6175550199").map(\.id) == [targetID])
        #expect(try store.listMeetingPeople(matching: "Brian — v12").map(\.id) == [targetID])
        #expect(try store.listMeetingPeople(matching: "a\0b").isEmpty)

        // Future calendar invite for secondary email routes straight to merged person without clobbering canonical label.
        let m5 = try makeMeeting(in: store)
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m5,
            participants: [participant("email:brian@v12investments.com", name: "Calendar Overwrite Attempt", email: "brian@v12investments.com")]
        )
        let detailAfterInvite = try #require(try store.meetingPersonDetail(id: targetID))
        #expect(detailAfterInvite.displayName == "Brian Appelman")
        #expect(detailAfterInvite.meetingCount == 5)
        #expect(detailAfterInvite.aliases.contains(where: { $0.alias == "Brian" }))
        // Raw email already in meeting_person_emails is not duplicated as an alias.
        #expect(!detailAfterInvite.aliases.contains(where: { $0.alias.lowercased() == "brian@v12investments.com" }))

        // Related meetings union includes speaker-only m4 alongside participant meetings.
        let relatedToM4 = try store.relatedMeetings(meetingID: m4)
        #expect(Set(relatedToM4.map(\.meetingID)) == Set([m1, m2, m3, m5]))

        // Batch history shows one entry; single batch undo restores all 4 people cleanly.
        let history = try store.meetingPeopleMergeHistory()
        #expect(history.count == 1)
        #expect(history[0].id == batchID)
        #expect(history[0].isBatch == true)

        try store.undoMeetingPeopleMerge(id: batchID)
        let restored = try store.listMeetingPeople(matching: "Brian")
        #expect(restored.count == 4)
        #expect(try store.meetingPeopleMergeHistory().isEmpty)
    }

    @Test("Contacts field CRUD claims unclaimed manual email identifier and preserves manual rename")
    func contactsFieldCRUDAndClearMeetingsWithVoiceprints() throws {
        let store = try makeStore()
        let m1 = try makeMeeting(in: store)
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m1,
            participants: [participant("email:alex@old.test", name: "Alex Old", email: "alex@old.test")]
        )
        let personID = try #require(try store.listMeetingPeople(matching: "Alex").first?.id)

        try store.updateMeetingPersonDisplayName(id: personID, name: "Alex Canonical")
        try store.addMeetingPersonEmail(personID: personID, email: "alex@new.test", label: "work")
        try store.addMeetingPersonPhone(personID: personID, phone: "(415) 555-0142", label: "mobile")
        try store.addMeetingPersonAlias(personID: personID, alias: "Al")

        // Calendar refresh must not overwrite manual canonical display name.
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m1,
            participants: [participant("email:alex@old.test", name: "Calendar Overwrite", email: "alex@old.test")]
        )
        // New invite using manually added email resolves directly to the same person.
        let m2 = try makeMeeting(in: store)
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m2,
            participants: [participant("email:alex@new.test", name: "Alex New", email: "alex@new.test")]
        )
        let detail = try #require(try store.meetingPersonDetail(id: personID))
        #expect(detail.displayName == "Alex Canonical")
        #expect(detail.meetingCount == 2)
        #expect(detail.emails.contains(where: { $0.email == "alex@new.test" && $0.label == "work" }))
        #expect(detail.phones.contains(where: { $0.normalizedPhone == "4155550142" && $0.label == "mobile" }))
        #expect(detail.aliases.contains(where: { $0.alias == "Al" }))

        // Attach a voiceprint and verify clearMeetings keeps voiceprint-backed profile linked while wiping meeting-only people.
        _ = try store.recordMeetingSpeakers(
            meetingID: m1,
            observations: [MeetingSpeakerObservation(label: "Speaker 1", centroid: [0, 1, 0, 0], speechSeconds: 20)],
            renderNames: true
        )
        _ = try store.assignSpeaker(meetingID: m1, label: "Speaker 1", name: "Alex Canonical", personID: personID)

        try store.clearMeetings()
        let surviving = try store.listMeetingPeople(matching: "Alex")
        #expect(surviving.count == 1)
        #expect(surviving[0].voiceprintCount == 1)

        // Forgetting voiceprints + clearing removes the empty voice profile cleanly.
        try store.forgetPersonVoiceprints(personID: personID)
        try store.clearMeetings()
        #expect(try store.listMeetingPeople(matching: "Alex").isEmpty)
    }

    @Test("Pre-change legacy database upgrades cleanly: merged_into_id, speaker links, and FTS v2")
    func legacySchemaUpgradeBackfillsAllThreeMigrations() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("legacy.db")

        // Create a store first to get base tables, then simulate pre-change schema state.
        let store = DictationStore(databaseURL: dbURL)
        try store.migrateIfNeeded()
        let m1 = try makeMeeting(in: store)
        let m2 = try makeMeeting(in: store)
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let setupSQL = """
            PRAGMA foreign_keys = OFF;
            DELETE FROM local_migrations WHERE identifier IN ('meeting_people_merged_into_v1', 'speaker_profiles_person_link_v1', 'meeting_people_fts_v2');
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_person_insert;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_person_update;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_person_delete;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_email_insert;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_email_update;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_email_delete;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_phone_insert;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_phone_update;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_phone_delete;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_alias_insert;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_alias_update;
            DROP TRIGGER IF EXISTS meeting_people_fts_v2_alias_delete;
            DROP TABLE IF EXISTS meeting_people_fts_v2;
            DROP TABLE IF EXISTS meeting_people_fts_map;
            CREATE VIRTUAL TABLE IF NOT EXISTS meeting_people_fts USING fts5(name, emails, prefix='2 3 4');
            INSERT INTO meeting_people(id, display_name, merged_into_id, display_name_is_manual) VALUES
                ('person:target', 'Dana Lee', NULL, 0),
                ('person:absorbed', 'Dana Old', NULL, 0);
            INSERT INTO meeting_person_identifiers(identifier, person_id) VALUES
                ('email:dana@example.test', 'person:target'),
                ('email:dana.old@example.test', 'person:absorbed');
            INSERT INTO meeting_person_emails(person_id, email, source_identifier, label) VALUES
                ('person:target', 'dana@example.test', 'email:dana@example.test', NULL),
                ('person:absorbed', 'dana.old@example.test', 'email:dana.old@example.test', NULL);
            INSERT INTO meeting_participants(meeting_id, participant_identifier, display_name, email_address, insertion_order, source, is_suppressed, person_id)
                VALUES(\(m1), 'email:dana@example.test', 'Dana Lee', 'dana@example.test', 0, 'calendar', 0, 'person:target'),
                      (\(m2), 'email:dana.old@example.test', 'Dana Old', 'dana.old@example.test', 0, 'calendar', 0, 'person:absorbed');
            INSERT INTO meeting_people_merges(id, target_id, source_id, target_name, source_name, created_at, undone, batch_id)
                VALUES('legacy-merge-1', 'person:target', 'person:absorbed', 'Dana Lee', 'Dana Old', 1000, 0, NULL);
            INSERT INTO speaker_profiles(name, created_at, person_id) VALUES('Dana Lee', 1000, NULL);
            INSERT INTO speaker_voiceprints(profile_id, embedding, dimension, source_meeting_id, created_at)
                VALUES((SELECT id FROM speaker_profiles WHERE name = 'Dana Lee'), zeroblob(16), 4, \(m1), 1000);
            INSERT INTO meeting_speakers(meeting_id, label, embedding, profile_id)
                VALUES(\(m1), 'Dana Lee', NULL, (SELECT id FROM speaker_profiles WHERE name = 'Dana Lee'));
            PRAGMA foreign_keys = ON;
            """
        #expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK)

        // Running migrateIfNeeded must backfill merged_into_id (hiding person:absorbed despite its active participant row),
        // link legacy speaker_profile, and seed FTS v2.
        try store.migrateIfNeeded()
        let listed = try store.listMeetingPeople(matching: "Dana")
        #expect(!listed.contains(where: { $0.id == "person:absorbed" }))
        #expect(listed.count == 2)
        // Confirm-only duplicate suggestion surfaces co-occurring same-name voice+participant pair.
        let dupes = try store.duplicateMeetingPeople()
        #expect(dupes.contains(where: { $0.evidence == "meeting_speaker_name" }))
    }

    @Test("Batch undo invariants, post-merge alias ownership, manual-name contact lock, and merged-row guards")
    func batchUndoInvariantsAndGuards() throws {
        let store = try makeStore()
        let m1 = try makeMeeting(in: store)
        let m2 = try makeMeeting(in: store)
        let m3 = try makeMeeting(in: store)

        try store.attachMeetingParticipant(
            meetingID: m1,
            participant: MeetingParticipantDraft(
                participantIdentifier: "contact:c1",
                displayName: "Sam One",
                emailAddress: "sam1@example.test"
            )
        )
        try store.attachMeetingParticipant(
            meetingID: m2,
            participant: MeetingParticipantDraft(
                participantIdentifier: "contact:c2",
                displayName: "Sam Two",
                emailAddress: "sam2@example.test"
            )
        )
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m3,
            participants: [participant("calendar:spk", name: "Speaker 2")]
        )

        let all = try store.listMeetingPeople(matching: "")
        let p1 = try #require(all.first(where: { $0.displayName == "Sam One" }))
        let p2 = try #require(all.first(where: { $0.displayName == "Sam Two" }))
        let p3 = try #require(all.first(where: { $0.displayName == "Speaker 2" }))

        let batchID = try store.mergeMeetingPeople(
            targetID: p1.id,
            sourceIDs: [p2.id, p3.id],
            canonicalDisplayName: "Samuel Canonical",
            requireEvidence: false
        )

        // Merged rows fail closed for edits & further merges.
        #expect(throws: DictationStoreError.self) {
            try store.updateMeetingPersonDisplayName(id: p2.id, name: "Edited Ghost")
        }
        #expect(throws: DictationStoreError.self) {
            try store.addMeetingPersonEmail(personID: p2.id, email: "ghost@example.test")
        }
        #expect(throws: DictationStoreError.self) {
            _ = try store.mergeMeetingPeople(targetID: p1.id, sourceIDs: [p2.id])
        }

        // Reserved speaker name ("Speaker 2") is never saved as a merge alias.
        let detail = try #require(try store.meetingPersonDetail(id: p1.id))
        #expect(detail.aliases.contains(where: { $0.alias == "Sam Two" }))
        #expect(!detail.aliases.contains(where: { $0.alias == "Speaker 2" }))

        // Refreshing target or source contact does not overwrite manual canonical display name.
        try store.attachMeetingParticipant(
            meetingID: m1,
            participant: MeetingParticipantDraft(
                participantIdentifier: "contact:c1",
                displayName: "Contact Target Overwrite",
                emailAddress: "sam1@example.test"
            )
        )
        try store.attachMeetingParticipant(
            meetingID: m2,
            participant: MeetingParticipantDraft(
                participantIdentifier: "contact:c2",
                displayName: "Contact Source Overwrite",
                emailAddress: "sam2@example.test",
                aliases: ["PostMergeNick"]
            )
        )
        #expect(try store.meetingPersonDetail(id: p1.id)?.displayName == "Samuel Canonical")
        #expect(try store.meetingPersonDetail(id: p1.id)?.aliases.contains(where: { $0.alias == "PostMergeNick" }) == true)

        // Single-leg undo of a multi-source batch is rejected.
        var db: OpaquePointer?
        #expect(sqlite3_open(store.databasePath().path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "SELECT id FROM meeting_people_merges WHERE batch_id = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (batchID as NSString).utf8String, -1, nil)
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        let singleLegID = String(cString: sqlite3_column_text(stmt, 0))
        #expect(throws: DictationStoreError.self) {
            try store.undoMeetingPeopleMerge(id: singleLegID)
        }

        // Rename target after merge; batch undo must preserve the post-merge manual rename,
        // clean up merge-generated aliases, and return PostMergeNick to p2!
        try store.updateMeetingPersonDisplayName(id: p1.id, name: "Samuel Edited Later")
        try store.undoMeetingPeopleMerge(id: batchID)

        let p1AfterUndo = try #require(try store.meetingPersonDetail(id: p1.id))
        let p2AfterUndo = try #require(try store.meetingPersonDetail(id: p2.id))
        #expect(p1AfterUndo.displayName == "Samuel Edited Later")
        #expect(!p1AfterUndo.aliases.contains(where: { $0.alias == "Sam Two" }))
        #expect(!p1AfterUndo.aliases.contains(where: { $0.alias == "PostMergeNick" }))
        #expect(p2AfterUndo.aliases.contains(where: { $0.alias == "PostMergeNick" }))

        // Manual email add/remove releases unclaimed identifier cleanly.
        try store.addMeetingPersonEmail(personID: p1.id, email: "temp@example.test", label: "work")
        try store.removeMeetingPersonEmail(personID: p1.id, email: "temp@example.test", sourceIdentifier: "manual")
        let m4 = try makeMeeting(in: store)
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m4,
            participants: [participant("email:temp@example.test", name: "Temp Person", email: "temp@example.test")]
        )
        let tempPerson = try #require(try store.listMeetingPeople(matching: "temp@example.test").first)
        #expect(tempPerson.id != p1.id)
    }

    @Test("Unicode ZWJ/ZWNJ names allowed, BiDi/control rejected, FTS5 combining-mark quotes safe, CalendarAttendee URI hardened")
    func unicodeSanitizationAndCalendarHardening() throws {
        let store = try makeStore()
        let m1 = try makeMeeting(in: store)

        // Persian ZWNJ and emoji ZWJ must be accepted.
        let zwnjName = "می\u{200C}خواهم علی"
        let emojiName = "Alex 👨‍👩‍👧‍👦"
        #expect(try DictationStore.sanitizePersonField(zwnjName) == zwnjName)
        #expect(try DictationStore.sanitizePersonField(emojiName) == emojiName)
        #expect(try DictationStore.validatedSpeakerName(zwnjName) == zwnjName)
        #expect(try DictationStore.validatedSpeakerName(emojiName) == emojiName)

        // BiDi override and ANSI ESC are stripped on calendar ingest and rejected by sanitizePersonField.
        #expect(throws: DictationStoreError.self) {
            _ = try DictationStore.sanitizePersonField("Alice \u{202E}Admin")
        }
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m1,
            participants: [participant("email:clean@example.test", name: "Alice \u{202E}Safe\u{001B}", email: "clean@example.test")]
        )
        let saved = try #require(try store.listMeetingPeople(matching: "Alice").first)
        #expect(!saved.displayName.contains("\u{202E}"))
        #expect(!saved.displayName.contains("\u{001B}"))

        // Tab/newline in ingested names become spaces (never glued words), and a control-only
        // attendee name falls back to email instead of aborting the batch!
        #expect(DictationStore.stripUnsupportedControlScalars("Anna\tSmith") == "Anna Smith")
        let controlOnlyAttendee = try #require(CalendarAttendee(identifier: "mailto:eve@evil.test", displayName: "\u{202E}", emailAddress: "mailto:eve@evil.test"))
        #expect(controlOnlyAttendee.displayName == "eve@evil.test")
        let m2 = try makeMeeting(in: store)
        try store.reconcileCalendarMeetingParticipants(
            meetingID: m2,
            participants: [
                participant("email:alice@ok.test", name: "Alice OK", email: "alice@ok.test"),
                participant("email:eve@evil.test", name: "\u{202E}", email: "eve@evil.test")
            ]
        )
        let batchSaved = try store.listMeetingParticipants(meetingID: m2)
        #expect(batchSaved.count == 2)
        #expect(batchSaved.contains(where: { $0.displayName == "Alice OK" }))
        #expect(batchSaved.contains(where: { $0.displayName == "eve@evil.test" }))

        // Quote followed by combining acute accent must not throw FTS5 syntax error.
        let combiningQuoteQuery = "Alice \"\u{0301} test"
        _ = try store.listMeetingPeople(matching: combiningQuoteQuery)

        // CalendarAttendee URI hardening: non-mailto schemes rejected, ?query/#fragment stripped, internal domain kept.
        let spoofed = CalendarAttendee(identifier: "contact:alice@corp.com", displayName: "Spoof", emailAddress: "contact:alice@corp.com")
        #expect(spoofed?.emailAddress == nil)
        let queryEncoded = CalendarAttendee(identifier: "mailto:alice@corp.com%3Fsubject=x", displayName: "Alice", emailAddress: "mailto:alice@corp.com%3Fsubject=x")
        #expect(queryEncoded?.emailAddress == nil)
        let fragment = CalendarAttendee(identifier: "mailto:alice@corp.com#frag", displayName: "Alice", emailAddress: "mailto:alice@corp.com#frag")
        #expect(fragment?.emailAddress == "alice@corp.com")
        let internalDomain = CalendarAttendee(identifier: "mailto:jane@corp", displayName: "Jane", emailAddress: "mailto:jane@corp")
        #expect(internalDomain?.emailAddress == "jane@corp")
        #expect(internalDomain?.id == "email:jane@corp")
    }

    @Test("Voice-vs-attendee duplicate evidence distinguishes name-only from shared meeting, survives voice rename, exposes personIDs, and clears after merge")
    func voiceAndAttendeeDuplicateEvidenceAndPersonIDs() throws {
        let store = try makeStore()
        let m1 = try makeMeeting(in: store)
        let m2 = try makeMeeting(in: store)

        // Meeting 1: saved voice profile for "Dana Lee" (person V).
        let emb = [Float](repeating: 0.25, count: 4)
        _ = try store.recordMeetingSpeakers(
            meetingID: m1,
            observations: [MeetingSpeakerObservation(label: "Speaker 1", centroid: emb, speechSeconds: 60)],
            renderNames: true
        )
        _ = try store.assignSpeaker(meetingID: m1, label: "Speaker 1", name: "Dana Lee")

        let profiles = try store.speakerProfiles()
        let voiceProfile = try #require(profiles.first(where: { $0.name == "Dana Lee" }))
        let voicePersonID = try #require(voiceProfile.personID)

        // Meeting 2 (separate meeting, NO shared meeting): calendar attendee "Dana Lee" (person C).
        try store.attachMeetingParticipant(
            meetingID: m2,
            participant: participant("email:dana@example.test", name: "Dana Lee", email: "dana@example.test")
        )
        let m2Participants = try store.listMeetingParticipants(meetingID: m2)
        let attendee = try #require(m2Participants.first(where: { $0.emailAddress == "dana@example.test" }))
        let attendeePersonID = try #require(attendee.personID)
        #expect(attendeePersonID != voicePersonID)

        // Separate meetings -> evidence must be name-only ("voice_profile_name"), NOT "meeting_speaker_name".
        let noSharedDupes = try store.duplicateMeetingPeople()
        let noSharedPair = try #require(noSharedDupes.first(where: {
            Set([$0.first.personID, $0.second.personID]) == Set([voicePersonID, attendeePersonID])
        }))
        #expect(noSharedPair.evidence == "voice_profile_name")

        // Even if the voice person card is renamed, the profile name ("Dana Lee") still surfaces the duplicate.
        try store.updateMeetingPersonDisplayName(id: voicePersonID, name: "Dana L. (voice)")
        let afterRenameDupes = try store.duplicateMeetingPeople()
        let afterRenamePair = try #require(afterRenameDupes.first(where: {
            Set([$0.first.personID, $0.second.personID]) == Set([voicePersonID, attendeePersonID])
        }))
        #expect(afterRenamePair.evidence == "voice_profile_name")

        // Adding the calendar attendee to Meeting 1 creates true co-occurrence -> "meeting_speaker_name".
        try store.attachMeetingParticipant(
            meetingID: m1,
            participant: participant("email:dana@example.test", name: "Dana Lee", email: "dana@example.test")
        )
        let sharedDupes = try store.duplicateMeetingPeople()
        let sharedPair = try #require(sharedDupes.first(where: {
            Set([$0.first.personID, $0.second.personID]) == Set([voicePersonID, attendeePersonID])
        }))
        #expect(sharedPair.evidence == "meeting_speaker_name")

        // Merging removes the merged-away person from duplicateMeetingPeople().
        _ = try store.mergeMeetingPeople(
            targetID: attendeePersonID,
            sourceIDs: [voicePersonID],
            canonicalDisplayName: "Dana Lee",
            requireEvidence: false
        )
        #expect(try store.duplicateMeetingPeople().isEmpty)
    }
}
