import Testing
import Foundation
@testable import Plume

struct ClaudeCodeSettingsResolverTests {
    private func writeFixture(_ contents: String?) -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeCodeSettingsResolverTests-\(UUID().uuidString).json")
            .path
        if let contents {
            try? contents.write(toFile: path, atomically: true, encoding: .utf8)
        }
        return path
    }

    @Test func resolvesTheConfiguredMode() {
        let path = writeFixture("""
        { "permissions": { "defaultMode": "plan" } }
        """)
        #expect(ClaudeCodeSettingsResolver.resolvedDefaultPermissionMode(settingsPath: path) == .plan)
    }

    @Test func missingFileResolvesToNil() {
        let path = writeFixture(nil)
        #expect(ClaudeCodeSettingsResolver.resolvedDefaultPermissionMode(settingsPath: path) == nil)
    }

    @Test func malformedJSONResolvesToNil() {
        let path = writeFixture("{ not valid json")
        #expect(ClaudeCodeSettingsResolver.resolvedDefaultPermissionMode(settingsPath: path) == nil)
    }

    @Test func missingKeyResolvesToNil() {
        let path = writeFixture("""
        { "permissions": { "allow": [] } }
        """)
        #expect(ClaudeCodeSettingsResolver.resolvedDefaultPermissionMode(settingsPath: path) == nil)
    }

    @Test func theSettingsFilesNameForManualResolvesToManual() {
        let path = writeFixture(#"{ "permissions": { "defaultMode": "default" } }"#)
        #expect(ClaudeCodeSettingsResolver.resolvedDefaultPermissionMode(settingsPath: path) == .manual)
    }

    /// Nil would launch in Accept Edits, looser than `dontAsk`.
    @Test func unrecognizedModeResolvesToManual() {
        let path = writeFixture(#"{ "permissions": { "defaultMode": "dontAsk" } }"#)
        #expect(ClaudeCodeSettingsResolver.resolvedDefaultPermissionMode(settingsPath: path) == .manual)
    }

    private func resolvedModel(shared: String?) -> AgentModel? {
        ClaudeCodeSettingsResolver.resolvedDefaultModel(settingsPath: writeFixture(shared))
    }

    @Test func configuredModelIDStaysAsWritten() {
        let path = writeFixture(#"{ "model": "opus[1m]" }"#)
        #expect(ClaudeCodeSettingsResolver.configuredModelID(settingsPath: path) == "opus[1m]")
    }

    @Test func resolvesTheConfiguredModelAlias() {
        #expect(resolvedModel(shared: #"{ "model": "sonnet" }"#)?.id == "claude-sonnet-5-6")
    }

    /// `opus[1m]` is exactly the top-level alias Plume's own picker sends, so
    /// a `~/.claude/settings.json` configuring it resolves to that same
    /// entry — shown as "Opus" until a session reports the resolved version.
    @Test func resolvesAnAliasCarryingAContextSuffix() {
        #expect(resolvedModel(shared: #"{ "model": "opus[1m]" }"#) == .opus)
        #expect(AgentModel.opus.label == "Opus")
    }

    /// A bare `opus` runs Opus 5.6 at 1M, so the Default item must not name
    /// a 200K variant.
    @Test func aBareAliasResolvesToTheOneMillionModel() throws {
        let model = try #require(resolvedModel(shared: #"{ "model": "opus" }"#))
        #expect(model.label == "Opus 5.6")
        #expect(model.nominalContextWindow == 1_000_000)
    }

    @Test func resolvesAFullModelID() {
        #expect(resolvedModel(shared: #"{ "model": "claude-opus-5" }"#)?.id == "claude-opus-5")
    }

    @Test func missingModelKeyResolvesToNil() {
        #expect(resolvedModel(shared: "{}") == nil)
    }

    /// A model this build has no preset for is still what the CLI will launch
    /// on, so it resolves to itself rather than being discarded.
    @Test func anUnfamiliarModelResolvesToItsOwnID() {
        #expect(resolvedModel(shared: #"{ "model": "claude-next-7" }"#)?.id == "claude-next-7")
    }

    @Test func missingFilesResolveTheModelToNil() {
        #expect(resolvedModel(shared: nil) == nil)
    }
}
