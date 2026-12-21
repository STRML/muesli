import MuesliCore
import SwiftUI

/// Contacts-style Person Card: editable canonical name, multi-value emails & phones
/// with optional labels, aliases, linked N:1 voiceprints, unified meetings list, and Merge.
struct PersonDetailCardView: View {
    let controller: MuesliController
    let personID: String
    let onBack: () -> Void
    let onStartMerge: ([String]) -> Void
    let onSelectMeeting: (Int64) -> Void

    @State private var detail: MeetingPersonDetail?
    @State private var editedName = ""
    @State private var isEditingName = false
    @State private var newEmail = ""
    @State private var newEmailLabel = "work"
    @State private var isAddingEmail = false
    @State private var newPhone = ""
    @State private var newPhoneLabel = "mobile"
    @State private var isAddingPhone = false
    @State private var newAlias = ""
    @State private var isAddingAlias = false
    @State private var meetings: [GlobalSearchResult] = []
    @State private var moreMeetings = false
    @State private var displayedMeetingsRevision: [Int64]?
    @State private var meetingPageGeneration = UUID()
    @State private var isConfirmingDeleteVoice = false
    @State private var errorMessage: String?
    @State private var busy = false
    @State private var revision = 0

    private static let emailLabels = ["work", "home", "other"]
    private static let phoneLabels = ["mobile", "work", "home", "other"]

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            topBar
            if let detail {
                nameHeader(detail)
                emailsCard(detail)
                phonesCard(detail)
                aliasesCard(detail)
                voiceCard(detail)
                meetingsCard(detail)
            } else {
                Text("Person not found.")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.destructiveText)
            }
        }
        .task(id: "\(personID)|\(revision)") {
            await reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingParticipantsDidChange)) { _ in revision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .meetingSpeakersDidChange)) { _ in revision += 1 }
        .confirmationDialog(
            "Delete voice profile for \(detail?.displayName ?? "this person")?",
            isPresented: $isConfirmingDeleteVoice,
            titleVisibility: .visible
        ) {
            Button("Delete Voice Profile", role: .destructive) {
                Task { await deleteVoiceProfiles() }
            }
        } message: {
            Text("Removes every voiceprint and speaker profile linked to this person. Names already written into transcripts stay.")
        }
    }

    private var topBar: some View {
        HStack {
            Button(action: onBack) {
                Label("People", systemImage: "chevron.left")
                    .font(MuesliTheme.callout().weight(.medium))
                    .padding(.horizontal, 8)
                    .frame(minHeight: 28)
            }
            .buttonStyle(.muesli(.quiet))
            Spacer()
            if let detail {
                Button {
                    onStartMerge([detail.id])
                } label: {
                    Label("Merge…", systemImage: "person.2.fill")
                        .font(MuesliTheme.callout().weight(.medium))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 30)
                }
                .buttonStyle(.muesli(.secondary))
                .disabled(busy)
            }
        }
    }

    private func nameHeader(_ detail: MeetingPersonDetail) -> some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Circle()
                .fill(SpeakerColorPalette.color(for: detail.displayName).opacity(0.20))
                .frame(width: 40, height: 40)
                .overlay {
                    Text(String(detail.displayName.prefix(1)).uppercased())
                        .font(MuesliTheme.headline())
                        .foregroundStyle(SpeakerColorPalette.color(for: detail.displayName))
                }
            if isEditingName {
                TextField("Canonical name", text: $editedName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await saveDisplayName() } }
                Button {
                    Task { await saveDisplayName() }
                } label: {
                    Text("Save")
                        .font(MuesliTheme.callout().weight(.medium))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 28)
                }
                .buttonStyle(.muesli(.primary))
                .disabled(busy || editedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button {
                    isEditingName = false
                } label: {
                    Text("Cancel")
                        .font(MuesliTheme.callout())
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                }
                .buttonStyle(.muesli(.quiet))
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(detail.displayName)
                        .font(MuesliTheme.title2())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(subtitleCounts(detail))
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer()
                Button {
                    editedName = detail.displayName
                    isEditingName = true
                } label: {
                    Text("Rename")
                        .font(MuesliTheme.callout())
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                }
                .buttonStyle(.muesli(.quiet))
                .disabled(busy)
            }
        }
    }

    private func emailsCard(_ detail: MeetingPersonDetail) -> some View {
        sectionCard("Emails", addLabel: "Add email", isAdding: $isAddingEmail) {
            if detail.emails.isEmpty && !isAddingEmail {
                emptyFieldRow("No emails yet")
            }
            ForEach(detail.emails) { item in
                HStack(spacing: MuesliTheme.spacing8) {
                    if let label = item.label {
                        fieldLabelPill(label)
                    }
                    Text(item.email)
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textPrimary)
                        .textSelection(.enabled)
                    Spacer()
                    removeFieldButton("Remove \(item.email)") {
                        Task { await removeEmail(item) }
                    }
                }
            }
            if isAddingEmail {
                HStack(spacing: MuesliTheme.spacing8) {
                    Picker("Label", selection: $newEmailLabel) {
                        ForEach(Self.emailLabels, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 84)
                    TextField("name@example.com", text: $newEmail)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await addEmail() } }
                    Button {
                        Task { await addEmail() }
                    } label: {
                        Text("Add")
                            .font(MuesliTheme.callout().weight(.medium))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 28)
                    }
                    .buttonStyle(.muesli(.primary))
                    .disabled(busy)
                }
            }
        }
    }

    private func phonesCard(_ detail: MeetingPersonDetail) -> some View {
        sectionCard("Phones", addLabel: "Add phone", isAdding: $isAddingPhone) {
            if detail.phones.isEmpty && !isAddingPhone {
                emptyFieldRow("No phone numbers yet")
            }
            ForEach(detail.phones) { item in
                HStack(spacing: MuesliTheme.spacing8) {
                    if let label = item.label {
                        fieldLabelPill(label)
                    }
                    Text(item.displayPhone)
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textPrimary)
                        .textSelection(.enabled)
                    Spacer()
                    removeFieldButton("Remove \(item.displayPhone)") {
                        Task { await removePhone(item) }
                    }
                }
            }
            if isAddingPhone {
                HStack(spacing: MuesliTheme.spacing8) {
                    Picker("Label", selection: $newPhoneLabel) {
                        ForEach(Self.phoneLabels, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 84)
                    TextField("+1 (617) 555-0100", text: $newPhone)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await addPhone() } }
                    Button {
                        Task { await addPhone() }
                    } label: {
                        Text("Add")
                            .font(MuesliTheme.callout().weight(.medium))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 28)
                    }
                    .buttonStyle(.muesli(.primary))
                    .disabled(busy)
                }
            }
        }
    }

    private func aliasesCard(_ detail: MeetingPersonDetail) -> some View {
        sectionCard("Aliases", addLabel: "Add alias", isAdding: $isAddingAlias) {
            if detail.aliases.isEmpty && !isAddingAlias {
                emptyFieldRow("No aliases yet")
            }
            ForEach(detail.aliases) { item in
                HStack(spacing: MuesliTheme.spacing8) {
                    Text(item.alias)
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Spacer()
                    removeFieldButton("Remove alias \(item.alias)") {
                        Task { await removeAlias(item) }
                    }
                }
            }
            if isAddingAlias {
                HStack(spacing: MuesliTheme.spacing8) {
                    TextField("Nickname or former name", text: $newAlias)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await addAlias() } }
                    Button {
                        Task { await addAlias() }
                    } label: {
                        Text("Add")
                            .font(MuesliTheme.callout().weight(.medium))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 28)
                    }
                    .buttonStyle(.muesli(.primary))
                    .disabled(busy)
                }
            }
        }
    }

    private func voiceCard(_ detail: MeetingPersonDetail) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            Text("Voice")
                .font(MuesliTheme.caption().weight(.semibold))
                .foregroundStyle(MuesliTheme.textSecondary)
            HStack(spacing: MuesliTheme.spacing8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(voiceSummary(detail))
                        .font(MuesliTheme.callout().weight(.medium))
                        .foregroundStyle(MuesliTheme.textPrimary)
                    if detail.speakerProfiles.count > 1 {
                        Text("Linked labels: \(detail.speakerProfiles.map(\.name).joined(separator: ", "))")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textSecondary)
                    } else {
                        Text("Voiceprints stay on this Mac and are never synced.")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                }
                Spacer()
                if detail.totalVoiceprintCount > 0 {
                    Button {
                        Task { await forgetVoiceprints() }
                    } label: {
                        Text("Forget Voiceprints")
                            .font(MuesliTheme.callout().weight(.medium))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 30)
                    }
                    .buttonStyle(.muesli(.secondary))
                    .disabled(busy)
                }
                if !detail.speakerProfiles.isEmpty {
                    Button(role: .destructive) {
                        isConfirmingDeleteVoice = true
                    } label: {
                        Text("Delete Voice Profile")
                            .font(MuesliTheme.callout().weight(.medium))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 30)
                    }
                    .buttonStyle(.muesli(.destructive))
                    .disabled(busy)
                }
            }
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay {
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func meetingsCard(_ detail: MeetingPersonDetail) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            Text("Meetings (\(detail.meetingCount))")
                .font(MuesliTheme.caption().weight(.semibold))
                .foregroundStyle(MuesliTheme.textSecondary)
            if meetings.isEmpty {
                emptyFieldRow("No meetings found.")
            } else {
                ForEach(meetings) { meeting in
                    Button {
                        if let id = Int64(meeting.sourceID) { onSelectMeeting(id) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(meeting.title).font(MuesliTheme.headline())
                                Text(meeting.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(MuesliTheme.caption())
                                    .foregroundStyle(MuesliTheme.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(MuesliTheme.textSecondary)
                        }
                        .padding(10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if moreMeetings {
                    Button {
                        Task { await loadMeetings(detail.asParticipantDraft, append: true) }
                    } label: {
                        Text("Show more meetings")
                            .font(MuesliTheme.callout())
                            .padding(.horizontal, 10)
                            .frame(minHeight: 28)
                    }
                    .buttonStyle(.muesli(.quiet))
                    .disabled(busy)
                }
            }
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay {
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func sectionCard<Content: View>(
        _ title: String,
        addLabel: String,
        isAdding: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack {
                Text(title)
                    .font(MuesliTheme.caption().weight(.semibold))
                    .foregroundStyle(MuesliTheme.textSecondary)
                Spacer()
                Button {
                    isAdding.wrappedValue.toggle()
                } label: {
                    Text(isAdding.wrappedValue ? "Done" : "+ \(addLabel)")
                        .font(MuesliTheme.caption().weight(.medium))
                        .padding(.horizontal, 8)
                        .frame(minHeight: 26)
                }
                .buttonStyle(.muesli(.quiet))
            }
            content()
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay {
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func fieldLabelPill(_ text: String) -> some View {
        Text(text)
            .font(MuesliTheme.metadata())
            .foregroundStyle(MuesliTheme.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(MuesliTheme.backgroundBase)
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func emptyFieldRow(_ text: String) -> some View {
        Text(text)
            .font(MuesliTheme.caption())
            .foregroundStyle(MuesliTheme.textTertiary)
    }

    private func removeFieldButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "minus.circle")
                .foregroundStyle(MuesliTheme.textTertiary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .disabled(busy)
    }

    private func subtitleCounts(_ detail: MeetingPersonDetail) -> String {
        let meetingsText = detail.meetingCount == 1 ? "1 meeting" : "\(detail.meetingCount) meetings"
        let voiceText = detail.totalVoiceprintCount == 0
            ? "No voiceprint"
            : (detail.totalVoiceprintCount == 1 ? "1 voiceprint" : "\(detail.totalVoiceprintCount) voiceprints")
        return "\(meetingsText) · \(voiceText)"
    }

    private func voiceSummary(_ detail: MeetingPersonDetail) -> String {
        switch detail.totalVoiceprintCount {
        case 0: return "No voiceprint yet"
        case 1: return "1 voiceprint saved"
        default: return "\(detail.totalVoiceprintCount) voiceprints saved"
        }
    }

    private func reload() async {
        do {
            let loaded = try await controller.globalSearchWorker.personDetail(id: personID)
            guard !Task.isCancelled else { return }
            detail = loaded
            errorMessage = nil
            if let loaded {
                await loadMeetings(loaded.asParticipantDraft, append: false)
            } else {
                meetings = []
                moreMeetings = false
            }
        } catch is CancellationError {} catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performMutation(_ work: () async throws -> Void, onSuccess: () -> Void = {}) async {
        busy = true
        defer { busy = false }
        do {
            try await work()
            onSuccess()
            controller.notifyPeopleAndSpeakersChanged()
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveDisplayName() async {
        await performMutation({
            try await controller.globalSearchWorker.updatePersonDisplayName(id: personID, name: editedName)
        }, onSuccess: { isEditingName = false })
    }

    private func addEmail() async {
        await performMutation({
            try await controller.globalSearchWorker.addPersonEmail(personID: personID, email: newEmail, label: newEmailLabel)
        }, onSuccess: { newEmail = ""; isAddingEmail = false })
    }

    private func removeEmail(_ item: MeetingPersonEmail) async {
        await performMutation {
            try await controller.globalSearchWorker.removePersonEmail(personID: personID, email: item.email, sourceIdentifier: item.sourceIdentifier)
        }
    }

    private func addPhone() async {
        await performMutation({
            try await controller.globalSearchWorker.addPersonPhone(personID: personID, phone: newPhone, label: newPhoneLabel)
        }, onSuccess: { newPhone = ""; isAddingPhone = false })
    }

    private func removePhone(_ item: MeetingPersonPhone) async {
        await performMutation {
            try await controller.globalSearchWorker.removePersonPhone(personID: personID, normalizedPhone: item.normalizedPhone, sourceIdentifier: item.sourceIdentifier)
        }
    }

    private func addAlias() async {
        await performMutation({
            try await controller.globalSearchWorker.addPersonAlias(personID: personID, alias: newAlias)
        }, onSuccess: { newAlias = ""; isAddingAlias = false })
    }

    private func removeAlias(_ item: MeetingPersonAlias) async {
        await performMutation {
            try await controller.globalSearchWorker.removePersonAlias(personID: personID, alias: item.alias, sourceIdentifier: item.sourceIdentifier)
        }
    }

    private func forgetVoiceprints() async {
        await performMutation({
            try await controller.globalSearchWorker.forgetPersonVoiceprints(personID: personID)
        }, onSuccess: {
            if case .idle = controller.appState.voiceprintBackfillState {
                controller.refreshVoiceprintBackfillEligibility()
            }
        })
    }

    private func deleteVoiceProfiles() async {
        await performMutation {
            try await controller.globalSearchWorker.deletePersonVoiceProfiles(personID: personID)
        }
    }

    private func loadMeetings(_ person: MeetingParticipantDraft, append: Bool) async {
        guard !append || !busy else { return }
        if !append { meetingPageGeneration = UUID() }
        let generation = meetingPageGeneration
        if append { busy = true }
        defer { if append { busy = false } }
        do {
            let token = try await controller.globalSearchWorker.changeToken()
            guard !Task.isCancelled, meetingPageGeneration == generation else { return }
            if append, displayedMeetingsRevision != token {
                await loadMeetings(person, append: false)
                return
            }
            var request = GlobalSearchQuery(text: "", kinds: [.meeting], person: person, limit: 101)
            if append { request.offset = meetings.count }
            let found = try await controller.globalSearchWorker.search(request)
            guard !Task.isCancelled, meetingPageGeneration == generation else { return }
            let latest = try await controller.globalSearchWorker.changeToken()
            guard !Task.isCancelled, meetingPageGeneration == generation else { return }
            if latest != token {
                if append { await loadMeetings(person, append: false) }
                return
            }
            if append { meetings.append(contentsOf: found.prefix(100)) }
            else { meetings = Array(found.prefix(100)) }
            moreMeetings = found.count > 100
            displayedMeetingsRevision = latest
        } catch is CancellationError {} catch {
            errorMessage = "Meetings couldn’t load."
        }
    }
}
