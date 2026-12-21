@testable import MuesliCore
@testable import MuesliNativeApp
import SwiftUI
import Testing

@Suite("Speaker picker")
struct SpeakerPickerTests {
    private func profile(
        _ id: Int64,
        _ name: String,
        voiceprints: Int = 1,
        meetings: Int = 2
    ) -> SpeakerProfileSummary {
        SpeakerProfileSummary(
            id: id,
            name: name,
            voiceprintCount: voiceprints,
            meetingCount: meetings
        )
    }

    private func known(_ identifier: String, _ name: String, email: String? = nil) -> MeetingParticipantDraft {
        MeetingParticipantDraft(
            participantIdentifier: identifier,
            displayName: name,
            emailAddress: email
        )
    }

    // MARK: - Ranking & deduplication

    @Test("candidates rank in meeting, saved profiles, known people, then merge clusters")
    func rankingOrderAndDeduplication() {
        let output = SpeakerPickerFilter.filter(
            query: "",
            currentClusterLabel: "Speaker 1",
            inMeetingNames: ["Blair Hosie", "Ken Thwaites"],
            profiles: [
                profile(10, "blair hosie", voiceprints: 3, meetings: 5),
                profile(11, "Sarah Lin", voiceprints: 1, meetings: 1),
            ],
            knownPeople: [
                known("c1", "Ken Thwaites", email: "ken@example.com"),
                known("c2", "Sarah Lin", email: "sarah@example.com"),
                known("c3", "Devon Brooks", email: "devon@example.com"),
            ],
            activeClusterLabels: ["Speaker 1", "Speaker 2", "You", "Others"]
        )

        #expect(output.validationError == nil)
        #expect(output.candidates.map(\.section) == [
            .inMeeting,
            .inMeeting,
            .savedProfiles,
            .knownPeople,
            .mergeClusters,
        ])
        #expect(output.candidates.map(\.displayName) == [
            "Blair Hosie",
            "Ken Thwaites",
            "Sarah Lin",
            "Devon Brooks",
            "Speaker 2",
        ])

        // In-meeting entries inherit profileID and participantIdentifier during dedup.
        #expect(output.candidates[0].profileID == 10)
        #expect(output.candidates[1].participantIdentifier == "c1")
        #expect(output.candidates[1].subtitle == "ken@example.com")
        #expect(output.candidates[2].profileID == 11)
        #expect(output.candidates[2].participantIdentifier == "c2")
    }

    @Test("unmerged same-name calendar attendee and saved voice profile stay deterministic regardless of UUID sort order")
    func unmergedNamesakeAttendeeAndSavedProfileDeterministicAcrossSortOrders() {
        for (voiceID, calendarID) in [("person:0001", "person:9999"), ("person:9999", "person:0001")] {
            let voiceProfile = SpeakerProfileSummary(id: 7, name: "Dana Lee", voiceprintCount: 2, meetingCount: 1, personID: voiceID)
            let calendarDraft = MeetingParticipantDraft(
                participantIdentifier: calendarID,
                displayName: "Dana Lee",
                emailAddress: "dana@corp.test",
                personID: calendarID
            )
            let voiceDraft = MeetingParticipantDraft(
                participantIdentifier: voiceID,
                displayName: "Dana Lee",
                personID: voiceID
            )
            let knownSorted = [calendarDraft, voiceDraft].sorted { $0.participantIdentifier < $1.participantIdentifier }
            let output = SpeakerPickerFilter.filter(
                query: "",
                inMeetingNames: ["Dana Lee"],
                inMeetingPeople: [calendarDraft],
                profiles: [voiceProfile],
                knownPeople: knownSorted
            )

            // Both rows are deterministically visible: In Meeting carries calendarID (no stolen profileID),
            // and Saved Profiles keeps the saved voice profile selectable!
            let inMeeting = output.candidates.first(where: { $0.section == .inMeeting })
            let saved = output.candidates.first(where: { $0.section == .savedProfiles })
            #expect(inMeeting?.participantIdentifier == calendarID)
            #expect(inMeeting?.profileID == nil)
            #expect(inMeeting?.subtitle == "dana@corp.test")
            #expect(saved?.profileID == 7)
            #expect(saved?.displayName == "Dana Lee")
        }

        // Once merged into the same canonical personID, they collapse cleanly into one In Meeting row!
        let mergedID = "person:merged"
        let mergedProfile = SpeakerProfileSummary(id: 7, name: "Dana Lee", voiceprintCount: 2, meetingCount: 1, personID: mergedID)
        let mergedDraft = MeetingParticipantDraft(
            participantIdentifier: mergedID,
            displayName: "Dana Lee",
            emailAddress: "dana@corp.test",
            personID: mergedID
        )
        let mergedOutput = SpeakerPickerFilter.filter(
            query: "",
            inMeetingNames: ["Dana Lee"],
            inMeetingPeople: [mergedDraft],
            profiles: [mergedProfile],
            knownPeople: [mergedDraft]
        )
        #expect(mergedOutput.candidates.count == 1)
        #expect(mergedOutput.candidates[0].section == .inMeeting)
        #expect(mergedOutput.candidates[0].profileID == 7)
        #expect(mergedOutput.candidates[0].participantIdentifier == mergedID)
    }

    @Test("saved profile subtitles omit 0 voiceprints clutter and show positive counts")
    func savedProfileSubtitles() {
        let output = SpeakerPickerFilter.filter(
            query: "",
            inMeetingNames: ["Alex Kim"],
            profiles: [
                profile(1, "Alex Kim", voiceprints: 0, meetings: 3),
                profile(2, "Blair Hosie", voiceprints: 0, meetings: 1),
                profile(3, "Ken Thwaites", voiceprints: 0, meetings: 0),
                profile(4, "Sarah Lin", voiceprints: 1, meetings: 2),
                profile(5, "Devon Brooks", voiceprints: 2, meetings: 0),
            ]
        )

        let subtitlesByName = Dictionary(
            uniqueKeysWithValues: output.candidates.map { ($0.displayName, $0.subtitle) }
        )
        #expect(subtitlesByName["Alex Kim"] == "3 meetings")
        #expect(subtitlesByName["Blair Hosie"] == "1 meeting")
        #expect(subtitlesByName["Ken Thwaites"] == "Saved speaker")
        #expect(subtitlesByName["Sarah Lin"] == "1 voiceprint · 2 meetings")
        #expect(subtitlesByName["Devon Brooks"] == "2 voiceprints")
        for subtitle in subtitlesByName.values {
            #expect(subtitle?.contains("0 voiceprints") != true)
        }
    }

    @Test("prefix matches rank ahead of substring matches when filtering")
    func prefixBeforeSubstring() {
        let output = SpeakerPickerFilter.filter(
            query: "al",
            inMeetingNames: ["Walden Reed", "Alice Chen", "Malcolm Grant", "Alex Kim"]
        )

        #expect(output.candidates.first?.isCreateAction == true)
        #expect(output.candidates.first?.displayName == "al")
        let existingNames = output.candidates.dropFirst().map(\.displayName)
        #expect(existingNames == ["Alice Chen", "Alex Kim", "Walden Reed", "Malcolm Grant"])
    }

    // MARK: - Create vs exact match

    @Test("typed query with no exact match puts Add action first as default highlight")
    func createActionIsDefaultWhenNoExactMatch() {
        let output = SpeakerPickerFilter.filter(
            query: "  Alice ",
            currentClusterLabel: "Speaker 1",
            inMeetingNames: ["Alice Chen"]
        )

        let first = output.candidates.first
        #expect(first?.isCreateAction == true)
        #expect(first?.displayName == "Alice")
        #expect(first?.subtitle == "Add and assign to Speaker 1")
        #expect(output.defaultHighlightedID == first?.id)
    }

    @Test("exact case-insensitive match suppresses Add action and selects existing person")
    func exactMatchSuppressesCreateAction() {
        let output = SpeakerPickerFilter.filter(
            query: "blair hosie",
            currentClusterLabel: "Speaker 1",
            inMeetingNames: ["Blair Hosie"],
            profiles: [profile(7, "Blair Hosie")]
        )

        #expect(!output.candidates.contains { $0.isCreateAction })
        #expect(output.candidates.count == 1)
        #expect(output.defaultHighlightedID == output.candidates[0].id)
    }

    // MARK: - Merge clusters

    @Test("merge clusters respect allowMergeClusters and exclude current or reserved labels")
    func mergeClustersBehavior() {
        let enabled = SpeakerPickerFilter.filter(
            query: "",
            currentClusterLabel: "Speaker 1",
            activeClusterLabels: ["Speaker 1", "Speaker 2", "Speaker 3", "You", "Others"],
            allowMergeClusters: true
        )
        #expect(enabled.candidates.map(\.mergeClusterLabel) == ["Speaker 2", "Speaker 3"])

        let disabled = SpeakerPickerFilter.filter(
            query: "",
            currentClusterLabel: "Speaker 1",
            activeClusterLabels: ["Speaker 1", "Speaker 2"],
            allowMergeClusters: false
        )
        #expect(disabled.candidates.isEmpty)

        let noCurrentCluster = SpeakerPickerFilter.filter(
            query: "",
            currentClusterLabel: nil,
            activeClusterLabels: ["Speaker 1", "Speaker 2"],
            allowMergeClusters: true
        )
        #expect(noCurrentCluster.candidates.isEmpty)
    }

    // MARK: - Validation

    @Test("reserved labels, colons, newlines, and overly long names show validation errors")
    func nameValidation() {
        for invalid in ["You", "you", "Others", "Speaker 1", "speaker 12", "Local speaker", "Local speaker 2", "Multiple speakers", "Unknown speaker", "Alice: PM", "Alice\nBob"] {
            let result = SpeakerNameValidator.validate(invalid)
            if case .invalid = result {
                // expected
            } else {
                Issue.record("Expected invalid result for '\(invalid)', got \(result)")
            }

            let filtered = SpeakerPickerFilter.filter(query: invalid)
            #expect(filtered.validationError != nil)
            #expect(!filtered.candidates.contains { $0.isCreateAction })
        }

        let tooLong = String(repeating: "a", count: SpeakerNameValidator.maxLength + 1)
        if case .invalid = SpeakerNameValidator.validate(tooLong) {} else {
            Issue.record("Expected over-length name to fail validation")
        }

        for valid in ["Blair Hosie", "Mary-Ann O'Neil Jr.", "Alex (PM)"] {
            #expect(SpeakerNameValidator.validate(valid) == .valid(valid))
        }
        #expect(SpeakerNameValidator.validate("   \n ") == .empty)
    }

    // MARK: - Sample quotes & deterministic palette

    @Test("sample quote extractor returns concise first meaningful utterance per speaker")
    func sampleQuotes() {
        let transcript = """
        [10:00:00] You: Hi.
        [10:00:02] Speaker 1: Oh.
        [10:00:05] Speaker 1: We should ship the beta release right after Friday's design review.
        [10:00:12] Speaker 2: Sounds good, I will prep the release notes today.
        """

        let quotes = SpeakerSampleQuoteExtractor.sampleQuotes(
            for: ["Speaker 1", "Speaker 2", "Speaker 3"],
            in: transcript,
            maxLength: 40
        )

        #expect(quotes["Speaker 1"] == "We should ship the beta release right…")
        #expect(quotes["Speaker 2"] == "Sounds good, I will prep the release…")
        #expect(quotes["Speaker 3"] == nil)
    }

    @Test("speaker color palette is deterministic for identical speaker names")
    func colorPaletteDeterminism() {
        #expect(SpeakerColorPalette.color(for: "Blair Hosie") == SpeakerColorPalette.color(for: "  blair hosie "))
        #expect(SpeakerColorPalette.color(for: "You") == MuesliTheme.accentText)
        #expect(SpeakerColorPalette.color(for: "Others") == MuesliTheme.textTertiary)
    }

    /// Four of these names hash to the same swatch, as four people in one real meeting did.
    private static let collidingMeeting = [
        "Alex Lindqvist", "Dana Hosie", "Frankie Chen", "Frankie Okafor",
        "Casey Hosie", "Dana Chen", "Speaker 4",
    ]

    @Test("people in one meeting get distinct colors even when their names hash alike")
    func rosterSeparatesCollidingNames() {
        let indices = SpeakerColorPalette.swatchIndices(for: Self.collidingMeeting)
        #expect(indices.count == Self.collidingMeeting.count)
        #expect(Set(indices.values).count == Self.collidingMeeting.count)

        let roster = SpeakerColorRoster(names: Self.collidingMeeting)
        #expect(Set(Self.collidingMeeting.map { roster.color(for: $0) }).count == Self.collidingMeeting.count)
    }

    @Test("a meeting's colors do not depend on the order or spelling its names arrive in")
    func rosterIsOrderIndependent() {
        let forward = SpeakerColorPalette.swatchIndices(for: Self.collidingMeeting)
        let reversed = SpeakerColorPalette.swatchIndices(for: Self.collidingMeeting.reversed())
        let respelled = SpeakerColorPalette.swatchIndices(
            for: Self.collidingMeeting.map { "  \($0.uppercased()) " } + ["frankie chen"]
        )
        #expect(forward == reversed)
        #expect(forward == respelled)
    }

    @Test("a name joining the roster keeps everyone already in it on their color")
    func rosterExtensionIsSticky() {
        // "Alex Lindqvist" sorts first and hashes to Frankie Chen's swatch, so a roster rebuilt
        // from scratch would hand it Frankie's color and push Frankie to the next one.
        let existing = ["Frankie Chen", "Gray Chen"]
        let roster = SpeakerColorRoster(names: existing)
        let extended = roster.extended(with: existing + ["Alex Lindqvist"])

        for name in existing {
            #expect(extended.color(for: name) == roster.color(for: name))
        }
        let newcomer = extended.color(for: "Alex Lindqvist")
        #expect(!existing.map { extended.color(for: $0) }.contains(newcomer))
        #expect(SpeakerColorRoster(names: existing + ["Alex Lindqvist"]).color(for: "Frankie Chen") != roster.color(for: "Frankie Chen"))
        #expect(extended.extended(with: existing) == extended)
    }

    @Test("an email-only name and its compact form get the same color")
    func rosterTreatsEmailAsItsLocalPart() {
        let roster = SpeakerColorRoster(names: ["pat@example.com", "Dana Chen"])
        #expect(roster.color(for: "Pat") == roster.color(for: "pat@example.com"))
        #expect(SpeakerColorPalette.swatchIndices(for: ["pat@example.com", "pat"]).count == 1)
    }

    @Test("two email-only participants sharing a local part get distinct colors")
    func rosterSeparatesEmailsSharingLocalPart() {
        let roster = SpeakerColorRoster(names: ["pat@example.com", "pat@example.org"])
        #expect(roster.color(for: "pat@example.com") != roster.color(for: "pat@example.org"))

        let first = SpeakerColorRoster(names: ["pat@example.com"])
        let joined = first.reconciled(with: ["pat@example.com", "pat@example.org"])
        #expect(joined.color(for: "pat@example.com") == first.color(for: "pat@example.com"))
        #expect(joined.color(for: "pat@example.com") != joined.color(for: "pat@example.org"))
    }

    @Test("reconciling frees swatches of renamed clusters and removed unspoken entries")
    func rosterReconcileFreesRemovedAndRenamedSwatches() {
        // Four generic speakers appear, then each is named: reconciling must free the retired
        // "Speaker N" slots so a 5th live speaker never collides before all 8 swatches are in use.
        let clusters = ["Speaker 1", "Speaker 2", "Speaker 3", "Speaker 4"]
        let named = ["Alex Lindqvist", "Dana Hosie", "Frankie Chen", "Frankie Okafor"]
        var roster = SpeakerColorRoster(names: clusters)
        for index in clusters.indices {
            let current = Array(named.prefix(index + 1)) + Array(clusters.dropFirst(index + 1))
            roster = roster.reconciled(with: current)
        }
        let withFifth = roster.reconciled(with: named + ["Casey Hosie", "Dana Chen", "Gray Chen", "Blair Hosie"])
        let colors = (named + ["Casey Hosie", "Dana Chen", "Gray Chen", "Blair Hosie"]).map { withFifth.color(for: $0) }
        #expect(Set(colors).count == 8)
        for name in named {
            #expect(withFifth.color(for: name) == roster.color(for: name))
        }

        // Adding and removing unspoken typos must also free their swatches without moving active speakers.
        var typoRoster = SpeakerColorRoster(names: named)
        let typos = ["Typo A", "Typo B", "Typo C", "Typo D", "Typo E"]
        for typo in typos {
            typoRoster = typoRoster.reconciled(with: named + [typo])
            typoRoster = typoRoster.reconciled(with: named)
        }
        let afterTypos = typoRoster.reconciled(with: named + ["Casey Hosie", "Dana Chen", "Gray Chen", "Blair Hosie"])
        #expect(Set((named + ["Casey Hosie", "Dana Chen", "Gray Chen", "Blair Hosie"]).map { afterTypos.color(for: $0) }).count == 8)
        for name in named {
            #expect(afterTypos.color(for: name) == typoRoster.color(for: name))
        }
    }

    @Test("past eight people every name still gets a color, and You and Others keep theirs")
    func rosterBeyondPalette() {
        let names = (1...12).map { "Person \($0)" }
        let indices = SpeakerColorPalette.swatchIndices(for: names + ["You", "Others", "Unknown speaker", " "])
        #expect(indices.count == names.count)
        #expect(Set(indices.values).count == 8)

        let roster = SpeakerColorRoster(names: names + ["You"])
        #expect(roster.color(for: "You") == MuesliTheme.accentText)
        #expect(roster.color(for: "others") == MuesliTheme.textTertiary)
        #expect(roster.color(for: "Not In This Meeting") == SpeakerColorPalette.color(for: "Not In This Meeting"))
    }

    // MARK: - Quick-add participant filter

    @Test("quick-add participant filter excludes already attached participants and ranks create first")
    func participantQuickAddFilter() {
        let existing = [
            MeetingParticipant(meetingID: 1, participantIdentifier: "manual:1", displayName: "Blair Hosie", insertionOrder: 0)
        ]
        let candidates = MeetingParticipantQuickAddFilter.candidates(
            query: "Ken",
            existingParticipants: existing,
            profiles: [profile(1, "Blair Hosie"), profile(2, "Ken Thwaites")],
            knownPeople: [known("c1", "Kenji Sato", email: "kenji@example.com")]
        )

        #expect(candidates.map(\.displayName) == ["Ken", "Kenji Sato", "Ken Thwaites"])
        #expect(candidates[0].isCreateAction)
        #expect(!candidates.contains { $0.displayName.caseInsensitiveCompare("Blair Hosie") == .orderedSame })

        #expect(MeetingParticipantQuickAddFilter.isAlreadyAttached(name: "  blair hosie ", in: existing))
        #expect(!MeetingParticipantQuickAddFilter.isAlreadyAttached(name: "Ken", in: existing))
    }

    @Test("saved-meeting and live directory snapshots keep unmerged same-name attendee and saved voice deterministic")
    func savedMeetingTranscriptSnapshotIsDeterministicAcrossUnmergedSameNamePeople() {
        for (voicePersonID, attendeePersonID) in [
            ("person:aaa-voice", "person:zzz-cal"),
            ("person:zzz-voice", "person:aaa-cal"),
        ] {
            let voiceProfile = SpeakerProfileSummary(
                id: 7,
                name: "Dana",
                voiceprintCount: 2,
                meetingCount: 1,
                personID: voicePersonID
            )
            // Email-fallback attendee displayName compacts via compactDisplayName -> "dana", matching the saved voice name.
            let participants = [
                MeetingParticipant(
                    meetingID: 42,
                    participantIdentifier: "email:dana@example.test",
                    displayName: "dana@example.test",
                    emailAddress: "dana@example.test",
                    insertionOrder: 0,
                    personID: attendeePersonID
                )
            ]
            // Simulate DictationStore.searchMeetingPeople ORDER BY display_name, person.id.
            let knownPeople = [
                MeetingParticipantDraft(participantIdentifier: voicePersonID, displayName: "Dana", personID: voicePersonID),
                MeetingParticipantDraft(participantIdentifier: attendeePersonID, displayName: "dana", emailAddress: "dana@example.test", personID: attendeePersonID),
            ].sorted { ($0.personID ?? "") < ($1.personID ?? "") }

            let savedSnapshot = LiveSpeakerDirectorySnapshot.makeForSavedMeeting(
                speakers: [MeetingSpeaker(label: "Speaker 1", profileID: nil, profileName: nil, hasVoiceprintSource: true, hasVoiceprintFromMeeting: false)],
                profiles: [voiceProfile],
                participants: participants,
                knownPeople: knownPeople
            )
            let filtered = SpeakerPickerFilter.filter(
                query: "",
                currentClusterLabel: "Speaker 1",
                inMeetingNames: savedSnapshot.inMeetingNames,
                inMeetingPeople: savedSnapshot.inMeetingPeople,
                profiles: savedSnapshot.profiles,
                knownPeople: savedSnapshot.knownPeople,
                activeClusterLabels: savedSnapshot.activeClusterLabels
            )
            let inMeetingRow = filtered.candidates.first { $0.section == .inMeeting && $0.displayName.caseInsensitiveCompare("dana") == .orderedSame }
            let savedVoiceRow = filtered.candidates.first { $0.section == .savedProfiles && $0.profileID == 7 }
            #expect(inMeetingRow?.participantIdentifier == "email:dana@example.test")
            #expect(inMeetingRow?.personID == attendeePersonID)
            #expect(inMeetingRow?.profileID == nil)
            #expect(savedVoiceRow?.displayName == "Dana")
            #expect(savedVoiceRow?.personID == voicePersonID)
            #expect(savedVoiceRow?.participantIdentifier != "email:dana@example.test")

            var liveStore = LiveMeetingSpeakerStore()
            liveStore.syncParticipants(participants)
            let liveSnapshot = LiveSpeakerDirectorySnapshot.make(
                store: liveStore,
                profiles: [voiceProfile],
                participants: participants
            )
            #expect(liveSnapshot.inMeetingPeople.first?.participantIdentifier == "email:dana@example.test")
            #expect(liveSnapshot.inMeetingPeople.first?.personID == attendeePersonID)
            #expect(liveSnapshot.inMeetingPeople.first?.displayName == "dana")

            // Adding the email-only attendee via live picker must deduplicate against the synced roster entry
            // (preserving its source participantIdentifier for removal) and carry personID into reconciliation.
            let added = try? liveStore.addSpeaker(
                name: liveSnapshot.inMeetingPeople[0].displayName,
                profileID: nil,
                participantIdentifier: liveSnapshot.inMeetingPeople[0].participantIdentifier,
                personID: liveSnapshot.inMeetingPeople[0].personID
            )
            let participantEntries = liveStore.entries.filter { !$0.isSelf && !$0.isGenericCluster }
            #expect(participantEntries.count == 1)
            #expect(added?.participantIdentifier == "email:dana@example.test")
            #expect(added?.personID == attendeePersonID)

            // Assigning saved namesake Dana B to Speaker 1 while attendee Dana A is on the roster
            // must NOT reuse Dana A's entry, and assigning Speaker 2 to Dana A keeps them separate!
            _ = liveStore.appendTurn(
                source: "Others",
                startSeconds: 0,
                endSeconds: 12,
                timestampLabel: "00:00",
                liveClusterID: "Speaker 1",
                text: "Hello"
            )
            _ = liveStore.appendTurn(
                source: "Others",
                startSeconds: 13,
                endSeconds: 25,
                timestampLabel: "00:13",
                liveClusterID: "Speaker 2",
                text: "Hi there"
            )
            let savedAssigned = try? liveStore.assignCluster(
                "Speaker 1",
                to: .savedProfile(id: 7, name: "Dana", personID: voicePersonID)
            )
            let attendeeAssigned = try? liveStore.assignCluster(
                "Speaker 2",
                to: .participant(identifier: "email:dana@example.test", name: "Dana", personID: attendeePersonID)
            )
            #expect(savedAssigned?.id != attendeeAssigned?.id)
            #expect(savedAssigned?.profileID == 7)
            #expect(savedAssigned?.personID == voicePersonID)
            #expect(attendeeAssigned?.profileID == nil)
            #expect(attendeeAssigned?.personID == attendeePersonID)
            let reconciled = LiveSpeakerReconciler.reconcile(
                diarizationSegments: nil,
                liveInput: liveStore.reconciliationSnapshot(),
                speakerEmbeddings: [:]
            )
            #expect(reconciled.observations.contains(where: { $0.assignedProfileID == 7 && $0.assignedPersonID == voicePersonID }))
            #expect(reconciled.observations.contains(where: { $0.assignedProfileID == nil && $0.assignedPersonID == attendeePersonID }))

            // End-to-end check with formattingSpeakerNames when a same-meeting namesake collides with Dana B:
            // storeNames overrides liveClusterNames so transcript label == speakers row label for BOTH speakers!
            let formattingNames = reconciled.formattingSpeakerNames(
                resolvedFromStore: ["Speaker 1": "Dana", "Speaker 2": "Speaker 2"],
                renderNames: true
            )
            #expect(formattingNames["Speaker 1"] == "Dana")
            #expect(formattingNames["Speaker 2"] == "Speaker 2")
        }
    }

    @Test("duplicate directory pairs collapse into connected N-way groups so 3+ records merge in one step")
    func duplicatePairsGroupIntoConnectedComponents() {
        let pairs = [
            DuplicateMeetingPeople(
                first: MeetingParticipantDraft(participantIdentifier: "person:ken-1", displayName: "Ken Thwaites", personID: "person:ken-1"),
                second: MeetingParticipantDraft(participantIdentifier: "person:ken-2", displayName: "Ken Thwaites", personID: "person:ken-2"),
                evidence: "voice_profile_name"
            ),
            DuplicateMeetingPeople(
                first: MeetingParticipantDraft(participantIdentifier: "person:ken-1", displayName: "Ken Thwaites", personID: "person:ken-1"),
                second: MeetingParticipantDraft(participantIdentifier: "person:ken-3", displayName: "Ken Thwaites", personID: "person:ken-3"),
                evidence: "meeting_speaker_name"
            ),
            DuplicateMeetingPeople(
                first: MeetingParticipantDraft(participantIdentifier: "person:blair-1", displayName: "Blair Hosie", personID: "person:blair-1"),
                second: MeetingParticipantDraft(participantIdentifier: "person:blair-2", displayName: "Blair Hosie", personID: "person:blair-2"),
                evidence: "meeting_speaker_name"
            ),
            DuplicateMeetingPeople(
                first: MeetingParticipantDraft(participantIdentifier: "person:brian-1", displayName: "Brian", personID: "person:brian-1"),
                second: MeetingParticipantDraft(participantIdentifier: "person:brian-2", displayName: "Brian Appelman", personID: "person:brian-2"),
                evidence: "brian@v12investments.com"
            ),
        ]

        let groups = PeopleDuplicateGroup.grouped(from: pairs)
        #expect(groups.count == 3)

        let blair = groups.first { $0.personIDs.contains("person:blair-1") }
        #expect(blair?.personIDs == ["person:blair-1", "person:blair-2"])
        #expect(blair?.title == "Blair Hosie (2 records)")

        let ken = groups.first { $0.personIDs.contains("person:ken-1") }
        #expect(ken?.personIDs == ["person:ken-1", "person:ken-2", "person:ken-3"])
        #expect(ken?.title == "Ken Thwaites (3 records)")
        #expect(ken?.primaryEvidence == "meeting_speaker_name")

        let brian = groups.first { $0.personIDs.contains("person:brian-1") }
        #expect(brian?.personIDs == ["person:brian-1", "person:brian-2"])
        #expect(brian?.title == "Brian · Brian Appelman")
        #expect(brian?.primaryEvidence == "brian@v12investments.com")
    }

    @Test("current-user calendar attendee is excluded and live speaker store skips self names")
    func currentUserAttendeeAndSelfNamesExcluded() {
        #expect(CalendarAttendee(
            identifier: "mailto:sam@example.test",
            displayName: "Samuel Reed",
            emailAddress: "mailto:sam@example.test",
            isCurrentUser: true
        ) == nil)

        let other = CalendarAttendee(
            identifier: "mailto:alex@example.test",
            displayName: "Alex Chen",
            emailAddress: "mailto:alex@example.test",
            isCurrentUser: false
        )
        #expect(other?.displayName == "Alex Chen")

        var store = LiveMeetingSpeakerStore(isInPerson: false)
        store.syncParticipants([
            MeetingParticipant(meetingID: 1, participantIdentifier: "email:sam@example.test", displayName: "Samuel Reed", emailAddress: "sam@example.test", insertionOrder: 0),
            MeetingParticipant(meetingID: 1, participantIdentifier: "email:alex@example.test", displayName: "Alex Chen", emailAddress: "alex@example.test", insertionOrder: 1),
        ], selfNames: ["samuel reed", "samuelreed"])

        let nonSelfNames = store.entries.filter { !$0.isSelf }.map(\.displayName)
        #expect(nonSelfNames == ["Alex Chen"])
    }

    @Test("floating transcript panel model adopts and resets the meeting speaker color roster")
    @MainActor
    func floatingTranscriptPanelAdoptsMeetingSpeakerColorRoster() {
        var store = LiveMeetingSpeakerStore()
        let participants = Self.collidingMeeting.enumerated().map { index, name in
            MeetingParticipant(
                meetingID: 7,
                participantIdentifier: "manual:\(index)",
                displayName: name,
                insertionOrder: index
            )
        }
        store.syncParticipants(participants)
        let names = MeetingSpeakerColorScope.liveSpeakerNames(store: store, participants: participants)
        let roster = SpeakerColorRoster(names: names)

        let model = FloatingMeetingTranscriptModel()
        model.update(
            transcript: "[00:00:01] Alex Lindqvist: hi\n[00:00:03] Dana Hosie: hello\n",
            partialYou: "",
            partialOthers: "",
            speakerColorRoster: roster
        )
        #expect(model.speakerColorRoster == roster)
        let colors = Self.collidingMeeting.map { model.speakerColorRoster.color(for: $0) }
        #expect(Set(colors).count == Self.collidingMeeting.count)

        model.reset()
        #expect(model.speakerColorRoster == SpeakerColorRoster())
    }
}
