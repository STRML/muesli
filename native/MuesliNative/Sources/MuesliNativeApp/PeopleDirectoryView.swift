import MuesliCore
import SwiftUI

/// Connected cluster of duplicate person records grouped from pairwise `DuplicateMeetingPeople`
/// suggestions so 3+ records for the same person open together in one N-way merge.
struct PeopleDuplicateGroup: Identifiable, Equatable, Sendable {
    let id: String
    let personIDs: [String]
    let displayNames: [String]
    let primaryEvidence: String

    var recordCount: Int { personIDs.count }

    var title: String {
        if displayNames.count <= 1 {
            let name = displayNames.first ?? "Duplicate person"
            return "\(name) (\(recordCount) records)"
        }
        let joined = displayNames.joined(separator: " · ")
        return recordCount > displayNames.count ? "\(joined) (\(recordCount) records)" : joined
    }

    static func grouped(from pairs: [DuplicateMeetingPeople]) -> [PeopleDuplicateGroup] {
        var parent: [String: String] = [:]
        var namesByID: [String: String] = [:]

        func find(_ x: String) -> String {
            var cur = x
            while let p = parent[cur], p != cur { cur = p }
            var node = x
            while let p = parent[node], p != cur {
                parent[node] = cur
                node = p
            }
            return cur
        }

        func union(_ a: String, _ b: String) {
            let ra = find(a), rb = find(b)
            if ra == rb { return }
            if ra < rb { parent[rb] = ra } else { parent[ra] = rb }
        }

        var validPairs: [(a: String, b: String, evidence: String)] = []
        for pair in pairs {
            guard let a = pair.first.personID, let b = pair.second.personID, a != b else { continue }
            if parent[a] == nil { parent[a] = a }
            if parent[b] == nil { parent[b] = b }
            if namesByID[a] == nil { namesByID[a] = pair.first.displayName }
            if namesByID[b] == nil { namesByID[b] = pair.second.displayName }
            union(a, b)
            validPairs.append((a, b, pair.evidence))
        }

        var membersByRoot: [String: Set<String>] = [:]
        var evidencesByRoot: [String: [String]] = [:]
        for item in validPairs {
            let root = find(item.a)
            membersByRoot[root, default: []].insert(item.a)
            membersByRoot[root, default: []].insert(item.b)
            evidencesByRoot[root, default: []].append(item.evidence)
        }

        func evidenceRank(_ evidence: String) -> Int {
            if evidence.hasPrefix("contact:") { return 0 }
            if evidence != "meeting_speaker_name" && evidence != "voice_profile_name" { return 1 } // email
            if evidence == "meeting_speaker_name" { return 2 }
            return 3
        }

        return membersByRoot.map { root, memberSet in
            let sortedIDs = memberSet.sorted { lhs, rhs in
                let ln = namesByID[lhs] ?? ""
                let rn = namesByID[rhs] ?? ""
                let cmp = ln.localizedCaseInsensitiveCompare(rn)
                return cmp == .orderedSame ? lhs < rhs : cmp == .orderedAscending
            }
            var uniqueNames: [String] = []
            var seenNames = Set<String>()
            for id in sortedIDs {
                let name = (namesByID[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let key = name.lowercased()
                if !key.isEmpty, seenNames.insert(key).inserted {
                    uniqueNames.append(name)
                }
            }
            let primaryEvidence = (evidencesByRoot[root] ?? []).min {
                let r0 = evidenceRank($0), r1 = evidenceRank($1)
                return r0 == r1 ? $0 < $1 : r0 < r1
            } ?? "voice_profile_name"
            return PeopleDuplicateGroup(
                id: sortedIDs.joined(separator: "|"),
                personIDs: sortedIDs,
                displayNames: uniqueNames,
                primaryEvidence: primaryEvidence
            )
        }
        .sorted { lhs, rhs in
            let cmp = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
            return cmp == .orderedSame ? lhs.id < rhs.id : cmp == .orderedAscending
        }
    }
}

/// Unified Contacts-style People directory shared by `Meetings → People` and
/// `MeetingSpeakersView`'s "Manage People…" sheet. Supports search across names,
/// emails, phones, and aliases, multi-select N-way merge, duplicate review, and batch undo.
struct PeopleDirectoryView: View {
    let controller: MuesliController
    var presentedAsSheet: Bool = false
    var onDismissSheet: (() -> Void)? = nil

    @State private var query = ""
    @State private var people: [MeetingPersonSummary] = []
    @State private var selectedPersonID: String?
    @State private var isSelectingForMerge = false
    @State private var multiSelectedIDs: [String] = []
    @State private var mergeSheetPersonIDs: [String]?
    @State private var duplicates: [DuplicateMeetingPeople] = []
    @State private var history: [MeetingPeopleMerge] = []
    @State private var personToDelete: MeetingPersonSummary?
    @State private var peopleError: String?
    @State private var reviewError: String?
    @State private var actionError: String?
    @State private var busy = false
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            if presentedAsSheet {
                sheetHeader
            }
            if let selectedPersonID {
                PersonDetailCardView(
                    controller: controller,
                    personID: selectedPersonID,
                    onBack: { self.selectedPersonID = nil },
                    onStartMerge: { ids in mergeSheetPersonIDs = ids },
                    onSelectMeeting: { meetingID in
                        onDismissSheet?()
                        controller.showMeetingDocument(id: meetingID)
                    }
                )
            } else {
                directoryContent
            }
            errorFooter
        }
        .task(id: "\(query)|\(revision)") { await reloadPeople() }
        .task(id: revision) { await refreshReview() }
        .onReceive(NotificationCenter.default.publisher(for: .meetingParticipantsDidChange)) { _ in revision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .meetingSpeakersDidChange)) { _ in revision += 1 }
        .sheet(isPresented: mergeSheetBinding) {
            if let ids = mergeSheetPersonIDs {
                PeopleMergeSheetView(controller: controller, initialPersonIDs: ids) { targetID in
                    isSelectingForMerge = false
                    multiSelectedIDs = []
                    selectedPersonID = targetID
                    revision += 1
                }
            }
        }
        .confirmationDialog(
            "Delete \(personToDelete?.displayName ?? "person")?",
            isPresented: Binding(get: { personToDelete != nil }, set: { if !$0 { personToDelete = nil } }),
            titleVisibility: .visible,
            presenting: personToDelete
        ) { person in
            Button("Delete Person", role: .destructive) { Task { await delete(person) } }
            Button("Cancel", role: .cancel) { personToDelete = nil }
        } message: { person in
            Text("This removes \(person.displayName) from People and unlinks them from their meetings. Transcripts and Apple Contacts are not affected.")
        }
    }

    private var mergeSheetBinding: Binding<Bool> {
        Binding(
            get: { mergeSheetPersonIDs != nil },
            set: { if !$0 { mergeSheetPersonIDs = nil } }
        )
    }

    private var sheetHeader: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("People")
                    .font(MuesliTheme.title2())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("Contacts and recognized voices on this Mac. Voiceprints and contact details are never synced.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }
            Spacer()
            if let onDismissSheet {
                Button(action: onDismissSheet) {
                    Text("Done")
                        .font(MuesliTheme.callout().weight(.medium))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 30)
                }
                .buttonStyle(.muesli(.primary))
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var directoryContent: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            searchAndSelectBar
            if !duplicates.isEmpty { duplicatesSection }
            if !history.isEmpty { mergeHistorySection }
            peopleListSection
        }
    }

    private var searchAndSelectBar: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            TextField("Search name, email, phone, or alias…", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search people")
            if isSelectingForMerge {
                Button {
                    mergeSheetPersonIDs = multiSelectedIDs
                } label: {
                    Text("Merge (\(multiSelectedIDs.count))")
                        .font(MuesliTheme.callout().weight(.medium))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 30)
                }
                .buttonStyle(.muesli(.primary))
                .disabled(multiSelectedIDs.count < 2 || busy)
                Button {
                    isSelectingForMerge = false
                    multiSelectedIDs = []
                } label: {
                    Text("Cancel")
                        .font(MuesliTheme.callout())
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                }
                .buttonStyle(.muesli(.quiet))
            } else if people.count >= 2 {
                Button {
                    isSelectingForMerge = true
                    multiSelectedIDs = []
                } label: {
                    Text("Select to Merge")
                        .font(MuesliTheme.callout().weight(.medium))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 30)
                }
                .buttonStyle(.muesli(.secondary))
            }
        }
    }

    private var duplicateGroups: [PeopleDuplicateGroup] {
        PeopleDuplicateGroup.grouped(from: duplicates)
    }

    private var duplicatesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Possible duplicates", systemImage: "person.2.fill")
                .font(MuesliTheme.headline())
                .foregroundStyle(MuesliTheme.warningText)
            ForEach(duplicateGroups) { group in
                duplicateGroupRow(group)
            }
        }
    }

    private func duplicateGroupRow(_ group: PeopleDuplicateGroup) -> some View {
        HStack(spacing: MuesliTheme.spacing12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(group.title)
                    .font(MuesliTheme.callout().weight(.medium))
                Text(duplicateEvidenceLabel(group.primaryEvidence))
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.warningText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            Button {
                mergeSheetPersonIDs = group.personIDs
            } label: {
                Text("Review")
                    .font(MuesliTheme.callout().weight(.medium))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 30)
            }
            .buttonStyle(.muesli(.secondary))
            .disabled(busy)
        }
        .padding(12)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(MuesliTheme.warningText.opacity(0.35), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var mergeHistorySection: some View {
        DisclosureGroup("Merged people (\(history.count))") {
            ForEach(history) { merge in
                HStack {
                    Text("\(merge.sourceName) → \(merge.targetName)")
                        .font(MuesliTheme.callout())
                    Spacer()
                    Button {
                        Task { await undo(merge) }
                    } label: {
                        Text("Undo")
                            .font(MuesliTheme.callout())
                            .padding(.horizontal, 10)
                            .frame(minHeight: 28)
                    }
                    .buttonStyle(.muesli(.quiet))
                    .disabled(busy)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var peopleListSection: some View {
        Group {
            if people.isEmpty {
                Text("No people found.")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textSecondary)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(people) { person in
                        personRow(person)
                    }
                }
            }
        }
    }

    private func personRow(_ person: MeetingPersonSummary) -> some View {
        let isPicked = multiSelectedIDs.contains(person.id)
        return Button {
            if isSelectingForMerge {
                if isPicked {
                    multiSelectedIDs.removeAll { $0 == person.id }
                } else {
                    multiSelectedIDs.append(person.id)
                }
            } else {
                selectedPersonID = person.id
            }
        } label: {
            HStack(spacing: MuesliTheme.spacing12) {
                if isSelectingForMerge {
                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isPicked ? MuesliTheme.accentText : MuesliTheme.textTertiary)
                } else {
                    Circle()
                        .fill(SpeakerColorPalette.color(for: person.displayName).opacity(0.20))
                        .frame(width: 28, height: 28)
                        .overlay {
                            Text(String(person.displayName.prefix(1)).uppercased())
                                .font(MuesliTheme.caption().weight(.semibold))
                                .foregroundStyle(SpeakerColorPalette.color(for: person.displayName))
                        }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.displayName)
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(personRowSubtitle(person))
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer()
                if !isSelectingForMerge {
                    Image(systemName: "chevron.right")
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }
            .padding(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !isSelectingForMerge {
                Button(role: .destructive) {
                    personToDelete = person
                } label: {
                    Label("Delete Person", systemImage: "trash")
                }
                .disabled(busy)
            }
        }
    }

    private var errorFooter: some View {
        Group {
            if let peopleError { Text(peopleError) }
            if let reviewError { Text(reviewError) }
            if let actionError { Text(actionError) }
        }
        .font(MuesliTheme.caption())
        .foregroundStyle(MuesliTheme.destructiveText)
    }

    private func duplicateEvidenceLabel(_ evidence: String) -> String {
        if evidence.hasPrefix("contact:") { return "Same Apple Contact" }
        if evidence == "meeting_speaker_name" { return "Same name and shared meeting" }
        if evidence == "voice_profile_name" { return "Same name (voice profile and attendee)" }
        return "Same email: \(evidence)"
    }

    private func personRowSubtitle(_ person: MeetingPersonSummary) -> String {
        var parts: [String] = []
        if let email = person.primaryEmail {
            parts.append(person.emailCount > 1 ? "\(email) +\(person.emailCount - 1)" : email)
        }
        if person.phoneCount > 0 {
            parts.append(person.phoneCount == 1 ? "1 phone" : "\(person.phoneCount) phones")
        }
        if person.voiceprintCount > 0 {
            parts.append(person.voiceprintCount == 1 ? "1 voiceprint" : "\(person.voiceprintCount) voiceprints")
        }
        if person.meetingCount > 0 {
            parts.append(person.meetingCount == 1 ? "1 meeting" : "\(person.meetingCount) meetings")
        }
        return parts.isEmpty ? "No details yet" : parts.joined(separator: " · ")
    }

    private func reloadPeople() async {
        do {
            try await Task.sleep(for: .milliseconds(150))
            let loaded = try await controller.globalSearchWorker.listPeople(matching: query)
            guard !Task.isCancelled else { return }
            people = loaded
            peopleError = nil
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            peopleError = "People couldn’t load. Try again."
        }
    }

    private func refreshReview() async {
        do {
            duplicates = try await controller.globalSearchWorker.duplicatePeople()
            history = try await controller.globalSearchWorker.peopleMergeHistory()
            guard !Task.isCancelled else { return }
            reviewError = nil
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            reviewError = "Duplicate review couldn’t load."
        }
    }

    private func delete(_ person: MeetingPersonSummary) async {
        busy = true; defer { busy = false }
        do {
            _ = try await controller.globalSearchWorker.deletePerson(id: person.id)
            personToDelete = nil
            if selectedPersonID == person.id { selectedPersonID = nil }
            actionError = nil
            controller.notifyPeopleAndSpeakersChanged()
        } catch {
            actionError = "Couldn’t delete \(person.displayName). Try again."
        }
        revision += 1
    }

    private func undo(_ merge: MeetingPeopleMerge) async {
        busy = true; defer { busy = false }
        do {
            try await controller.globalSearchWorker.undoPeopleMerge(id: merge.id)
            actionError = nil
            controller.notifyPeopleAndSpeakersChanged()
            revision += 1
        } catch {
            actionError = error.localizedDescription
        }
    }
}
