import Foundation

/// Changes a tab's linked folders. Codex applies changes to the next turn;
/// Claude Code and Antigravity restart their headless sessions when idle.
///
/// Claude Code and Antigravity can neither add nor remove a folder mid-session,
/// and a resume restores none, so the restart passes the whole list again.
/// Nothing running is cut short for it: the restart waits until the session is
/// idle (`restartBlockers`), unless the user forces it with `restartNow`.
///
/// The stored list keeps every folder the user adds, even the working
/// directory. Only a launch drops the folder it starts in, so the launch and
/// the restart check both measure against the session's own
/// `launchDirectory`.
@MainActor
enum AdditionalDirectoryStore {
    /// Adds every folder in `paths` the tab does not already reach, and
    /// returns the paths that are not folders. A relative path is taken
    /// against the tab's working directory.
    @discardableResult
    static func add(_ paths: [String], to tab: TaskTab, history: UserDefaults = .standard) async -> [String] {
        let base = runningLaunchDirectory(of: tab) ?? TabDirectoryStore.shared.directory(for: tab)
        let existing = tab.additionalDirectories
        let found = await Task.detached {
            AdditionalDirectories.additions(paths, to: existing, relativeTo: base)
        }.value
        // The list may have changed while the file system was read.
        undecline(paths, on: tab)
        update(tab, to: tab.additionalDirectories + found.additions)
        RecentLinkedFolders.remember(found.additions, in: history)
        return found.rejected
    }

    static func remove(_ path: String, from tab: TaskTab) {
        let target = AdditionalDirectories.normalized(path)
        if let target, !tab.removedAdditionalDirectories.contains(target) {
            tab.removedAdditionalDirectories.append(target)
        }
        update(tab, to: tab.additionalDirectories.filter { AdditionalDirectories.normalized($0) != target })
    }

    /// Folders the running process reports reaching beyond its launch list.
    /// The session has already counted them as launched, so no restart follows.
    /// A folder the user removed from the tab stays removed.
    static func adopt(_ paths: [String], into tab: TaskTab, history: UserDefaults = .standard) {
        let declined = Set(tab.removedAdditionalDirectories)
        let paths = paths.filter { !declined.contains(AdditionalDirectories.normalized($0) ?? $0) }
        let list = AdditionalDirectories.list(tab.additionalDirectories + paths, excluding: nil)
        guard list != tab.additionalDirectories else { return }
        tab.additionalDirectories = list
        RecentLinkedFolders.remember(paths, in: history)
    }

    /// Folders the running process was granted from a permission request.
    /// The session has already counted them as launched, so no restart
    /// follows, and the grant overrides an earlier removal.
    static func grant(_ paths: [String], to tab: TaskTab, history: UserDefaults = .standard) {
        undecline(paths, on: tab)
        adopt(paths, into: tab, history: history)
    }

    private static func undecline(_ paths: [String], on tab: TaskTab) {
        let base = runningLaunchDirectory(of: tab) ?? TabDirectoryStore.shared.directory(for: tab)
        let added = Set(paths.compactMap { AdditionalDirectories.normalized($0, relativeTo: base) })
        guard tab.removedAdditionalDirectories.contains(where: added.contains) else { return }
        tab.removedAdditionalDirectories.removeAll(where: added.contains)
    }

    static func canRestartNow(_ session: HeadlessSession) -> Bool {
        let blockers = session.restartBlockers
        return session.isRestartPending && !blockers.isEmpty && blockers.allSatisfy(\.canBeCutShort)
    }

    static func canRestartNow(_ session: AntigravitySession) -> Bool {
        let blockers = session.restartBlockers
        return session.isRestartPending && !blockers.isEmpty && blockers.allSatisfy(\.canBeCutShort)
    }

    /// Applies a waiting change at once, ending whatever background work
    /// held it. A side question still waiting is failed, since the new
    /// process will never answer it. A restart that is refused changes nothing
    /// and says why.
    static func restartNow(_ tab: TaskTab) {
        if let session = runningAntigravitySession(of: tab), canRestartNow(session), let task = tab.task {
            switch AgentLauncher.restartHeadless(task: task, tab: tab) {
            case .restarting, .nothingToResume: break
            case .refused(let refusal): session.refuseRestart(refusal)
            }
            return
        }
        guard let session = runningSession(of: tab), canRestartNow(session), let task = tab.task else { return }
        switch AgentLauncher.restartHeadless(task: task, tab: tab) {
        case .restarting: session.abandonUnansweredSideQuestions()
        case .refused(let refusal): session.refuseRestart(refusal)
        case .nothingToResume: break
        }
    }

    private static func update(_ tab: TaskTab, to paths: [String]) {
        let list = AdditionalDirectories.list(paths, excluding: nil)
        guard list != tab.additionalDirectories else { return }
        tab.additionalDirectories = list
        applyToRunningSession(of: tab)
    }

    private static func runningSession(of tab: TaskTab) -> HeadlessSession? {
        guard tab.provider == .claudeCode, tab.transport == .headless,
              let session = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession,
              !session.hasExited
        else { return nil }
        return session
    }

    private static func runningLaunchDirectory(of tab: TaskTab) -> String? {
        if let codex = runningCodexSession(of: tab) { return codex.launchDirectory }
        if let antigravity = runningAntigravitySession(of: tab) { return antigravity.launchDirectory }
        return runningSession(of: tab)?.launchDirectory
    }

    private static func runningCodexSession(of tab: TaskTab) -> CodexSession? {
        guard tab.provider == .codex, tab.transport == .headless,
              let session = AgentSessionManager.shared.existingSession(for: tab.id) as? CodexSession,
              !session.hasExited else { return nil }
        return session
    }

    private static func runningAntigravitySession(of tab: TaskTab) -> AntigravitySession? {
        guard tab.provider == .antigravity, tab.transport == .headless,
              let session = AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession,
              !session.hasExited, !session.isRestarting else { return nil }
        return session
    }

    private static func applyToRunningSession(of tab: TaskTab) {
        if let codex = runningCodexSession(of: tab) {
            codex.setAdditionalDirectories(tab.additionalDirectories)
            return
        }
        if let antigravity = runningAntigravitySession(of: tab) {
            guard AdditionalDirectories.needsRestart(
                launched: antigravity.launchAdditionalDirectories,
                stored: tab.additionalDirectories,
                launchDirectory: antigravity.launchDirectory
            ) else {
                antigravity.cancelPendingRestart()
                return
            }
            antigravity.restartWhenIdle { [weak tab, weak antigravity] in
                guard let tab, let task = tab.task else { return false }
                switch AgentLauncher.restartHeadless(task: task, tab: tab) {
                case .restarting:
                    return true
                case .nothingToResume:
                    return false
                case .refused(let refusal):
                    antigravity?.refuseRestart(refusal)
                    return false
                }
            }
            return
        }
        guard let session = runningSession(of: tab) else { return }
        guard AdditionalDirectories.needsRestart(
            launched: session.launchAdditionalDirectories,
            stored: tab.additionalDirectories,
            launchDirectory: session.launchDirectory
        ) else {
            session.cancelPendingRestart()
            return
        }
        session.restartWhenIdle { [weak tab] in
            guard let tab, let task = tab.task else { return false }
            return AgentLauncher.restartHeadless(task: task, tab: tab) == .restarting
        }
    }
}
