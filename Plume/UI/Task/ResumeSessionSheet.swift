import SwiftData
import SwiftUI

/// Picks a past conversation for the selected provider to resume.
struct ResumeSessionSheet: View {
    let workingDirectory: String
    let repoPath: String?
    var provider: AgentProviderKind = .claudeCode
    let onSelect: (StoredSession) -> Void

    @Environment(\.dismiss) private var dismiss
    /// Every tab, to hide conversations another one already holds. Reading
    /// the persisted IDs rather than the live sessions also covers a tab that
    /// has not spawned its process yet.
    @Query private var tabs: [TaskTab]
    @State private var sessions: [StoredSession]?
    @State private var query = ""
    @State private var loadError: String?
    @State private var codexLoader = CodexResumableSessions()
    @State private var antigravityLoader = AntigravityResumableSessions()

    private var openSessionIDs: Set<String> {
        Set(tabs.filter { $0.provider == provider }.compactMap { $0.agentSessionID }.filter { !$0.isEmpty })
    }

    private var available: [StoredSession] {
        ResumableSessions.excludingOpen(sessions ?? [], openSessionIDs: openSessionIDs)
    }

    private var matches: [StoredSession] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return available }
        return available.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(trimmed)
                || $0.workingDirectory.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Resume a Conversation").font(.headline)

            TextField("Search", text: $query)
                .textFieldStyle(.roundedBorder)
                .plumeID(AccessibilityID.resumeSessionSearchField, value: query, setValue: { query = $0 })

            content
                .frame(height: 320)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .plumeID(AccessibilityID.resumeSessionCancelButton, invoke: { dismiss() })
            }
        }
        .padding(Spacing.l)
        .frame(width: 520)
        .task(id: provider) {
            await load()
        }
        .onDisappear {
            codexLoader.stop()
            antigravityLoader.stop()
        }
    }

    private func load() async {
        sessions = nil
        loadError = nil
        do {
            switch provider {
            case .claudeCode:
                sessions = await ResumableSessions.load(workingDirectory: workingDirectory, repoPath: repoPath)
            case .codex:
                sessions = try await codexLoader.load(workingDirectory: workingDirectory, repoPath: repoPath)
            case .antigravity:
                sessions = try await antigravityLoader.load(workingDirectory: workingDirectory, repoPath: repoPath)
            }
        } catch {
            guard !Task.isCancelled else { return }
            loadError = "Could not load conversations: \(error.localizedDescription)"
        }
    }

    /// Distinguishes "there are none" from "they are all already open", so a
    /// filtered-out conversation never just goes missing.
    private var emptyMessage: String {
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No conversations match “\(query)”."
        }
        if sessions?.isEmpty == false {
            return "Every past conversation here is already open in a tab."
        }
        return "No past conversations in this folder."
    }

    @ViewBuilder
    private var content: some View {
        if let loadError {
            centered {
                Text(loadError).foregroundStyle(.secondary)
                Button("Try Again") { Task { await load() } }
                    .plumeID(AccessibilityID.resumeSessionRetryButton, invoke: { Task { await load() } })
            }
        } else if sessions == nil {
            centered { ProgressView() }
        } else if matches.isEmpty {
            centered {
                Text(emptyMessage)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .plumeID(AccessibilityID.resumeSessionEmptyState, value: emptyMessage)
            }
        } else {
            List(matches) { session in
                Button {
                    onSelect(session)
                    dismiss()
                } label: {
                    row(for: session)
                }
                .buttonStyle(.plain)
                .plumeID(
                    AccessibilityID.resumeSessionRow,
                    label: session.displayTitle,
                    value: session.sessionID,
                    invoke: {
                        onSelect(session)
                        dismiss()
                    }
                )
            }
            .listStyle(.inset)
        }
    }

    private func row(for session: StoredSession) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxxs) {
            Text(session.displayTitle)
                .lineLimit(1)
            HStack(spacing: Spacing.xs) {
                Text(session.lastModified.formatted(.relative(presentation: .named)))
                if isElsewhere(session) {
                    // Resuming runs in this tab's directory, not the one the
                    // conversation was recorded in. The tree matches the
                    // worktree chip in `WorkspacePickerView`.
                    Label(
                        (session.workingDirectory as NSString).lastPathComponent,
                        systemImage: "tree"
                    )
                    .help("Recorded in \(session.workingDirectory). Resuming runs it here instead.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }

    private func isElsewhere(_ session: StoredSession) -> Bool {
        URL(fileURLWithPath: session.workingDirectory).standardizedFileURL
            != URL(fileURLWithPath: workingDirectory).standardizedFileURL
    }

    private func centered(@ViewBuilder _ content: () -> some View) -> some View {
        VStack { Spacer(); content(); Spacer() }
            .frame(maxWidth: .infinity)
    }
}
