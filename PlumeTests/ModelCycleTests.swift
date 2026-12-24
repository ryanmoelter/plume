import AppKit
import Testing
@testable import Plume

@Suite struct ModelCycleTests {
    private let models = ["a", "b", "c"].map { AgentModel(id: $0, label: $0.uppercased()) }

    @Test func modelAdvancesAndWraps() {
        #expect(ModelCycle.nextModel(in: models, after: models[0])?.id == "b")
        #expect(ModelCycle.nextModel(in: models, after: models[2])?.id == "a")
    }

    @Test func unknownCurrentModelStartsAtTheFirst() {
        #expect(ModelCycle.nextModel(in: models, after: AgentModel(id: "zz", label: "ZZ"))?.id == "a")
        #expect(ModelCycle.nextModel(in: models, after: nil)?.id == "a")
    }

    /// The CLI's catalog lists aliases, while a running session reports the
    /// model each one resolved to at the start of every turn.
    @Test func runningModelIsFoundThroughItsAlias() {
        let aliases = ["opus", "fable", "sonnet", "haiku"].map { AgentModel(id: $0, label: $0) }
        let resolved = [
            "opus": "claude-opus-5-5", "fable": "claude-fable-5-2",
            "sonnet": "claude-sonnet-5-5", "haiku": "claude-haiku-5-5",
        ]
        #expect(ModelCycle.nextModel(in: aliases, after: .opus5dot5, resolvedIDs: resolved)?.id == "fable")
        #expect(ModelCycle.nextModel(in: aliases, after: AgentModel(unrecognizedID: "claude-haiku-5-5"), resolvedIDs: resolved)?.id == "opus")
        #expect(ModelCycle.nextModel(in: aliases, after: AgentModel(unrecognizedID: "claude-sonnet-5-5[1m]"), resolvedIDs: resolved)?.id == "haiku")
        #expect(ModelCycle.nextModel(in: aliases, after: .opus, resolvedIDs: resolved)?.id == "fable")
    }

    @Test func emptyModelListHasNoNext() {
        #expect(ModelCycle.nextModel(in: [], after: nil) == nil)
    }

    @Test func providerAdvancesAndWraps() {
        let both: [AgentProviderKind] = [.claudeCode, .codex]
        #expect(ModelCycle.nextProvider(in: both, after: .claudeCode) == .codex)
        #expect(ModelCycle.nextProvider(in: both, after: .codex) == .claudeCode)
    }

    @Test func cycleStaysWithinTheTopLevelModels() {
        let many = (0..<6).map { AgentModel(id: "m\($0)", label: "M\($0)") }
        let top = ModelCycle.topLevel(many)
        #expect(top.count == ModelCycle.topLevelCount)
        #expect(ModelCycle.nextModel(in: top, after: many[3])?.id == "m0")
        #expect(ModelCycle.nextModel(in: top, after: many[4])?.id == "m0")
    }

    @Test func lonelyProviderHasNoNext() {
        #expect(ModelCycle.nextProvider(in: [.claudeCode], after: .claudeCode) == nil)
        #expect(ModelCycle.nextProvider(in: [], after: .claudeCode) == nil)
    }

    @Test func defaultChordsAreOptionTabAndOptionShiftTab() {
        let bindings = ShortcutBindings()
        #expect(bindings[.nextModel]?.displayName == "⌥⇥")
        #expect(bindings[.nextProvider]?.displayName == "⌥⇧⇥")
        #expect(MenuShortcut(displayName: "⌥⇧⇥") == bindings[.nextProvider])
    }

    @Test func shiftTabMatchesWhateverCharacterItReports() {
        let chord = ShortcutBindings()[.nextProvider]!
        #expect(chord.matches(characters: "\u{19}", flags: [.option, .shift]))
        #expect(chord.matches(characters: "\t", flags: [.option, .shift]))
        #expect(!chord.matches(characters: "\t", flags: [.option]))
    }

    @Test func defaultsDoNotCollide() {
        let all = ShortcutBindings().all
        #expect(Set(all.map(\.displayName)).count == all.count)
    }
}
