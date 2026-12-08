// Purpose: Gives one meeting's speaker chips, dots and transcript bars the same distinct colors
// Created: 2026-12-02

import MuesliCore
import SwiftUI

/// Sets `speakerColorRoster` for a meeting from its people: saved participants and speakers,
/// and while it records, the live speaker bar's names. The live store changes on every caption,
/// so it is read here, in a modifier, which re-runs alone; the detail view it wraps does not.
struct MeetingSpeakerColorScope: ViewModifier {
    let meetingID: Int64
    let controller: MuesliController
    let appState: AppState

    /// Keyed by meeting: the detail view keeps this state when it switches meetings, and a load
    /// for the previous meeting can finish after the switch.
    @State private var savedByMeeting: [Int64: [String]] = [:]
    /// Only the newest load may write, so an earlier read that finishes last cannot win.
    @State private var latestLoad = 0
    @State private var roster = SpeakerColorRoster()
    @State private var rosterMeetingID: Int64?

    private struct RosterInput: Equatable {
        let meetingID: Int64
        let names: [String]
    }

    func body(content: Content) -> some View {
        content
            .environment(\.speakerColorRoster, roster)
            .onChange(of: RosterInput(meetingID: meetingID, names: savedNames + liveNames), initial: true) { _, input in
                let base = rosterMeetingID == input.meetingID ? roster : SpeakerColorRoster()
                rosterMeetingID = input.meetingID
                let next = base.reconciled(with: input.names)
                if next != roster { roster = next }
            }
            .task(id: meetingID) { await reloadSavedNames() }
            .onReceive(NotificationCenter.default.publisher(for: .meetingParticipantsDidChange)) { reload(on: $0) }
            .onReceive(NotificationCenter.default.publisher(for: .meetingSpeakersDidChange)) { reload(on: $0) }
    }

    private var savedNames: [String] {
        savedByMeeting[meetingID] ?? []
    }

    private var liveNames: [String] {
        guard appState.liveMeetingTranscriptOwnerID == meetingID else { return [] }
        return Self.liveSpeakerNames(
            store: appState.liveMeetingSpeakerStore,
            participants: appState.liveMeetingParticipants
        )
    }

    static func liveSpeakerNames(
        store: LiveMeetingSpeakerStore,
        participants: [MeetingParticipant]
    ) -> [String] {
        let speakers = store.entries.filter { !$0.isSelf }.map(\.displayName)
        return speakers + participants.map(participantName)
    }

    private func reload(on notification: Notification) {
        if let id = notification.object as? Int64, id != meetingID { return }
        Task { await reloadSavedNames() }
    }

    private func reloadSavedNames() async {
        let meetingID = meetingID
        latestLoad += 1
        let load = latestLoad
        async let participants = (try? controller.meetingParticipants(meetingID: meetingID)) ?? []
        async let speakers = (try? controller.meetingSpeakers(meetingID: meetingID)) ?? []
        let names = await participants.map(Self.participantName) + speakers.map { $0.profileName ?? $0.label }
        guard load == latestLoad else { return }
        savedByMeeting[meetingID] = names
    }

    private static func participantName(_ participant: MeetingParticipant) -> String {
        let trimmed = participant.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return MeetingContactIdentity.compactDisplayName(participant.displayName, emailAddress: participant.emailAddress)
    }
}
