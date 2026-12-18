import Foundation
import SwiftUI
import Testing
@testable import Plume

/// Covers what a stored binding has to survive: a JSON round trip, falling
/// back to its default when unset, and never leaving two commands on one
/// chord.
@MainActor
struct ShortcutBindingsTests {
    @Test func menuShortcutRoundTripsThroughJSON() throws {
        let shortcut = MenuShortcut("j", modifiers: [.option, .shift])
        let decoded = try JSONDecoder().decode(
            MenuShortcut.self,
            from: JSONEncoder().encode(shortcut)
        )
        #expect(decoded == shortcut)
    }

    @Test func everyModifierCombinationRoundTrips() throws {
        let combinations: [EventModifiers] = [
            [], [.command], [.option], [.control], [.shift],
            [.command, .shift], [.option, .shift], [.command, .option, .control, .shift],
        ]
        for modifiers in combinations {
            let shortcut = MenuShortcut("k", modifiers: modifiers)
            let decoded = try JSONDecoder().decode(
                MenuShortcut.self,
                from: JSONEncoder().encode(shortcut)
            )
            #expect(decoded == shortcut)
        }
    }

    @Test func decodingRejectsAMultiCharacterKey() {
        let json = Data(#"{"key":"jk","modifiers":["command"]}"#.utf8)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(MenuShortcut.self, from: json)
        }
    }

    @Test func unboundActionsResolveToTheirDefaults() {
        let bindings = ShortcutBindings()
        for action in ShortcutAction.allCases {
            #expect(bindings[action] == action.defaultShortcut)
            #expect(!bindings.isCustomized(action))
        }
    }

    @Test func newItemCommandsShipWithAgentOnCommandAndTerminalOnOption() {
        #expect(ShortcutAction.newTask.defaultShortcut == MenuShortcut("n"))
        #expect(ShortcutAction.newTerminalTask.defaultShortcut == MenuShortcut("n", modifiers: [.command, .option]))
        #expect(ShortcutAction.newAgentTab.defaultShortcut == MenuShortcut("t"))
        #expect(ShortcutAction.newTerminalTab.defaultShortcut == MenuShortcut("t", modifiers: [.command, .option]))
        #expect(Array(ShortcutAction.menuActions.prefix(4)) == [.newTask, .newTerminalTask, .newAgentTab, .newTerminalTab])
        #expect(ShortcutAction.menuActions.prefix(4).map(\.label) == ["New Agent Task", "New Terminal Task", "New Chat Tab", "New Terminal Tab"])
    }

    @Test func aBlobStoredBeforeTheNewItemActionsDecodesOntoTheirDefaults() throws {
        let json = Data(#"{"nextTab":{"key":"j","modifiers":["option"]},"nextTask":null}"#.utf8)
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: json)

        #expect(decoded[.nextTab] == MenuShortcut("j", modifiers: [.option]))
        #expect(decoded[.nextTask] == nil)
        for action in [ShortcutAction.newTask, .newTerminalTask, .newAgentTab, .newTerminalTab] {
            #expect(decoded[action] == action.defaultShortcut)
            #expect(!decoded.isCustomized(action))
        }
    }

    @Test func aStoredBindingOnANewDefaultChordKeepsItAndUnbindsTheNewAction() throws {
        let json = Data(#"{"showHome":{"key":"n","modifiers":["command","option"]}}"#.utf8)
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: json)

        #expect(decoded[.showHome] == MenuShortcut("n", modifiers: [.command, .option]))
        #expect(decoded[.newTerminalTask] == nil)
        for action in [ShortcutAction.newTask, .newAgentTab, .newTerminalTab] {
            #expect(decoded[action] == action.defaultShortcut)
        }
    }

    @Test func noTwoDefaultOrFixedChordsCollide() {
        let composer = ShortcutAction.composerFormattingActions.compactMap(\.defaultShortcut)
        let chords = PlumeShortcuts.all(with: ShortcutBindings()) + composer + PlumeShortcuts.reserved
        for (index, chord) in chords.enumerated() {
            #expect(!chords[(index + 1)...].contains(chord), "\(chord.displayName) is bound twice")
        }
    }

    @Test func aFindChordCannotBeRecordedOntoAnAction() {
        var bindings = ShortcutBindings()
        for chord in PlumeShortcuts.reserved {
            let assigned = bindings.assign(chord, to: .sendNow)
            #expect(!assigned)
        }
        #expect(bindings[.sendNow] == nil)
        #expect(!PlumeShortcuts.all(with: bindings).contains(PlumeShortcuts.findNext))
    }

    @Test func aFindChordStoredBeforeItWasReservedFallsBackToTheDefault() throws {
        let stored = ShortcutBindings(overrides: [.nextTab: PlumeShortcuts.findNext, .sendNow: PlumeShortcuts.findInChat])
        let bindings = try JSONDecoder().decode(ShortcutBindings.self, from: JSONEncoder().encode(stored))

        #expect(bindings[.nextTab] == ShortcutAction.nextTab.defaultShortcut)
        #expect(bindings[.sendNow] == nil)
        #expect(!bindings.isCustomized(.nextTab))
        #expect(PlumeShortcuts.all(with: bindings).allSatisfy { !PlumeShortcuts.reserved.contains($0) })
    }

    @Test func homeShipsWithCommandShiftH() {
        #expect(ShortcutAction.showHome.defaultShortcut == MenuShortcut("h", modifiers: [.command, .shift]))
        #expect(ShortcutBindings().conflict(for: ShortcutAction.showHome.defaultShortcut!, excluding: .showHome) == nil)
    }

    @Test func sendNowIsBindableButShipsWithNoChord() {
        let defaults = ShortcutBindings()

        #expect(ShortcutAction.allCases.contains(.sendNow))
        #expect(ShortcutAction.sendNow.defaultShortcut == nil)
        #expect(defaults[.sendNow] == nil)
        #expect(defaults.all.count == ShortcutAction.menuActions.count - 1)
    }

    @Test func aRecordedSendNowChordJoinsTheClaimedShortcuts() {
        let chord = MenuShortcut("j", modifiers: [.command, .shift])
        var bindings = ShortcutBindings()
        bindings.assign(chord, to: .sendNow)

        #expect(bindings[.sendNow] == chord)
        #expect(bindings.isCustomized(.sendNow))
        #expect(PlumeShortcuts.all(with: bindings).contains(chord))
        #expect(!PlumeShortcuts.all(with: ShortcutBindings()).contains(chord))

        bindings.reset(.sendNow)
        #expect(bindings[.sendNow] == nil)
    }

    @Test func aRecordedSendNowChordSurvivesAReload() {
        let defaults = ScratchDefaults.make(suiteName: "ShortcutBindingsTests-\(UUID().uuidString)")!
        let chord = MenuShortcut("j", modifiers: [.command, .shift])
        AppSettings(defaults: defaults).shortcutBindings.assign(chord, to: .sendNow)

        #expect(AppSettings(defaults: defaults).shortcutBindings[.sendNow] == chord)
        #expect(AppSettings(defaults: ScratchDefaults.make(suiteName: "ShortcutBindingsTests-\(UUID().uuidString)")!).shortcutBindings[.sendNow] == nil)
    }

    @Test func assigningOverridesOnlyThatAction() {
        var bindings = ShortcutBindings()
        let chord = MenuShortcut("j", modifiers: [.option])
        bindings.assign(chord, to: .nextTab)

        #expect(bindings[.nextTab] == chord)
        #expect(bindings.isCustomized(.nextTab))
        #expect(bindings[.previousTab] == ShortcutAction.previousTab.defaultShortcut)
    }

    @Test func assigningAChordAnotherActionHoldsUnbindsThatAction() {
        var bindings = ShortcutBindings()
        bindings.assign(ShortcutAction.nextTask.defaultShortcut!, to: .nextTab)

        #expect(bindings[.nextTab] == ShortcutAction.nextTask.defaultShortcut)
        #expect(bindings[.nextTask] == nil)
        #expect(bindings.all.count == ShortcutBindings().all.count - 1)
    }

    @Test func resettingRestoresTheDefault() {
        var bindings = ShortcutBindings()
        bindings.assign(MenuShortcut("j", modifiers: [.option]), to: .nextTab)
        bindings.reset(.nextTab)

        #expect(bindings[.nextTab] == ShortcutAction.nextTab.defaultShortcut)
        #expect(!bindings.isCustomized(.nextTab))
    }

    @Test func resetAllClearsEveryOverride() {
        var bindings = ShortcutBindings()
        bindings.assign(MenuShortcut("j", modifiers: [.option]), to: .nextTab)
        bindings.assign(MenuShortcut("k", modifiers: [.option]), to: .previousTab)
        bindings.resetAll()

        #expect(bindings == ShortcutBindings())
    }

    @Test func bindingsRoundTripThroughJSONIncludingUnboundActions() throws {
        var bindings = ShortcutBindings()
        bindings.assign(MenuShortcut("j", modifiers: [.option]), to: .nextTab)
        bindings.assign(ShortcutAction.nextTask.defaultShortcut!, to: .previousTab)

        let decoded = try JSONDecoder().decode(
            ShortcutBindings.self,
            from: JSONEncoder().encode(bindings)
        )
        #expect(decoded == bindings)
        #expect(decoded[.nextTask] == nil)
    }

    @Test func conflictNamesTheActionAlreadyHoldingAChord() {
        let bindings = ShortcutBindings()
        #expect(bindings.conflict(for: ShortcutAction.nextTab.defaultShortcut!, excluding: .nextTask) == .nextTab)
        #expect(bindings.conflict(for: MenuShortcut("j", modifiers: [.option]), excluding: .nextTab) == nil)
    }

    /// Option chords have to be claimable, or a binding the user set from the
    /// settings editor would never fire while a terminal holds focus.
    @Test func optionAndCommandChordsAreClaimableAndOthersAreNot() {
        #expect(MenuShortcut("j", modifiers: [.option]).isClaimable)
        #expect(MenuShortcut("j", modifiers: [.option, .shift]).isClaimable)
        #expect(MenuShortcut("]", modifiers: [.command, .shift]).isClaimable)
        #expect(!MenuShortcut("j", modifiers: [.control]).isClaimable)
        #expect(!MenuShortcut("j", modifiers: []).isClaimable)
    }

    @Test func aBoundOptionChordMatchesItsEvent() {
        let shortcut = MenuShortcut("j", modifiers: [.option, .shift])
        #expect(shortcut.matches(characters: "j", flags: [.option, .shift]))
        #expect(!shortcut.matches(characters: "j", flags: [.option]))
        // Caps lock must not stop an otherwise identical chord matching.
        #expect(shortcut.matches(characters: "j", flags: [.option, .shift, .capsLock]))
    }

    @Test func displayNameUsesTheStandardModifierOrder() {
        #expect(MenuShortcut("j", modifiers: [.option, .shift]).displayName == "⌥⇧J")
        #expect(MenuShortcut("]", modifiers: [.command, .shift]).displayName == "⇧⌘]")
    }

    @Test func settingsPersistBindingsAcrossReload() {
        let defaults = ScratchDefaults.make(suiteName: "ShortcutBindingsTests-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults)
        let chord = MenuShortcut("j", modifiers: [.option])
        settings.shortcutBindings.assign(chord, to: .nextTab)

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.shortcutBindings[.nextTab] == chord)
        #expect(reloaded.shortcutBindings[.previousTask] == ShortcutAction.previousTask.defaultShortcut)
    }

    @Test func settingsDefaultToNoOverrides() {
        let defaults = ScratchDefaults.make(suiteName: "ShortcutBindingsTests-\(UUID().uuidString)")!
        #expect(AppSettings(defaults: defaults).shortcutBindings == ShortcutBindings())
    }

    @Test func fullDiskAccessPromptFlagDefaultsOffAndPersists() {
        let defaults = ScratchDefaults.make(suiteName: "ShortcutBindingsTests-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults)
        #expect(!settings.hasPromptedForFullDiskAccess)

        settings.hasPromptedForFullDiskAccess = true
        #expect(AppSettings(defaults: defaults).hasPromptedForFullDiskAccess)
    }

    @Test func displayNameParsesBackToTheSameChord() {
        let chords = [
            MenuShortcut("j"),
            MenuShortcut("j", modifiers: [.option]),
            MenuShortcut("j", modifiers: [.option, .shift]),
            MenuShortcut("]", modifiers: [.command, .shift]),
            MenuShortcut("a", modifiers: [.control, .option, .shift, .command]),
        ]
        for chord in chords {
            #expect(MenuShortcut(displayName: chord.displayName) == chord)
        }
    }

    @Test func displayNameParsingRejectsMalformedText() {
        #expect(MenuShortcut(displayName: "") == nil)
        #expect(MenuShortcut(displayName: "⌘") == nil)
        #expect(MenuShortcut(displayName: "⌘JK") == nil)
    }
}
