import Foundation
import Testing
@testable import Plume

struct LiveAgentCLIUpdatesTests {
    @Test func claudeUsesTheLoginShellsConfigDirectoryAndChannel() async throws {
        let path = "/home/.local/share/claude/versions/2.1.9"
        var client = fixture(path, "2.1.9 (Claude Code)", "2.1.10\n")
        client.claudeSettings = { url in
            #expect(url.path == "/config/settings.json")
            return Data(#"{"autoUpdatesChannel":"stable"}"#.utf8)
        }
        client.fetch = { url in
            #expect(url.absoluteString == "https://downloads.claude.ai/claude-code-releases/stable")
            return Data("2.1.10\n".utf8)
        }
        let release = try await client.check(.claudeCode)
        #expect(release.installed == "2.1.9")
        #expect(release.latest == "2.1.10")
        #expect(release.action == .automatic(executable: path, arguments: ["update"]))
    }

    @Test func codexRequiresTheStandaloneInstallAndUpdateSubcommand() async throws {
        let path = "/codex-home/packages/standalone/releases/0.179.0/bin/codex"
        let response = #"{"tag_name":"rust-v0.180.0"}"#
        let client = fixture(path, "codex-cli 0.179.0", response, extra: "  update  Update Codex")
        let release = try await client.check(.codex)
        #expect(release.latest == "0.180.0")
        #expect(release.action == .automatic(executable: path, arguments: ["update"]))

        let old = fixture(path, "codex-cli 0.179.0", response, extra: "  help  Show help")
        let unknown = fixture("/custom/bin/codex", "codex-cli 0.179.0", response)
        #expect(try await old.check(.codex).action == .manual(command: nil))
        #expect(try await unknown.check(.codex).action == .manual(command: nil))
    }

    @Test func loginShellFunctionsBlockTheProbe() async {
        var client = fixture("", "", "")
        client.run = { command, timeout in
            let result = try await ChildProcess.run(
                executable: "/bin/sh",
                arguments: ["-c", "codex() { echo 'codex-cli 0.1.0'; }; \(command)"],
                environment: ["PATH": "/", "HOME": "/fixture"],
                timeout: timeout
            )
            #expect(result.status == 0)
            #expect(!result.stdout.contains("0.1.0"))
            return result.stdout
        }
        do {
            _ = try await client.check(.codex)
            Issue.record("Expected manual instructions for a shell function")
        } catch {
            #expect(error.localizedDescription.contains("Update Codex in your terminal"))
        }
    }

    @Test func prereleaseCodexSkipsStableReleaseChecks() async {
        for path in [
            "/codex-home/packages/standalone/releases/0.180.0/bin/codex",
            "/node/lib/node_modules/@openai/codex/bin/codex.js",
            "/brew/Caskroom/codex/0.180.0/codex",
        ] {
            var client = fixture(path, "codex-cli 0.180.0-alpha.2", "")
            client.fetch = { url in
                Issue.record("Unexpected release check at \(url)")
                return Data()
            }
            do {
                _ = try await client.check(.codex)
                Issue.record("Expected terminal guidance for \(path)")
            } catch {
                #expect(error.localizedDescription.contains("Check this Codex prerelease in your terminal"))
            }
        }
    }

    @Test func homebrewCasksOnlyOfferAnExternalCommand() async throws {
        let client = fixture("/brew/Caskroom/claude-code@latest/2.1.9/claude", "2.1.9", #"{"version":"2.1.10"}"#)
        let release = try await client.check(.claudeCode)
        #expect(release.action == .manual(command: "brew upgrade --cask claude-code@latest"))
        await #expect(throws: ChildProcessError.self) { try await client.update(.claudeCode, release: release) }
    }

    @Test func onlyTheAntigravityCaskAcceptsANumericBuildSuffix() async throws {
        let path = "/brew/Caskroom/antigravity-cli/1.6.3/agy"
        let response = #"{"version":"1.6.4,4620199824064512"}"#
        let release = try await fixture(path, "1.6.3", response).check(.antigravity)
        #expect(release.latest == "1.6.4")
        #expect(release.isOutdated)
        #expect(release.action == .manual(command: "brew upgrade --cask antigravity-cli"))

        let malformed = fixture(path, "1.6.3", #"{"version":"1.6.4,462x"}"#)
        let native = fixture("/home/.local/bin/agy", "1.6.3", response)
        await #expect(throws: ChildProcessError.self) { try await malformed.check(.antigravity) }
        await #expect(throws: ChildProcessError.self) { try await native.check(.antigravity) }
    }

    @Test func npmMustOwnTheResolvedPackage() async throws {
        let path = "/node/lib/node_modules/@openai/codex/bin/codex.js"
        let response = #"{"version":"0.180.0"}"#
        let matching = fixture(path, "0.179.0", response, extra: "/node/bin/npm\n/node/lib/node_modules\n")
        let mismatched = fixture(path, "0.179.0", response, extra: "/other/bin/npm\n/other/lib/node_modules\n")
        let release = try await matching.check(.codex)
        #expect(release.action == .automatic(executable: "/node/bin/npm", arguments: ["install", "--global", "--prefix", "/node", "@openai/codex@0.180.0"]))
        #expect(try await mismatched.check(.codex).action == .manual(command: nil))
    }

    @Test func updateRechecksTheInstallAndQuotesTheCommand() async throws {
        let path = "/home/.local/bin/agy"
        let response = #"{"version":"1.2.3"}"#
        let client = fixture(path, "Antigravity CLI v1.2.2", response)
        let release = try await client.check(.antigravity)
        #expect(release.action == .automatic(executable: path, arguments: ["update"]))
        let moved = fixture("/another/agy", "v1.2.2", response)
        await #expect(throws: ChildProcessError.self) { try await moved.update(.antigravity, release: release) }

        let commands = CommandLog()
        var updater = client
        updater.run = { command, timeout in
            if command.contains("--version") { return try await client.run(command, timeout) }
            await commands.record(command)
            return ""
        }
        try await updater.update(.antigravity, release: release)
        #expect(await commands.recorded == ["exec '/home/.local/bin/agy' 'update'"])
    }

    @Test func ignoresStartupBannersAndRejectsMalformedVersions() async {
        let missing = fixture("/custom/agy", "not installed", #"{"version":"1.0.0"}"#)
        let invalid = fixture("/custom/agy", "1.0.0", #"{"version":"2.0.0 && other"}"#)
        await #expect(throws: ChildProcessError.self) { try await missing.check(.antigravity) }
        await #expect(throws: ChildProcessError.self) { try await invalid.check(.antigravity) }
    }

    private func fixture(_ path: String, _ version: String, _ response: String, extra: String? = nil) -> LiveAgentCLIUpdates {
        LiveAgentCLIUpdates(
            run: { command, _ in
                if command.contains("--version") {
                    return "Shell 9.9.9\nPLUME_CLI\0\(path)\0/home\0/config\0/codex-home\0\(version)\n"
                }
                if let extra, command.contains("--help") || command.contains("command -v npm") { return extra }
                Issue.record("Unexpected command \(command)")
                throw ChildProcessError(message: "Unexpected command")
            },
            fetch: { _ in Data(response.utf8) },
            claudeSettings: { _ in nil }
        )
    }

    private actor CommandLog {
        var recorded: [String] = []
        func record(_ command: String) { recorded.append(command) }
    }
}
