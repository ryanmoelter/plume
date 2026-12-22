import Testing
import Foundation
@testable import Plume

struct LoginShellCommandTests {
    @Test func wrapsWithTheGivenShellAsALoginInteractiveShell() {
        #expect(LoginShellCommand.wrap("claude 'hello'", shell: "/bin/zsh") == "/bin/zsh -lic 'claude '\\''hello'\\'''")
    }

    @Test func fallsBackToZshWhenShellIsNil() {
        #expect(LoginShellCommand.wrap("claude", shell: nil) == "/bin/zsh -lic 'claude'")
    }

    @Test func fallsBackToZshWhenShellIsEmpty() {
        #expect(LoginShellCommand.wrap("claude", shell: "") == "/bin/zsh -lic 'claude'")
    }

    @Test func honorsAnExplicitNonDefaultShell() {
        #expect(LoginShellCommand.wrap("claude", shell: "/opt/homebrew/bin/fish") == "/opt/homebrew/bin/fish -lic 'claude'")
    }

    /// The inner command is quoted as a single argument, so its own quoting
    /// and shell metacharacters cannot escape into the outer `-lic` shell.
    @Test func innerCommandQuotingSurvivesTheOuterWrap() {
        let inner = "claude --settings '/tmp/a b.json' 'it'\\''s a message; rm -rf /'"
        let wrapped = LoginShellCommand.wrap(inner, shell: "/bin/zsh")
        #expect(wrapped == "/bin/zsh -lic \(shellQuoted(inner))")
    }

    @Test func loginShellWithNoInnerCommand() {
        #expect(LoginShellCommand.loginShell(shell: "/bin/zsh") == "/bin/zsh -li")
    }

    @Test func loginShellFallsBackToZsh() {
        #expect(LoginShellCommand.loginShell(shell: nil) == "/bin/zsh -li")
    }

    @Test func plumeEnvironmentMarksTheShell() {
        #expect(LoginShellCommand.plumeEnvironment == ["PLUME": "1"])
    }

    @Test func aTabsEnvironmentNamesItsTabTaskAndSocket() {
        let taskID = UUID()
        let tabID = UUID()
        let environment = LoginShellCommand.plumeEnvironment(
            taskID: taskID, tabID: tabID, socketPath: "/serving/cli.sock", bundleID: "com.example.Plume.debug"
        )
        #expect(environment["PLUME"] == "1")
        #expect(environment["PLUME_BUNDLE_ID"] == "com.example.Plume.debug")
        #expect(environment["PLUME_TASK_ID"] == taskID.uuidString)
        #expect(environment["PLUME_TAB_ID"] == tabID.uuidString)
        #expect(environment["PLUME_SOCKET"] == "/serving/cli.sock")
        #expect(LoginShellCommand.sharedPlumeEnvironment(socketPath: "/serving/cli.sock", bundleID: nil)["PLUME_TAB_ID"] == nil)
    }

    @Test func aTabWithNoTaskStillExportsItsTab() {
        let tabID = UUID()
        let environment = LoginShellCommand.plumeEnvironment(taskID: nil, tabID: tabID, socketPath: "/serving/cli.sock", bundleID: nil)
        #expect(environment["PLUME_TAB_ID"] == tabID.uuidString)
        #expect(environment["PLUME_TASK_ID"] == nil)
        #expect(environment["PLUME_SOCKET"] == "/serving/cli.sock")
    }

    @Test func noSocketIsExportedWhenTheServerIsNotServing() {
        let environment = LoginShellCommand.plumeEnvironment(taskID: UUID(), tabID: UUID(), socketPath: nil, bundleID: nil)
        #expect(environment["PLUME_SOCKET"] == nil)
        #expect(environment["PLUME_TAB_ID"] != nil)
        #expect(LoginShellCommand.sharedPlumeEnvironment(socketPath: nil, bundleID: nil, cliURL: nil) == ["PLUME": "1"])
    }

    @Test func theSharedEnvironmentNamesTheBundledTool() {
        let tool = URL(fileURLWithPath: "/Apps/Plume.app/Contents/Helpers/plume")
        let environment = LoginShellCommand.sharedPlumeEnvironment(socketPath: nil, bundleID: nil, cliURL: tool)
        #expect(environment["PLUME_CLI"] == tool.path)
        #expect(environment["PATH"] == nil)
        #expect(LoginShellCommand.instanceKeys.contains("PLUME_CLI"))
    }

    /// A process serving many tabs still names the app, so `plume wt` reads
    /// this build's Projects settings.
    @Test func theSharedEnvironmentNamesTheBundleWithoutASocket() {
        let environment = LoginShellCommand.sharedPlumeEnvironment(socketPath: nil, bundleID: "com.example.Plume", cliURL: nil)
        #expect(environment == ["PLUME": "1", "PLUME_BUNDLE_ID": "com.example.Plume"])
        #expect(UserDefaultsProjectSettingsSource(environment: environment).suiteName == "com.example.Plume")
    }

    @MainActor
    @Test func theDefaultsExportThePathTheServerServes() {
        let served = CLIServer.shared.socketPath
        #expect(LoginShellCommand.plumeEnvironment(taskID: UUID(), tabID: UUID())["PLUME_SOCKET"] == served)
        #expect(LoginShellCommand.sharedPlumeEnvironment()["PLUME_SOCKET"] == served)
        #expect(LoginShellCommand.sharedPlumeEnvironment()["PLUME_BUNDLE_ID"] == Bundle.main.bundleIdentifier)
    }

    /// The test host is the app, so launch has already dropped any keys an
    /// enclosing Plume's tab handed it.
    @Test func aChildEnvironmentCarriesOnlyThisAppsInstanceKeys() {
        let environment = LoginShellCommand.childEnvironment(overrides: ["PLUME_SOCKET": "/mine.sock"])
        #expect(environment["PLUME_SOCKET"] == "/mine.sock")
        #expect(environment["PLUME_TAB_ID"] == nil)
        #expect(environment["PLUME_TASK_ID"] == nil)
        #expect(environment["PLUME_EVENTS_DIR"] == nil)
        #expect(environment["PLUME_BUNDLE_ID"] == nil)
        #expect(LoginShellCommand.instanceKeys.contains("PLUME_BUNDLE_ID"))
        #expect(environment["PATH"] != nil)
    }

    @Test func aChildPathEndsWithTheBundledToolsDirectoryOnce() {
        let helpers = URL(fileURLWithPath: "/Apps/Plume.app/Contents/Helpers")
        let path = LoginShellCommand.childEnvironment(overrides: [:], helpersDirectory: helpers)["PATH"]
        #expect(path?.hasSuffix(":/Apps/Plume.app/Contents/Helpers") == true)
        #expect(path?.components(separatedBy: "/Apps/Plume.app/Contents/Helpers").count == 2)
    }

    @Test func aChildPathHasNoInheritedAppToolDirectories() {
        let helpers = URL(fileURLWithPath: "/Apps/Plume.app/Contents/Helpers")
        let path = LoginShellCommand.childEnvironment(overrides: [:], helpersDirectory: helpers)["PATH"] ?? ""
        let appEntries = path.split(separator: ":").map(String.init)
            .filter { $0.hasSuffix(".app/Contents/Helpers") || $0.hasSuffix(".app/Contents/MacOS") }
        #expect(appEntries == [helpers.path])
    }

    @Test func anExplicitChildPathIsLeftAlone() {
        let helpers = URL(fileURLWithPath: "/Apps/Plume.app/Contents/Helpers")
        let environment = LoginShellCommand.childEnvironment(overrides: ["PATH": "/opt/bin"], helpersDirectory: helpers)
        #expect(environment["PATH"] == "/opt/bin")
    }

    // MARK: - Replaying

    @Test func theReplayingShellIsThePreludeQuotedForSh() {
        let prelude = LoginShellCommand.replayingPrelude(shell: "/bin/zsh", integration: "detect")
        #expect(LoginShellCommand.replayingLoginShell(shell: "/bin/zsh") == "/bin/sh -c \(shellQuoted(prelude))")
    }

    @Test func thePreludePrintsDeletesAndUnsetsTheCopyBeforeExec() throws {
        let prelude = LoginShellCommand.replayingPrelude(shell: "/bin/zsh", integration: "detect")
        let cat = try #require(prelude.range(of: #"cat -- "$PLUME_RESTORE_HISTORY""#))
        let remove = try #require(prelude.range(of: #"rm -f -- "$PLUME_RESTORE_HISTORY""#))
        let unset = try #require(prelude.range(of: "unset PLUME_RESTORE_HISTORY;"))
        let exec = try #require(prelude.range(of: "exec "))
        #expect(cat.lowerBound < remove.lowerBound)
        #expect(remove.lowerBound < unset.lowerBound)
        #expect(unset.lowerBound < exec.lowerBound)
    }

    @Test func zshGetsItsIntegrationDirectory() {
        let prelude = LoginShellCommand.replayingPrelude(shell: "/opt/homebrew/bin/zsh", integration: "detect")
        #expect(prelude.contains(#"export ZDOTDIR="$GHOSTTY_RESOURCES_DIR/shell-integration/zsh""#))
        #expect(prelude.contains(#"export GHOSTTY_ZSH_ZDOTDIR="$ZDOTDIR""#))
        #expect(prelude.hasSuffix("exec '/opt/homebrew/bin/zsh' -li"))
    }

    @Test func bashGetsItsIntegrationInPOSIXMode() {
        let prelude = LoginShellCommand.replayingPrelude(shell: "/opt/homebrew/bin/bash", integration: "detect")
        #expect(prelude.contains(#"export GHOSTTY_BASH_INJECT=1 ENV="$GHOSTTY_RESOURCES_DIR/shell-integration/bash/ghostty.bash""#))
        #expect(prelude.contains(#"export GHOSTTY_BASH_ENV="$ENV""#))
        #expect(prelude.contains("GHOSTTY_BASH_UNEXPORT_HISTFILE=1"))
        #expect(prelude.contains("exec '/opt/homebrew/bin/bash' --posix -li"))
    }

    @Test(arguments: [
        ("/bin/bash", "detect"), ("/bin/bash", "bash"), ("/opt/homebrew/bin/fish", "detect"), ("/bin/zsh", "none"),
        ("/opt/homebrew/bin/bash", "none"), ("/bin/zsh", "bash"), ("/opt/homebrew/bin/bash", "zsh"),
    ])
    func noIntegrationStartsThePlainLoginShell(shell: String, integration: String) {
        let prelude = LoginShellCommand.replayingPrelude(shell: shell, integration: integration)
        #expect(!prelude.contains("GHOSTTY"))
        #expect(prelude.hasSuffix("exec \(shellQuoted(shell)) -li"))
    }

    @Test(arguments: [("/bin/zsh", "zsh"), ("/opt/homebrew/bin/bash", "bash")])
    func namingTheShellInjectsAsDetectDoes(shell: String, integration: String) {
        #expect(LoginShellCommand.replayingPrelude(shell: shell, integration: integration)
            == LoginShellCommand.replayingPrelude(shell: shell, integration: "detect"))
    }

    @Test(arguments: [nil, ""])
    func theReplayingShellFallsBackToZsh(shell: String?) {
        #expect(LoginShellCommand.replayingPrelude(shell: shell, integration: "none").hasSuffix("exec '/bin/zsh' -li"))
    }

    /// Runs the command, since only a shell can say whether the quoting holds.
    @Test func aShellPathWithSpacesAndQuotesSurvives() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "a dir's \"shell\" \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let shell = directory.appending(path: "sh")
        try FileManager.default.createSymbolicLink(at: shell, withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        let copy = directory.appending(path: "replay $(touch pwned).txt")
        try "replayed\n".write(to: copy, atomically: true, encoding: .utf8)

        let process = Process()
        let output = Pipe()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", LoginShellCommand.replayingLoginShell(shell: shell.path)]
        process.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", LoginShellCommand.restoreHistoryEnvironmentKey: copy.path]
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        input.fileHandleForWriting.write(Data("echo PROBE:$0\nexit\n".utf8))
        try input.fileHandleForWriting.close()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        #expect(text.hasPrefix("replayed\n"))
        #expect(text.contains("PROBE:\(shell.path)"))
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "pwned").path))
    }
}
