import Foundation
import Testing
@testable import Plume

@MainActor
struct CodexComposerCommandTests {
    @Test func bothPrefixesResolveOnlyLeadingCommands() {
        for prefix in ["$", "/"] {
            #expect(CodexComposerCommand.resolve(prefix + "btw How so?", skills: []) == .sideQuestion("How so?"))
            #expect(CodexComposerCommand.resolve(prefix + "rc", skills: []) == .remoteControl)
            #expect(CodexComposerCommand.resolve(prefix + "compact", skills: []) == .compact)
            #expect(CodexComposerCommand.resolve(prefix + "add-dir 'My Folder'", skills: []) == .addDirectory("My Folder"))
            for before in ["Please ", "\\", "\u{60}"] {
                #expect(CodexComposerCommand.resolve(before + prefix + "compact", skills: []) == nil)
            }
            #expect(CodexComposerCommand.resolve(prefix + "cd", skills: []) == nil)
            for invalid in ["btw", "rc extra", "compact extra", "add-dir one\ntwo"] {
                guard case .invalid = CodexComposerCommand.resolve(prefix + invalid, skills: []) else {
                    Issue.record("Expected invalid command \(prefix)\(invalid)")
                    continue
                }
            }
        }
    }

    @Test func slashCommandsStillAllowLeadingWhitespace() {
        #expect(CodexComposerCommand.resolve(" \n /btw private question", skills: []) == .sideQuestion("private question"))
        #expect(CodexComposerCommand.resolve(" \n /add-dir", skills: []) == .addDirectory(""))
        #expect(CodexComposerCommand.resolve(" \n $btw private question", skills: []) == nil)
    }

    @Test func dollarCompletionInsertsItsPrefixAndHighlightsOnlyTheLeadingAlias() throws {
        let commands = CodexComposerCommand.completions(prefix: "$", skills: [])
        let match = try #require(SlashCommandMatcher.matches(query: "com", in: commands).first)
        let accepted = SlashCommandMatcher.accepting(match, in: "$com", prefix: "$")
        #expect(accepted.text == "$compact ")
        #expect(accepted.caretLocation == "$compact ".utf16.count)
        #expect(SlashCommandMatcher.recognizedCommandRange(text: accepted.text, commandNames: ["compact"], prefix: "$")?.length == 8)
        #expect(SlashCommandMatcher.recognizedCommandRange(text: "Explain $compact", commandNames: ["compact"], prefix: "$") == nil)
    }

    @Test func dollarAliasesWaitForSkillDiscovery() {
        #expect(CodexComposerCommand.completions(prefix: "$", skills: nil).isEmpty)
        #expect(CodexComposerCommand.resolve("$rc", skills: nil) == .invalid("Use /rc until Codex skills load."))
        #expect(CodexComposerCommand.resolve("$review", skills: nil) == nil)
        #expect(CodexComposerCommand.resolve("/rc", skills: nil) == .remoteControl)
    }

    @Test func nativeSkillWinsDollarCollisionAndSlashStillRunsCommand() {
        let skills = [CodexSkill(name: "compact", path: "/skill", description: "Native")]
        #expect(CodexComposerCommand.resolve("$compact", skills: skills) == nil)
        #expect(CodexComposerCommand.resolve("/compact", skills: skills) == .compact)
        for prefix in ["$", "/"] {
            let choices = CodexComposerCommand.completions(prefix: prefix, skills: skills)
            #expect(choices.count == 4)
            #expect(choices.first { $0.name == "compact" }?.isPlumeProvided == (prefix == "/"))
        }
    }
}
