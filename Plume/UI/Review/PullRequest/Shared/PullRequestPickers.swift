import SwiftUI

// A popover draws on the system's material, not the theme's background, so
// these pickers color text with system styles rather than the theme's emphasis.

/// Picks people from the repository's assignable users, searched as the
/// viewer types. Apply hands the chosen logins to `apply` and closes on
/// success.
struct PullRequestPeoplePicker: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let title: String
    let reviewing: any PullRequestReviewing
    /// The people already chosen, shown even when a search leaves them out.
    let current: [PullRequestDetail.Actor]
    let apply: @MainActor ([String]) async throws -> Void

    static let debounce: Duration = .milliseconds(250)

    @State private var query = ""
    @State private var results: [PullRequestDetail.Actor] = []
    @State private var selection: [String]?
    @State private var isSearching = false
    @State private var isApplying = false
    @State private var error: String?

    private var selected: [String] { selection ?? current.map(\.login) }

    /// The chosen people first, then the search's other results.
    private var rows: [PullRequestDetail.Actor] {
        let chosen = selected.map { login in
            current.first { $0.login == login } ?? results.first { $0.login == login } ?? PullRequestDetail.Actor(login: login)
        }
        let matchingChosen = query.isEmpty ? chosen : chosen.filter { $0.login.localizedCaseInsensitiveContains(query) }
        return matchingChosen + results.filter { !selected.contains($0.login) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title).font(typography.body.semibold)
            TextField("Search people", text: $query)
                .textFieldStyle(.roundedBorder)
                .plumeID(AccessibilityID.prPersonSearch, value: query, setValue: { query = $0 })
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { actor in
                        row(actor)
                    }
                    if rows.isEmpty {
                        Text(isSearching ? "Searching…" : "No one matches")
                            .font(typography.caption.font)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, Spacing.xs)
                    }
                }
                .padding(.horizontal, Spacing.xxs)
            }
            .padding(.horizontal, -Spacing.xxs)
            .frame(height: 220)
            if let error {
                Text(error)
                    .font(typography.caption.font)
                    .foregroundStyle(ChatRole.danger(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .plumeID(AccessibilityID.prPickerError, value: error)
            }
            HStack {
                if isSearching { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(action: applySelection) {
                    HStack(spacing: Spacing.xxs) {
                        if isApplying { ProgressView().controlSize(.mini) }
                        Text("Apply")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .plumeID(AccessibilityID.prPeopleApply, value: selected.joined(separator: ","), invoke: applySelection)
                .disabled(isApplying)
            }
        }
        .padding(Spacing.s)
        .frame(width: 280)
        .task(id: query) { await search() }
    }

    private func row(_ actor: PullRequestDetail.Actor) -> some View {
        let isSelected = selected.contains(actor.login)
        let toggle = { toggle(actor.login) }
        return Button(action: toggle) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "checkmark")
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 12)
                AvatarView(actor: actor, size: 18)
                Text(actor.login).foregroundStyle(.primary)
                if let name = actor.name {
                    Text(name).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .font(typography.caption.font)
            .contentShape(.rect)
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .plumeID(AccessibilityID.prPersonRow, label: actor.login, value: isSelected ? "selected" : "", invoke: toggle)
    }

    private func toggle(_ login: String) {
        var next = selected
        if let index = next.firstIndex(of: login) {
            next.remove(at: index)
        } else {
            next.append(login)
        }
        selection = next
    }

    private func search() async {
        if !query.isEmpty {
            try? await Task.sleep(for: Self.debounce)
            if Task.isCancelled { return }
        }
        isSearching = true
        defer { isSearching = false }
        do {
            let found = try await reviewing.assignableUsers(matching: query)
            if Task.isCancelled { return }
            results = found
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func applySelection() {
        let logins = selected
        error = nil
        performPullRequestWrite(isWorking: $isApplying, reporter: nil, onFailure: { error = $0 }) {
            try await apply(logins)
        } onSuccess: {
            dismiss()
        }
    }
}

/// Toggles the repository's labels on a selection the presenter applies
/// when the picker closes.
struct PullRequestLabelPicker: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme

    let reviewing: any PullRequestReviewing
    @Binding var selection: [PullRequestDetail.Label]
    @Binding var isPresented: Bool

    @State private var query = ""
    @State private var labels: [PullRequestDetail.Label] = []
    @State private var isLoading = true
    @State private var error: String?

    /// The repository's labels, plus any selected one it no longer lists.
    private var rows: [PullRequestDetail.Label] {
        let known = Set(labels.map(\.id))
        let all = labels + selection.filter { !known.contains($0.id) }
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.name.localizedCaseInsensitiveContains(query) || ($0.description?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Apply labels").font(typography.body.semibold)
            TextField("Filter labels", text: $query)
                .textFieldStyle(.roundedBorder)
                .plumeID(AccessibilityID.prLabelSearch, value: query, setValue: { query = $0 })
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { label in
                        row(label)
                    }
                    if rows.isEmpty {
                        Text(isLoading ? "Loading labels…" : "No labels match")
                            .font(typography.caption.font)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, Spacing.xs)
                    }
                }
                .padding(.horizontal, Spacing.xxs)
            }
            .padding(.horizontal, -Spacing.xxs)
            .frame(height: 260)
            if let error {
                Text(error)
                    .font(typography.caption.font)
                    .foregroundStyle(ChatRole.danger(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .plumeID(AccessibilityID.prPickerError, value: error)
            }
            HStack {
                Text("Changes apply when this closes.")
                    .font(typography.caption.font)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Apply") { isPresented = false }
                    .keyboardShortcut(.defaultAction)
                    .plumeID(AccessibilityID.prLabelsApply, value: selection.map(\.name).joined(separator: ","), invoke: { isPresented = false })
            }
        }
        .padding(Spacing.s)
        .frame(width: 300)
        .task { await load() }
    }

    private func row(_ label: PullRequestDetail.Label) -> some View {
        let isSelected = selection.contains { $0.id == label.id }
        let toggle = { toggle(label) }
        return Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                Image(systemName: "checkmark")
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 12)
                Circle()
                    .fill(Color(hex: label.colorHex) ?? .gray)
                    .frame(width: 10, height: 10)
                // One line each, the description's kept even when empty, so
                // every row is the same height.
                VStack(alignment: .leading, spacing: Spacing.xxxs) {
                    Text(label.name).foregroundStyle(.primary).lineLimit(1)
                    Text(verbatim: label.description.flatMap { $0.isEmpty ? nil : $0 } ?? " ")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(label.description ?? "")
                }
                Spacer(minLength: 0)
            }
            .font(typography.caption.font)
            .contentShape(.rect)
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .plumeID(AccessibilityID.prLabelRow, label: label.name, value: isSelected ? "selected" : "", invoke: toggle)
    }

    private func toggle(_ label: PullRequestDetail.Label) {
        if let index = selection.firstIndex(where: { $0.id == label.id }) {
            selection.remove(at: index)
        } else {
            selection.append(label)
        }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            labels = try await reviewing.repositoryLabels()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
