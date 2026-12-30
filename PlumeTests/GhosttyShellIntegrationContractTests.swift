import Foundation
import GhosttyTerminal
import Testing
@testable import Plume

/// `LoginShellCommand.replayingLoginShell` starts its shell from `/bin/sh`,
/// which Ghostty doesn't inject, so it sets the environment the package's
/// shell-integration scripts document for hosts that start the shell
/// themselves. These tests fail when a pin upgrade moves those scripts or
/// changes the variables they read.
@Suite(.serialized)
struct GhosttyShellIntegrationContractTests {
    private static let homebrewBash = "/opt/homebrew/bin/bash"

    private func integrationDirectory() throws -> URL {
        try #require(GhosttyRuntimeResources.directoryURL).appending(path: "shell-integration")
    }

    private func script(_ path: String) throws -> String {
        try String(contentsOf: integrationDirectory().appending(path: path), encoding: .utf8)
    }

    @Test func theZshBootstrapReadsTheVariablesThePreludeSets() throws {
        let zshenv = try script("zsh/.zshenv")
        #expect(zshenv.contains("GHOSTTY_ZSH_ZDOTDIR"))
        #expect(FileManager.default.fileExists(atPath: try integrationDirectory().appending(path: "zsh/ghostty-integration").path))
    }

    @Test func theBashScriptReadsTheVariablesThePreludeSets() throws {
        let bash = try script("bash/ghostty.bash")
        for variable in ["GHOSTTY_BASH_INJECT", "GHOSTTY_BASH_ENV", "GHOSTTY_BASH_UNEXPORT_HISTFILE"] {
            #expect(bash.contains(variable), "ghostty.bash no longer reads \(variable)")
        }
        #expect(FileManager.default.fileExists(atPath: try integrationDirectory().appending(path: "bash/bash-preexec.sh").path))
    }

    @Test func zshLoadsTheIntegrationAfterReplaying() throws {
        let output = try run(shell: "/bin/zsh", probe: "print -r -- PROBE:${+_ghostty_integration_loaded}:${+PLUME_RESTORE_HISTORY}")
        #expect(output.replayedFirst)
        #expect(output.text.contains("PROBE:1:0"))
        #expect(!output.copyRemains)
    }

    @Test func zshKeepsTheUsersZDOTDIR() throws {
        let zdotdir = FileManager.default.temporaryDirectory.appending(path: "zdotdir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: zdotdir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: zdotdir) }
        try "MARK_FROM_USER_ZSHRC=1\n".write(to: zdotdir.appending(path: ".zshrc"), atomically: true, encoding: .utf8)

        let output = try run(
            shell: "/bin/zsh",
            probe: "print -r -- PROBE:${+_ghostty_integration_loaded}:${MARK_FROM_USER_ZSHRC-}:${ZDOTDIR}",
            environment: ["ZDOTDIR": zdotdir.path]
        )
        #expect(output.text.contains("PROBE:1:1:\(zdotdir.path)"))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: homebrewBash), "needs Homebrew's bash"))
    func bashLoadsTheIntegrationAfterReplaying() throws {
        let output = try run(
            shell: Self.homebrewBash,
            probe: "echo PROBE:$(declare -F _ghostty_precmd):${ENV-unset}:$(shopt -o posix | tr -s ' \\t' ' ')"
        )
        #expect(output.replayedFirst)
        #expect(output.text.contains("PROBE:_ghostty_precmd:unset:posix off"))
        #expect(!output.copyRemains)
    }

    /// Ghostty sets these itself for a shell named in `shell-integration`.
    @Test func zshLoadsOnceWhenGhosttyAlreadyInjected() throws {
        let output = try run(
            shell: "/bin/zsh",
            probe: "print -r -- PROBE:${+_ghostty_integration_loaded}:${ZDOTDIR-unset}",
            environment: ["ZDOTDIR": try integrationDirectory().appending(path: "zsh").path],
            integration: "zsh"
        )
        #expect(output.text.contains("PROBE:1:unset"))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: homebrewBash), "needs Homebrew's bash"))
    func bashLoadsOnceWhenGhosttyAlreadyInjected() throws {
        let output = try run(
            shell: Self.homebrewBash,
            probe: "echo PROBE:$(declare -F _ghostty_precmd):${ENV-unset}",
            environment: ["ENV": try integrationDirectory().appending(path: "bash/ghostty.bash").path, "GHOSTTY_BASH_INJECT": "1"],
            integration: "bash"
        )
        #expect(output.text.contains("PROBE:_ghostty_precmd:unset"))
    }

    @Test func anotherShellStartsPlainAfterReplaying() throws {
        let output = try run(shell: "/bin/sh", probe: "echo PROBE:${PLUME_RESTORE_HISTORY-unset}")
        #expect(output.replayedFirst)
        #expect(output.text.contains("PROBE:unset"))
        #expect(!output.copyRemains)
    }

    private struct Output {
        var text: String
        var replayedFirst: Bool
        var copyRemains: Bool
    }

    private static let replayed = "earlier output from the last launch"

    /// Runs the real command with an empty home, so no profile of the
    /// developer's interferes, and feeds the probe on stdin.
    private func run(shell: String, probe: String, environment extra: [String: String] = [:], integration: String = "detect") throws -> Output {
        let home = FileManager.default.temporaryDirectory.appending(path: "integration-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let copy = home.appending(path: "replay.txt")
        try "\(Self.replayed)\n".write(to: copy, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", LoginShellCommand.replayingLoginShell(shell: shell, integration: integration)]
        process.environment = [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin",
            "GHOSTTY_RESOURCES_DIR": try #require(GhosttyRuntimeResources.directoryURL).path,
            LoginShellCommand.restoreHistoryEnvironmentKey: copy.path,
        ].merging(extra) { $1 }
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        input.fileHandleForWriting.write(Data("\(probe)\nexit\n".utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let text = String(decoding: data, as: UTF8.self)
        let replayedAt = text.range(of: Self.replayed)?.lowerBound
        let probeAt = text.range(of: "PROBE:")?.lowerBound
        return Output(
            text: text,
            replayedFirst: replayedAt != nil && probeAt != nil && replayedAt! < probeAt!,
            copyRemains: FileManager.default.fileExists(atPath: copy.path)
        )
    }
}
