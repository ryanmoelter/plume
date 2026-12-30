import Foundation
import Observation
import SwiftData
import SwiftUI

/// Serves `/cd` on a headless Claude Code tab: moves the session with
/// `set_cwd` and makes the tab's folder follow, so new tabs open there.
///
/// A chat with no conversation yet only changes the tab's folder, and the
/// first message launches there. An untrusted folder asks the user above the
/// composer, and Plume records the trust itself before moving.
///
/// One per tab, so a question left open survives switching tasks.
@MainActor
@Observable
final class ChangeDirectoryCommand {
    enum Prompt: Equatable {
        /// Cleared once the draft no longer reads `draft`.
        case error(message: String, draft: String)
        case needsTrust(directory: String, isTrusting: Bool, failure: String?)
    }

    private(set) var prompt: Prompt?
    /// The folder trusting grants, while the prompt asks: the move's own
    /// folder, or the main checkout a worktree's trust lives on.
    private(set) var trustTarget: String?

    @ObservationIgnored var grantTrust: (String) async -> ClaudeTrustStore.GrantError? = {
        await ClaudeTrustStore.grantTrustInBackground(to: $0)
    }
    @ObservationIgnored var resolveSession: @MainActor (TaskTab, WorkTask) -> HeadlessSession? = { liveSession(for: $0, task: $1) }
    private struct Request {
        let id = UUID()
        let tab: TaskTab
        let task: WorkTask
        let typed: String
        let restoreDraft: (String) -> Void
    }

    /// The move in flight: sent, or waiting on the trust answer.
    @ObservationIgnored private var pending: Request?

    private static var byTab: [UUID: ChangeDirectoryCommand] = [:]

    static func forTab(_ id: UUID) -> ChangeDirectoryCommand {
        if let existing = byTab[id] { return existing }
        let command = ChangeDirectoryCommand()
        byTab[id] = command
        return command
    }

    static func forget(tabID: UUID) {
        guard let command = byTab.removeValue(forKey: tabID) else { return }
        command.pending = nil
        command.prompt = nil
    }

    static let busyMessage = "Wait for this turn to finish, then move."
    static let emptyPathMessage = "Enter a folder after /cd."
    static let alreadyMovingMessage = "Already moving this conversation."
    static let restartFailedMessage = "Couldn't restart this conversation to move it."

    /// `restoreDraft` puts `typed` back in the composer when the move fails,
    /// to be corrected rather than retyped. It decides whether the composer
    /// still has room for it.
    func run(_ path: String, typed: String, tab: TaskTab, task: WorkTask, restoreDraft: @escaping (String) -> Void) {
        if pending != nil {
            restoreDraft(typed)
            if case .needsTrust = prompt { return }
            prompt = .error(message: Self.alreadyMovingMessage, draft: typed)
            return
        }
        prompt = nil
        let request = Request(tab: tab, task: task, typed: typed, restoreDraft: restoreDraft)
        pending = request
        guard !path.isEmpty else {
            fail(Self.emptyPathMessage)
            return
        }
        guard let session = resolveSession(tab, task) else {
            if let sessionID = tab.agentSessionID, !sessionID.isEmpty {
                fail(Self.restartFailedMessage)
            } else {
                moveBeforeConversation(to: path, tab: tab)
            }
            return
        }
        move(to: path, via: session, request: request)
    }

    private func move(to path: String, trustedDirectory: String? = nil, via session: HeadlessSession, request: Request) {
        session.setWorkingDirectory(path, trustedDirectory: trustedDirectory) { [weak self, weak session] outcome in
            self?.apply(outcome, path: path, sessionID: session?.sessionID, request: request)
        }
    }

    func trustAndMove() {
        guard case .needsTrust(let directory, false, _) = prompt, let request = pending else { return }
        let target = trustTarget ?? directory
        guard !ClaudeTrustStore.isTooBroadToGrant(target) else { return }
        prompt = .needsTrust(directory: directory, isTrusting: true, failure: nil)
        Task {
            let error = await grantTrust(target)
            guard case .needsTrust(directory, true, _) = prompt, pending?.id == request.id else { return }
            if let error {
                prompt = .needsTrust(directory: directory, isTrusting: false, failure: error.errorDescription)
                return
            }
            guard let session = resolveSession(request.tab, request.task) else {
                fail("Claude Code stopped before moving.")
                return
            }
            move(to: directory, trustedDirectory: directory, via: session, request: request)
        }
    }

    func cancel() {
        guard case .needsTrust(_, false, _) = prompt else { return }
        prompt = nil
        pending = nil
    }

    func openTerminalTab() {
        guard case .needsTrust(_, false, _) = prompt, let request = pending,
              let context = request.tab.modelContext else { return }
        TaskStore.addTab(to: request.task, kind: .terminal, pane: request.tab.paneIndex, in: context)
        cancel()
    }

    func draftChanged(_ text: String) {
        if case .error(_, let draft) = prompt, draft != text { prompt = nil }
    }

    private func apply(_ outcome: ChangeDirectoryOutcome, path: String, sessionID: String?, request: Request) {
        guard let pending, pending.id == request.id else { return }
        switch outcome {
        case .moved(let cwd):
            prompt = nil
            self.pending = nil
            follow(pending.tab, to: cwd)
            pending.tab.recordMove(to: cwd, sessionID: sessionID ?? pending.tab.agentSessionID)
            pending.tab.modelContext?.saveOrLog("a tab's move")
        case .needsTrust(let directory, let trustRoot):
            trustTarget = trustRoot
            prompt = .needsTrust(directory: directory, isTrusting: false, failure: nil)
        case .rejected(ChangeDirectoryOutcome.busyReason, _):
            fail(Self.busyMessage)
        case .rejected("not_found", _), .rejected("not_a_directory", _):
            fail("Not a folder: \(path)")
        case .rejected(_, let message), .failed(let message):
            fail(message)
        }
    }

    private func fail(_ message: String) {
        guard let pending else { return }
        self.pending = nil
        pending.restoreDraft(pending.typed)
        prompt = .error(message: message, draft: pending.typed)
    }

    /// A conversation with no process resumes first.
    private static func liveSession(for tab: TaskTab, task: WorkTask) -> HeadlessSession? {
        let session = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession
        if let session, !session.hasExited { return session }
        guard let sessionID = tab.agentSessionID, !sessionID.isEmpty else { return nil }
        return AgentLauncher.relaunchHeadless(task: task, tab: tab) as? HeadlessSession
    }

    private func moveBeforeConversation(to path: String, tab: TaskTab) {
        let resolved = Self.resolvedPath(path, relativeTo: TabDirectoryStore.shared.directory(for: tab))
        guard Self.isFolder(resolved) else {
            fail("Not a folder: \(path)")
            return
        }
        prompt = nil
        pending = nil
        follow(tab, to: resolved)
    }

    /// Moves the tab's folder, then its repository and branch once git
    /// answers. A later move, or the tab closing, drops the answer.
    private func follow(_ tab: TaskTab, to path: String) {
        let previous = TabDirectoryStore.shared.directory(for: tab)
        TabDirectoryStore.shared.setDirectory(path, forTab: tab)
        let repoPath = tab.repoPath
        Task {
            guard let checkout = await TaskTab.checkoutAfterMove(from: previous, to: path, repoPath: repoPath),
                  tab.modelContext != nil, !tab.isDeleted,
                  TabDirectoryStore.shared.directory(for: tab) == path else { return }
            tab.adopt(checkout)
            tab.modelContext?.saveOrLog("a moved tab's checkout")
        }
    }

    /// `path` as the CLI would read it from `base`: `~` expanded, a relative
    /// path joined to `base`, `.` and `..` folded.
    nonisolated static func resolvedPath(_ path: String, relativeTo base: String?) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/") || base == nil
            ? expanded
            : (base! as NSString).appendingPathComponent(expanded)
        return (absolute as NSString).standardizingPath
    }

    nonisolated private static func isFolder(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return path.hasPrefix("/")
            && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}

/// `ChangeDirectoryCommand`'s error or trust question, above the composer.
struct ChangeDirectoryPromptRow: View, ThemedView {
    @Environment(\.theme) var theme
    let command: ChangeDirectoryCommand

    var body: some View {
        switch command.prompt {
        case .error(let message, _):
            HStack(spacing: Spacing.xxs) {
                Image(systemName: "exclamationmark.triangle")
                Text(message)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            .font(typography.caption.font)
            .foregroundStyle(colors.danger)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, Self.modeGlyphOverhang)
            .padding(.bottom, dimensions.panelContentInset)
            .plumeID(AccessibilityID.composerChangeDirectoryError, value: message)
        case .needsTrust(let directory, let isTrusting, let failure):
            trustQuestion(directory: directory, isTrusting: isTrusting, failure: failure)
        case nil:
            EmptyView()
        }
    }

    private func trustQuestion(directory: String, isTrusting: Bool, failure: String?) -> some View {
        let target = command.trustTarget ?? directory
        let isTooBroad = ClaudeTrustStore.isTooBroadToGrant(target)
        let question = isTooBroad
            ? "Plume won't trust a folder this broad. Answer Claude Code's prompt in a terminal tab instead."
            : "Claude Code doesn't trust \((target as NSString).abbreviatingWithTildeInPath) yet."
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "folder.badge.questionmark")
                    .emphasis(.secondary)
                Text(question)
                    .font(typography.caption.font)
                    .emphasis(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .plumeID(AccessibilityID.composerChangeDirectoryTrustQuestion, value: question)
                Button("Cancel", action: command.cancel)
                    .controlSize(.small)
                    .plumeID(AccessibilityID.composerChangeDirectoryCancel, invoke: command.cancel)
                    .disabled(isTrusting)
                if isTooBroad {
                    Button("Open Terminal Tab", action: command.openTerminalTab)
                        .controlSize(.small)
                        .plumeID(AccessibilityID.composerChangeDirectoryOpenTerminal, invoke: command.openTerminalTab)
                } else {
                    if isTrusting {
                        ProgressView().controlSize(.small)
                    }
                    Button("Trust and Move", action: command.trustAndMove)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .plumeID(AccessibilityID.composerChangeDirectoryTrust, invoke: command.trustAndMove)
                        .disabled(isTrusting)
                }
            }
            if let failure {
                Text(failure)
                    .font(typography.caption.font)
                    .foregroundStyle(colors.danger)
                    .plumeID(AccessibilityID.composerChangeDirectoryError, value: failure)
            }
        }
        .padding(.trailing, Self.modeGlyphOverhang)
        .padding(.bottom, dimensions.panelContentInset)
    }

    /// The composer's mode glyph hangs this far into the row's width.
    private static let modeGlyphOverhang: CGFloat = 72
}
