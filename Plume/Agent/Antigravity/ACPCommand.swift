import Foundation

/// Builds the argv, environment, and prompt rule for an Antigravity ACP subprocess.
///
/// `AgentProcess` wraps these arguments in a login shell so `agy` is resolved
/// from the user's shell `PATH` even when Plume is launched from Finder.
nonisolated enum ACPCommand {
    /// Argv passed to `AgentProcess.start(...)`.
    static func arguments() -> [String] {
        [AgentProviderKind.antigravity.cliCommand, "acp"]
    }

    /// Environment for a tab-scoped `agy acp` process, inheriting Plume's
    /// marker, CLI helper path, socket path, bundle ID, task ID, and tab ID.
    @MainActor
    static func environment(taskID: UUID?, tabID: UUID) -> [String: String] {
        LoginShellCommand.plumeEnvironment(taskID: taskID, tabID: tabID)
    }

    /// Pure variant for tests and callers supplying an explicit socket and bundle ID.
    static func environment(
        taskID: UUID?,
        tabID: UUID,
        socketPath: String?,
        bundleID: String?
    ) -> [String: String] {
        LoginShellCommand.plumeEnvironment(
            taskID: taskID,
            tabID: tabID,
            socketPath: socketPath,
            bundleID: bundleID
        )
    }

    /// Loads Plume's bundled formatting rule text for `session/new`'s
    /// `_meta.antigravity.systemPrompt.append`, returning nil when absent or empty.
    static func systemPromptAppend(path: String? = AgentPromptRule.formattingPath) -> String? {
        guard let path,
              let contents = try? String(contentsOfFile: path, encoding: .utf8)
        else { return nil }
        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
