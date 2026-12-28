import Foundation

/// Builds the argv for a headless `claude` run.
///
/// A real argument array rather than a shell string, so nothing needs quoting
/// here. `AgentProcess` quotes and wraps it in a login shell, which is what
/// puts `claude` on PATH.
enum HeadlessCommand {
    /// The CLI withholds its Artifact tools from SDK entrypoints, which `-p`
    /// with stream-json is, unless `CLAUDE_CODE_ARTIFACT` opts back in.
    static let environment: [String: String] = LoginShellCommand.plumeEnvironment
        .merging(["CLAUDE_CODE_ARTIFACT": "1"]) { $1 }

    static func launchPermissionMode(_ resolved: PermissionMode?) -> PermissionMode {
        resolved ?? .acceptEdits
    }

    /// The `--model` a launch passes, if any. Unset leaves the CLI its own
    /// default. A resume drops it too unless the user picked the model since:
    /// a bare `--resume` restores the model the conversation used, so passing
    /// an unchosen snapshot back can only override a model changed elsewhere —
    /// see "Model on resume" in docs/headless-protocol.md.
    static func launchModel(
        _ model: AgentModel?,
        isExplicitlyChosen: Bool,
        resumeSessionID: String?
    ) -> AgentModel? {
        let isResuming = !(resumeSessionID ?? "").isEmpty
        return isExplicitlyChosen || !isResuming ? model : nil
    }

    /// Where a forking resume cuts the conversation, and the id the fork is
    /// given. `cutAfterMessageUUID` is the last entry to keep — to redo a
    /// message, pass that message's own parent. Nil keeps the whole
    /// conversation, which works even while the resumed session is mid tool
    /// call.
    ///
    /// `--resume-session-at` is undocumented and absent from `claude --help`,
    /// so a CLI upgrade can withdraw it without warning. Forking is the
    /// secondary path for exactly that reason: `rewind_conversation` on the
    /// control plane does the same cut in place, and is documented.
    struct Fork: Equatable {
        let newSessionID: String
        let cutAfterMessageUUID: String?
    }

    /// `isModelExplicitlyChosen` distinguishes a model the user picked from
    /// one that is only a snapshot of what the conversation already ran on.
    static func arguments(
        resumeSessionID: String?,
        permissionMode: PermissionMode?,
        settingsPath: String?,
        model: AgentModel? = nil,
        isModelExplicitlyChosen: Bool = true,
        effort: AgentEffort? = nil,
        fork: Fork? = nil,
        sessionID: String? = nil,
        addDirectories: [String] = [],
        systemPromptRulePath: String? = nil
    ) -> [String] {
        var arguments = [
            "claude",
            "-p",
            "--output-format", "stream-json",
            "--input-format", "stream-json",
            "--include-partial-messages",
            "--verbose",
            // Without this a headless run never asks: a tool needing approval
            // is auto-denied and the turn ends having done nothing.
            "--permission-prompt-tool", "stdio",
            // Without this the CLI refuses `set_permission_mode` to
            // `bypassPermissions` mid-session. It starts no session in bypass.
            "--allow-dangerously-skip-permissions"
        ]
        arguments += addDirectoryArguments(addDirectories)

        // A `-p` session starts in Manual on every plan, so a mode is always
        // passed rather than left to the CLI's default. `permissionMode` is
        // expected to already be resolved (task override, or the user's
        // configured default); `.acceptEdits` here is only a last-resort
        // floor for when even that resolution comes back empty, not Plume's
        // preferred mode.
        arguments.append("--permission-mode")
        arguments.append(launchPermissionMode(permissionMode).token)

        if let model = launchModel(model, isExplicitlyChosen: isModelExplicitlyChosen, resumeSessionID: resumeSessionID) {
            arguments.append("--model")
            arguments.append(model.token)
        }

        if let effort {
            arguments.append("--effort")
            arguments.append(effort.token)
        }
        if let settingsPath {
            arguments.append("--settings")
            arguments.append(settingsPath)
        }
        arguments += AgentPromptRule.arguments(path: systemPromptRulePath)
        if let resumeSessionID, !resumeSessionID.isEmpty {
            arguments.append("--resume")
            arguments.append(resumeSessionID)

            // Only meaningful alongside `--resume`: the CLI writes the fork to
            // its own transcript under `newSessionID` and leaves the resumed
            // one untouched, so both conversations stay live.
            if let fork {
                arguments.append("--fork-session")
                arguments.append("--session-id")
                arguments.append(fork.newSessionID)
                if let cut = fork.cutAfterMessageUUID {
                    arguments.append("--resume-session-at")
                    arguments.append(cut)
                }
            }
        } else if let sessionID, !sessionID.isEmpty {
            // A fresh session named up front, so its tab can record the id
            // before the CLI reports it.
            arguments.append("--session-id")
            arguments.append(sessionID)
        }
        return arguments
    }

    /// `--add-dir` is variadic, so `--add-dir <path>` swallows every bare
    /// word after it — a positional prompt included. The `=` form takes
    /// exactly one value.
    static func addDirectoryArguments(_ paths: [String]) -> [String] {
        paths.map { "--add-dir=\($0)" }
    }
}
