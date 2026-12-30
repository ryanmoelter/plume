import Foundation

/// Wraps a command so Ghostty runs it inside a login, interactive shell.
///
/// Ghostty's exec backend only applies login-shell semantics (`.zshenv`,
/// `.zprofile`, `.zshrc` sourced, full `PATH`) when it resolves the shell
/// itself. Setting `TerminalSurfaceOptions.command` bypasses that resolution
/// and execs the given string directly against a bare environment, so a
/// binary that reaches `PATH` only through the user's shell profile (like
/// `claude` at `~/.local/bin`) is "not found". Wrapping the command in
/// `$SHELL -lic '<command>'` restores login-shell semantics for both plain
/// terminals and agent tabs.
nonisolated enum LoginShellCommand {
    /// Set on every tab's shell — terminal and agent, both transports — so a
    /// script or prompt can tell it's running inside Plume. Callers merge
    /// this into their own env dict; `wrap`/`loginShell` only build the
    /// command string and have no environment to carry it in.
    static let plumeEnvironment: [String: String] = ["PLUME": "1"]

    static let cliEnvironmentKey = "PLUME_CLI"

    /// `plumeEnvironment` plus the socket the `plume` tool reaches this app
    /// through, when this app serves one, this app's bundle ID, whose
    /// defaults domain holds the settings the tool reads. For a process serving many tabs,
    /// which has no one tab to name.
    @MainActor static func sharedPlumeEnvironment() -> [String: String] {
        sharedPlumeEnvironment(
            socketPath: CLIServer.shared.socketPath,
            bundleID: Bundle.main.bundleIdentifier
        )
    }

    static func sharedPlumeEnvironment(
        socketPath: String?,
        bundleID: String?,
        cliURL: URL? = CommandLineHelper.bundledURL
    ) -> [String: String] {
        var environment = plumeEnvironment
        environment[cliEnvironmentKey] = cliURL?.path
        environment[CLISocket.pathEnvironmentKey] = socketPath
        environment[UserDefaultsProjectSettingsSource.bundleIDEnvironmentKey] = bundleID
        return environment
    }

    /// Everything `plume` needs inside one tab: the shared environment, and
    /// which tab and task it runs in.
    @MainActor static func plumeEnvironment(taskID: UUID?, tabID: UUID, isSubagent: Bool = false) -> [String: String] {
        plumeEnvironment(
            taskID: taskID,
            tabID: tabID,
            socketPath: CLIServer.shared.socketPath,
            bundleID: Bundle.main.bundleIdentifier,
            isSubagent: isSubagent
        )
    }

    static func plumeEnvironment(
        taskID: UUID?,
        tabID: UUID,
        socketPath: String?,
        bundleID: String?,
        isSubagent: Bool = false
    ) -> [String: String] {
        var environment = sharedPlumeEnvironment(socketPath: socketPath, bundleID: bundleID)
        environment[CLISocket.tabIDEnvironmentKey] = tabID.uuidString
        environment[CLISocket.tabSecretEnvironmentKey] = CLITabSecret.secret(for: tabID, holder: isSubagent ? .subagent : .tab)
        environment[CLISocket.taskIDEnvironmentKey] = taskID?.uuidString
        if isSubagent { environment[CLISocket.subagentEnvironmentKey] = "1" }
        return environment
    }

    /// Keys that name a Plume instance, tab or task. A Plume launched from
    /// another Plume's tab inherits that one's values, which would route a
    /// child's `plume` calls and hook events to the wrong app.
    static let instanceKeys = [
        CLISocket.pathEnvironmentKey,
        CLISocket.tabIDEnvironmentKey,
        CLISocket.tabSecretEnvironmentKey,
        CLISocket.taskIDEnvironmentKey,
        CLISocket.subagentEnvironmentKey,
        UserDefaultsProjectSettingsSource.bundleIDEnvironmentKey,
        "PLUME_EVENTS_DIR",
        cliEnvironmentKey,
    ]

    /// This process's environment plus `overrides`. It carries no inherited
    /// `instanceKeys`, since `dropInheritedInstanceKeys` cleared them at launch.
    ///
    /// When `overrides` set no `PATH`, this process's loses every app bundle's
    /// `Contents/MacOS` and `Contents/Helpers`, and the bundled tool's
    /// directory is appended.
    static func childEnvironment(
        overrides: [String: String],
        removing removedKeys: [String] = [],
        helpersDirectory: URL? = CommandLineHelper.bundledDirectory
    ) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.merging(overrides) { $1 }
        for key in removedKeys { environment[key] = nil }
        if overrides["PATH"] == nil, let path = environment["PATH"] {
            environment["PATH"] = CommandLineHelper.appending(helpersDirectory, toPath: CommandLineHelper.droppingAppDirectories(fromPath: path))
        }
        return environment
    }

    /// Clears `instanceKeys` from this process at launch, so no child
    /// inherits them, however its environment is built.
    static func dropInheritedInstanceKeys() {
        for key in instanceKeys { unsetenv(key) }
    }

    /// Builds `<shell> -lic '<command>'`, quoting `command` as a single
    /// argument so its own quoting is unaffected.
    ///
    /// `shell` defaults to `$SHELL`, falling back to `/bin/zsh` (this user's
    /// actual login shell, and a safe default in general) when unset.
    static func wrap(
        _ command: String,
        shell: String? = ProcessInfo.processInfo.environment["SHELL"]
    ) -> String {
        let resolvedShell = shell?.isEmpty == false ? shell! : "/bin/zsh"
        return "\(resolvedShell) -lic \(shellQuoted(command))"
    }

    /// Renders argv as one login-shell command line, quoting each argument so
    /// spaces and JSON punctuation survive the trip through the shell.
    static func wrap(
        arguments: [String],
        shell: String? = ProcessInfo.processInfo.environment["SHELL"]
    ) -> String {
        wrap(arguments.map(shellQuoted).joined(separator: " "), shell: shell)
    }

    /// Builds `<shell> -lc '<command>'` — a login shell that is *not*
    /// interactive, for a command whose output is captured rather than shown
    /// in a terminal.
    ///
    /// An interactive shell sources `.zshrc`, which prints to stderr on any
    /// warning it hits (an unbound key, a missing terminfo entry). A terminal
    /// shows that once at startup and it scrolls away; captured output would
    /// carry it into every result instead. Dropping `i` keeps the login PATH
    /// that is the point of wrapping at all.
    static func wrapNonInteractive(
        _ command: String,
        shell: String? = ProcessInfo.processInfo.environment["SHELL"]
    ) -> String {
        let resolvedShell = shell?.isEmpty == false ? shell! : "/bin/zsh"
        return "\(resolvedShell) -lc \(shellQuoted(command))"
    }


    /// A bare login, interactive shell with no inner command — for plain
    /// terminal tabs, where the "command" is just an interactive prompt.
    static func loginShell(shell: String? = ProcessInfo.processInfo.environment["SHELL"]) -> String {
        let resolvedShell = shell?.isEmpty == false ? shell! : "/bin/zsh"
        return "\(resolvedShell) -li"
    }

    /// Names the replay copy `replayingLoginShell` prints and deletes.
    static let restoreHistoryEnvironmentKey = "PLUME_RESTORE_HISTORY"

    /// `loginShell`, after printing a tab's saved output as output before the
    /// first prompt.
    ///
    /// Ghostty injects its shell integration only when the surface's command
    /// is zsh or bash, and here it is `/bin/sh`. So the prelude sets the
    /// variables the package's integration scripts document for hosts that
    /// start the shell themselves, which `GhosttyShellIntegrationContractTests`
    /// guards. `integration` is the user's `shell-integration`: `detect` or the
    /// shell's own name injects. When it names a shell, Ghostty sets that
    /// shell's variables for `/bin/sh` too, and taking them for the user's own
    /// would make the integration load itself. `/bin/bash` gets none, as from
    /// Ghostty itself.
    static func replayingLoginShell(
        shell: String? = ProcessInfo.processInfo.environment["SHELL"],
        integration: String = "detect"
    ) -> String {
        "/bin/sh -c \(shellQuoted(replayingPrelude(shell: shell, integration: integration)))"
    }

    static func replayingPrelude(shell: String?, integration: String) -> String {
        let resolvedShell = shell?.isEmpty == false ? shell! : "/bin/zsh"
        let quotedShell = shellQuoted(resolvedShell)
        let key = restoreHistoryEnvironmentKey
        var script = #"cat -- "$\#(key)" 2>/dev/null; rm -f -- "$\#(key)"; unset \#(key); "#
        let scripts = "$GHOSTTY_RESOURCES_DIR/shell-integration"
        let shellName = URL(fileURLWithPath: resolvedShell).lastPathComponent
        let injectsIntegration = integration == "detect" || integration == shellName
        switch shellName {
        case "zsh" where injectsIntegration:
            script += #"if [ -n "${GHOSTTY_RESOURCES_DIR:-}" ]; then "#
                + #"if [ -n "${ZDOTDIR+x}" ] && [ "$ZDOTDIR" != "\#(scripts)/zsh" ]; then export GHOSTTY_ZSH_ZDOTDIR="$ZDOTDIR"; fi; "#
                + #"export ZDOTDIR="\#(scripts)/zsh"; fi; "#
                + "exec \(quotedShell) -li"
        case "bash" where injectsIntegration && resolvedShell != "/bin/bash":
            script += #"if [ -n "${GHOSTTY_RESOURCES_DIR:-}" ]; then "#
                + #"if [ -n "${ENV+x}" ] && [ "$ENV" != "\#(scripts)/bash/ghostty.bash" ]; then export GHOSTTY_BASH_ENV="$ENV"; fi; "#
                + #"if [ -z "${HISTFILE+x}" ]; then export HISTFILE="$HOME/.bash_history" GHOSTTY_BASH_UNEXPORT_HISTFILE=1; fi; "#
                + #"export GHOSTTY_BASH_INJECT=1 ENV="\#(scripts)/bash/ghostty.bash"; "#
                + "exec \(quotedShell) --posix -li; fi; "
                + "exec \(quotedShell) -li"
        default:
            script += "exec \(quotedShell) -li"
        }
        return script
    }
}
