import Testing
import Foundation
@testable import Plume

@MainActor
struct HeadlessCommandTests {
    private func permissionModeToken(in arguments: [String]) -> String? {
        guard let flagIndex = arguments.firstIndex(of: "--permission-mode") else { return nil }
        let tokenIndex = arguments.index(after: flagIndex)
        return arguments.indices.contains(tokenIndex) ? arguments[tokenIndex] : nil
    }

    @Test func passesPlanWhenResolvedToPlan() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: .plan,
            settingsPath: nil
        )
        #expect(permissionModeToken(in: arguments) == "plan")
    }

    @Test func passesAcceptEditsWhenResolvedToAcceptEdits() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: .acceptEdits,
            settingsPath: nil
        )
        #expect(permissionModeToken(in: arguments) == "acceptEdits")
    }

    @Test func passesAutoWhenResolvedToAuto() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: .auto,
            settingsPath: nil
        )
        #expect(permissionModeToken(in: arguments) == "auto")
    }

    @Test func passesBypassPermissionsWhenResolvedToBypassPermissions() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: .bypassPermissions,
            settingsPath: nil
        )
        #expect(permissionModeToken(in: arguments) == "bypassPermissions")
    }

    /// `.acceptEdits` is the floor when resolution comes back with nothing —
    /// not Plume's preferred mode, just what keeps a `-p` session out of
    /// Manual.
    @Test func fallsBackToAcceptEditsWhenResolutionIsNil() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: nil,
            settingsPath: nil
        )
        #expect(permissionModeToken(in: arguments) == "acceptEdits")
    }

    @Test(arguments: [PermissionMode.acceptEdits, .bypassPermissions])
    func allowsSwitchingToBypassMidSession(mode: PermissionMode) {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: mode,
            settingsPath: nil
        )
        #expect(arguments.contains("--allow-dangerously-skip-permissions"))
        #expect(!arguments.contains("--dangerously-skip-permissions"))
    }

    @Test func appendsTheSystemPromptRuleFile() throws {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: nil,
            settingsPath: nil,
            systemPromptRulePath: "/rules/plume.md"
        )
        let flag = try #require(arguments.firstIndex(of: "--append-system-prompt-file"))
        #expect(arguments[flag + 1] == "/rules/plume.md")
    }

    @Test func omitsTheSystemPromptRuleWithoutAFile() {
        let arguments = HeadlessCommand.arguments(resumeSessionID: nil, permissionMode: nil, settingsPath: nil)
        #expect(!arguments.contains("--append-system-prompt-file"))
    }

    @Test func environmentOptsIntoArtifactsAndKeepsThePlumeMarker() {
        #expect(HeadlessCommand.environment["CLAUDE_CODE_ARTIFACT"] == "1")
        #expect(HeadlessCommand.environment["PLUME"] == "1")
        #expect(LoginShellCommand.plumeEnvironment["CLAUDE_CODE_ARTIFACT"] == nil)
    }
}

/// `--model` carries the tab's pre-launch choice, so the first turn runs on
/// the model the user picked rather than the CLI's default.
@MainActor
struct HeadlessCommandModelTests {
    private func modelToken(in arguments: [String]) -> String? {
        guard let flagIndex = arguments.firstIndex(of: "--model") else { return nil }
        let tokenIndex = arguments.index(after: flagIndex)
        return arguments.indices.contains(tokenIndex) ? arguments[tokenIndex] : nil
    }

    @Test func passesTheChosenModel() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: nil,
            settingsPath: nil,
            model: .opus
        )
        #expect(modelToken(in: arguments) == AgentModel.opus.id)
    }

    /// The top-level presets send the CLI's own aliases — the 1M form where
    /// one exists — so the CLI resolves the current version itself.
    @Test(arguments: [
        (AgentModel.opus, "opus[1m]"),
        (AgentModel.sonnet, "sonnet[1m]"),
        (AgentModel.fable, "fable"),
    ])
    func passesTheOneMillionIDForTheTopLevelPresets(model: AgentModel, expected: String) {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: nil,
            settingsPath: nil,
            model: model
        )
        #expect(modelToken(in: arguments) == expected)
    }

    /// A model ID typed into the menu's "Other…" field reaches the command
    /// line intact, so the picker isn't limited to this build's list.
    @Test func passesAnUnknownModelIDVerbatim() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: nil,
            settingsPath: nil,
            model: AgentModel(unrecognizedID: "claude-next-7")
        )
        #expect(modelToken(in: arguments) == "claude-next-7")
    }

    /// No choice means no flag, so the CLI keeps its own default rather than
    /// being pinned to a guess Plume invented.
    @Test func omitsTheFlagWhenNoModelIsChosen() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: nil,
            settingsPath: nil,
            model: nil
        )
        #expect(!arguments.contains("--model"))
    }

    @Test func passesALaunchEffortOnlyWhenGiven() {
        let plain = HeadlessCommand.arguments(resumeSessionID: nil, permissionMode: nil, settingsPath: nil)
        #expect(!plain.contains("--effort"))

        let chosen = HeadlessCommand.arguments(resumeSessionID: nil, permissionMode: nil, settingsPath: nil, effort: .xhigh)
        let index = chosen.firstIndex(of: "--effort")
        #expect(index.map { chosen[$0 + 1] } == "xhigh")
    }

    /// A bare `--resume` restores the model the conversation already used, so
    /// replaying an unchosen snapshot could only override a model changed
    /// elsewhere. See "Model on resume" in docs/headless-protocol.md.
    @Test func omitsTheFlagWhenResumingWithAnUnchosenModel() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: "session-1",
            permissionMode: nil,
            settingsPath: nil,
            model: .sonnet,
            isModelExplicitlyChosen: false
        )
        #expect(!arguments.contains("--model"))
        #expect(arguments.contains("--resume"))
    }

    @Test func passesTheFlagWhenResumingAfterTheUserPickedAModel() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: "session-1",
            permissionMode: nil,
            settingsPath: nil,
            model: .opus,
            isModelExplicitlyChosen: true
        )
        #expect(modelToken(in: arguments) == AgentModel.opus.id)
    }

    /// The rule is about resuming only: a cold launch has no conversation to
    /// restore from, so the snapshot is the best guess available.
    @Test func passesAnUnchosenModelOnAColdLaunch() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: nil,
            settingsPath: nil,
            model: .sonnet,
            isModelExplicitlyChosen: false
        )
        #expect(modelToken(in: arguments) == AgentModel.sonnet.id)
    }
}

/// Locks down the login-shell wrap that puts `claude` on PATH. A GUI-launched
/// app inherits launchd's minimal PATH, so exec'ing `claude` directly fails
/// with "No such file or directory" even though a terminal finds it.
@MainActor
struct HeadlessLoginShellCommandTests {
    @Test func argumentsRunThroughALoginShell() {
        let command = LoginShellCommand.wrap(arguments: ["claude", "-p"])
        #expect(command.contains("-lic"))
    }

    /// Each argument must reach the program as its own word, unmangled — a
    /// spaced settings path and the JSON-ish stream-json tokens are the ones
    /// at risk from the trip through two shells.
    @Test func everyArgumentSurvivesAsASeparateWord() throws {
        let arguments = [
            "-p",
            "--output-format", "stream-json",
            "--settings", "/tmp/a b/settings.json",
            "--permission-prompt-tool", "stdio"
        ]
        // `printf` stands in for `claude`, so what gets asserted is the real
        // wrap's word splitting rather than a stubbed command string.
        let command = LoginShellCommand.wrap(
            arguments: ["printf", "%s\\n"] + arguments, shell: "/bin/zsh"
        )
        // An empty home, so nobody's shell profile can print into the words.
        let home = FileManager.default.temporaryDirectory.appending(path: "plume-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let process = Process()
        process.environment = ["HOME": home.path, "ZDOTDIR": home.path, "PATH": "/usr/bin:/bin"]
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let words = String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
        #expect(words == arguments)
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        guard let flagIndex = arguments.firstIndex(of: flag) else { return nil }
        let valueIndex = arguments.index(after: flagIndex)
        return arguments.indices.contains(valueIndex) ? arguments[valueIndex] : nil
    }

    @Test func omitsForkFlagsWhenNotForking() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: "session-1",
            permissionMode: .acceptEdits,
            settingsPath: nil
        )
        #expect(!arguments.contains("--fork-session"))
        #expect(!arguments.contains("--resume-session-at"))
    }

    @Test func forkingResumeCarriesTheCutAndTheNewSessionID() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: "session-1",
            permissionMode: .acceptEdits,
            settingsPath: nil,
            fork: HeadlessCommand.Fork(
                newSessionID: "session-2",
                cutAfterMessageUUID: "keep-through-here"
            )
        )
        #expect(value(after: "--resume", in: arguments) == "session-1")
        #expect(arguments.contains("--fork-session"))
        #expect(value(after: "--session-id", in: arguments) == "session-2")
        #expect(value(after: "--resume-session-at", in: arguments) == "keep-through-here")
    }

    /// The CLI rejects the fork flags without something to resume from, so a
    /// fork without a session id is dropped rather than sent and refused.
    @Test func forkWithoutAResumeIsIgnored() {
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: nil,
            permissionMode: .acceptEdits,
            settingsPath: nil,
            fork: HeadlessCommand.Fork(
                newSessionID: "session-2",
                cutAfterMessageUUID: "keep-through-here"
            )
        )
        #expect(!arguments.contains("--fork-session"))
        #expect(!arguments.contains("--resume-session-at"))
    }
}
