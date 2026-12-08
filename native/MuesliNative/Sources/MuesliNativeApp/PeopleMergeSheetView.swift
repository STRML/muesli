import MuesliCore
import SwiftUI

/// Contacts-style N-way / 3-way person merge sheet.
/// Automatically proposes the richest contact as the surviving target and the best
/// human display name as the canonical label; both can be overridden before merging.
struct PeopleMergeSheetView: View {
    let controller: MuesliController
    let initialPersonIDs: [String]
    let onMerged: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedIDs: [String] = []
    @State private var selectedDetails: [MeetingPersonDetail] = []
    @State private var searchQuery = ""
    @State private var searchResults: [MeetingPersonSummary] = []
    @State private var targetID = ""
    @State private var canonicalName = ""
    @State private var hasEditedCanonicalName = false
    @State private var errorMessage: String?
    @State private var isBusy = false
    @State private var isRefreshingSelection = false
    @State private var selectionGeneration = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            ScrollView {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
                    headerSection
                    selectedPeopleSection
                    addMoreSection
                    if selectedDetails.count >= 2 {
                        canonicalTargetSection
                        combinedPreviewSection
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.destructiveText)
                    }
                }
                .padding(.bottom, MuesliTheme.spacing4)
            }
            footerButtons
        }
        .padding(MuesliTheme.spacing20)
        .frame(minWidth: 580, idealWidth: 640, maxWidth: 720, minHeight: 460, idealHeight: 540)
        .background(MuesliTheme.backgroundBase)
        .task {
            selectedIDs = Array(NSOrderedSet(array: initialPersonIDs)).compactMap { $0 as? String }
            await refreshSelection()
        }
        .task(id: searchQuery) {
            await refreshSearch()
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            Text("Merge People")
                .font(MuesliTheme.title2())
                .foregroundStyle(MuesliTheme.textPrimary)
            Text("Combine emails, phone numbers, aliases, voiceprints, and meetings into one canonical contact. You can undo this from Merged people.")
                .font(MuesliTheme.callout())
                .foregroundStyle(MuesliTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var selectedPeopleSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            Text("Selected (\(selectedDetails.count))")
                .font(MuesliTheme.caption().weight(.semibold))
                .foregroundStyle(MuesliTheme.textSecondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: MuesliTheme.spacing8) {
                    ForEach(selectedDetails) { detail in
                        selectedChip(detail)
                    }
                }
            }
        }
    }

    private func selectedChip(_ detail: MeetingPersonDetail) -> some View {
        let hint = detailDistinguishingHint(detail)
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(detail.displayName)
                    .font(MuesliTheme.callout().weight(.medium))
                    .foregroundStyle(MuesliTheme.textPrimary)
                if let hint {
                    Text(hint)
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }
            if selectedDetails.count > 1 {
                Button {
                    selectedIDs.removeAll { $0 == detail.id }
                    selectedDetails.removeAll { $0.id == detail.id }
                    if targetID == detail.id { targetID = selectedDetails.first?.id ?? "" }
                    Task { await refreshSelection() }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(MuesliTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(detail.displayName) from merge")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        .overlay {
            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var addMoreSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            TextField("Add another person to this merge…", text: $searchQuery)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search people to add to merge")
            let candidates = searchResults.filter { !selectedIDs.contains($0.id) }
            if !candidates.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(candidates.prefix(8)) { person in
                            candidateRow(person)
                        }
                    }
                }
                .frame(maxHeight: 140)
                .background(MuesliTheme.backgroundRaised)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                .overlay {
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func candidateRow(_ person: MeetingPersonSummary) -> some View {
        Button {
            selectedIDs.append(person.id)
            Task { await refreshSelection() }
        } label: {
            HStack(spacing: MuesliTheme.spacing8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.displayName)
                        .font(MuesliTheme.callout().weight(.medium))
                        .foregroundStyle(MuesliTheme.textPrimary)
                    if let subtitle = candidateSubtitle(person) {
                        Text(subtitle)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                }
                Spacer()
                Image(systemName: "plus.circle")
                    .foregroundStyle(MuesliTheme.accentText)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var canonicalTargetSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack {
                Text("Primary contact")
                    .font(MuesliTheme.caption().weight(.semibold))
                    .foregroundStyle(MuesliTheme.textSecondary)
                Spacer()
                Picker("Primary contact", selection: $targetID) {
                    ForEach(selectedDetails) { detail in
                        Text(pickerOptionLabel(detail)).tag(detail.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 320)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Canonical name")
                    .font(MuesliTheme.caption().weight(.semibold))
                    .foregroundStyle(MuesliTheme.textSecondary)
                TextField("Canonical name", text: $canonicalName)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: canonicalName) { _, _ in
                        hasEditedCanonicalName = true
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

    private var combinedPreviewSection: some View {
        let allEmails = Array(Set(selectedDetails.flatMap { $0.emails.map { $0.email.lowercased() } })).sorted()
        let allPhones = Array(Set(selectedDetails.flatMap { $0.phones.map(\.displayPhone) })).sorted()
        let totalVoiceprints = selectedDetails.reduce(0) { $0 + $1.totalVoiceprintCount }
        let mergedAliasNames = selectedDetails
            .map(\.displayName)
            .filter { name in
                name.caseInsensitiveCompare(canonicalName.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame
                    && !allEmails.contains(name.lowercased())
                    && !DictationStore.isReservedSpeakerName(name)
            }
        let existingAliases = selectedDetails.flatMap { $0.aliases.map(\.alias) }
        let allAliases = Array(Set(existingAliases + mergedAliasNames)).sorted()

        return VStack(alignment: .leading, spacing: 6) {
            Text("Combined contact preview")
                .font(MuesliTheme.caption().weight(.semibold))
                .foregroundStyle(MuesliTheme.textSecondary)
            if !allEmails.isEmpty {
                previewRow("Emails", value: allEmails.joined(separator: ", "))
            }
            if !allPhones.isEmpty {
                previewRow("Phones", value: allPhones.joined(separator: ", "))
            }
            if !allAliases.isEmpty {
                previewRow("Aliases", value: allAliases.joined(separator: ", "))
            }
            previewRow(
                "Voiceprints",
                value: totalVoiceprints == 0
                    ? "None yet"
                    : (totalVoiceprints == 1 ? "1 voiceprint" : "\(totalVoiceprints) voiceprints")
            )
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

    private func previewRow(_ label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: MuesliTheme.spacing8) {
            Text(label)
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private var footerButtons: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Spacer()
            Button {
                dismiss()
            } label: {
                Text("Cancel")
                    .font(MuesliTheme.callout().weight(.medium))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 30)
            }
            .buttonStyle(.muesli(.secondary))
            .disabled(isBusy)
            Button {
                Task { await performMerge() }
            } label: {
                Text("Merge \(selectedDetails.count) People")
                    .font(MuesliTheme.callout().weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 30)
            }
            .buttonStyle(.muesli(.primary))
            .disabled(isBusy || isRefreshingSelection || selectedDetails.count < 2 || targetID.isEmpty || canonicalName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func detailDistinguishingHint(_ detail: MeetingPersonDetail) -> String? {
        var parts: [String] = []
        if let email = detail.emails.first?.email { parts.append(email) }
        if detail.totalVoiceprintCount > 0 {
            parts.append(detail.totalVoiceprintCount == 1 ? "1 voiceprint" : "\(detail.totalVoiceprintCount) voiceprints")
        }
        if detail.meetingCount > 0 {
            parts.append(detail.meetingCount == 1 ? "1 meeting" : "\(detail.meetingCount) meetings")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func pickerOptionLabel(_ detail: MeetingPersonDetail) -> String {
        if let hint = detailDistinguishingHint(detail) {
            return "\(detail.displayName) (\(hint))"
        }
        return detail.displayName
    }

    private func candidateSubtitle(_ person: MeetingPersonSummary) -> String? {
        var parts: [String] = []
        if let email = person.primaryEmail { parts.append(email) }
        if person.voiceprintCount > 0 {
            parts.append(person.voiceprintCount == 1 ? "1 voiceprint" : "\(person.voiceprintCount) voiceprints")
        }
        if person.meetingCount > 0 {
            parts.append(person.meetingCount == 1 ? "1 meeting" : "\(person.meetingCount) meetings")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func refreshSelection() async {
        let generation = UUID()
        selectionGeneration = generation
        isRefreshingSelection = true
        defer {
            if selectionGeneration == generation { isRefreshingSelection = false }
        }
        let idsSnapshot = selectedIDs
        do {
            var loaded: [MeetingPersonDetail] = []
            for id in idsSnapshot {
                if let detail = try await controller.globalSearchWorker.personDetail(id: id) {
                    loaded.append(detail)
                }
            }
            guard selectionGeneration == generation else { return }
            selectedDetails = loaded
            if loaded.count >= 2 {
                let rec = try await controller.globalSearchWorker.recommendedMergePlan(for: loaded.map(\.id))
                guard selectionGeneration == generation else { return }
                if !loaded.contains(where: { $0.id == targetID }) {
                    targetID = rec.targetID
                }
                if !hasEditedCanonicalName || canonicalName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    canonicalName = rec.canonicalDisplayName
                    hasEditedCanonicalName = false
                }
            } else if let only = loaded.first {
                targetID = only.id
                if !hasEditedCanonicalName {
                    canonicalName = only.displayName
                }
            }
            errorMessage = nil
        } catch {
            guard selectionGeneration == generation else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func refreshSearch() async {
        do {
            let loaded = try await controller.globalSearchWorker.listPeople(matching: searchQuery)
            guard !Task.isCancelled else { return }
            searchResults = loaded
        } catch is CancellationError {} catch {}
    }

    private func performMerge() async {
        let sources = selectedDetails.map(\.id).filter { $0 != targetID }
        guard !sources.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let trimmedCanonical = canonicalName.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await controller.globalSearchWorker.mergePeople(
                targetID: targetID,
                sourceIDs: sources,
                canonicalDisplayName: trimmedCanonical.isEmpty ? nil : trimmedCanonical,
                requireEvidence: false
            )
            controller.notifyPeopleAndSpeakersChanged()
            onMerged(targetID)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
