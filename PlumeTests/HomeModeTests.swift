import AppKit
import Foundation
import Testing
@testable import Plume

/// Home starts in read mode, composing switches it to write, and the mode
/// lives on Home's composer tab so it survives Home leaving the screen.
/// Printable text typed on Home starts writing; command chords, navigation
/// keys and spaces do not. Esc and a Delete at the field's start leave the
/// composer, but not with a modifier held or text being composed.
@MainActor
struct HomeModeTests {
    // MARK: Mode

    @Test func startsInRead() {
        #expect(HomeComposerTab(id: UUID()).mode.mode == .read)
    }

    @Test func composingSwitchesToWrite() {
        let home = HomeComposerTab(id: UUID())
        home.compose(from: nil)
        #expect(home.mode.mode == .write)
        #expect(home.model.focusRequests == 1)
    }

    @Test func showSetsTheModeAndToggledFlipsIt() {
        let model = HomeModeModel()
        model.show(.write)
        #expect(model.mode == .write)
        model.show(.read)
        #expect(model.mode == .read)
        #expect(HomeMode.read.toggled == .write)
        #expect(HomeMode.write.toggled == .read)
    }

    // MARK: Type to write

    @Test(arguments: ["a", "Z", "1", "/", "@", "é", "™"])
    func printableTextStartsWriting(_ characters: String) {
        #expect(HomeTypeToWrite.startsWriting(characters: characters, modifiers: []))
        #expect(HomeTypeToWrite.startsWriting(characters: characters, modifiers: .shift))
    }

    @Test func optionTypedTextStartsWriting() {
        #expect(HomeTypeToWrite.startsWriting(characters: "™", modifiers: .option))
    }

    @Test func commandAndControlChordsDoNot() {
        #expect(!HomeTypeToWrite.startsWriting(characters: "n", modifiers: .command))
        #expect(!HomeTypeToWrite.startsWriting(characters: "a", modifiers: .control))
    }

    @Test(arguments: [" ", "\r", "\t", "\u{1B}", "\u{7F}", "\u{F700}", "\u{F72C}", ""])
    func whitespaceControlAndNavigationKeysDoNot(_ characters: String) {
        #expect(!HomeTypeToWrite.startsWriting(characters: characters, modifiers: []))
    }

    @Test func functionFlaggedKeysDoNot() {
        #expect(!HomeTypeToWrite.startsWriting(characters: "a", modifiers: .function))
        #expect(!HomeTypeToWrite.startsWriting(characters: nil, modifiers: []))
    }

    // MARK: Leaving the composer

    @Test func plainEscapeExits() {
        #expect(ComposerExitKeys.escapeExits(modifiers: []))
        for modifier: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            #expect(!ComposerExitKeys.escapeExits(modifiers: modifier))
        }
    }

    @Test func deleteExitsOnlyFromAnEmptySelectionAtTheStart() {
        let start = NSRange(location: 0, length: 0)
        #expect(ComposerExitKeys.deleteExits(selection: start, hasMarkedText: false, modifiers: []))
        #expect(!ComposerExitKeys.deleteExits(selection: NSRange(location: 1, length: 0), hasMarkedText: false, modifiers: []))
        #expect(!ComposerExitKeys.deleteExits(selection: NSRange(location: 0, length: 3), hasMarkedText: false, modifiers: []))
        #expect(!ComposerExitKeys.deleteExits(selection: start, hasMarkedText: true, modifiers: []))
        #expect(!ComposerExitKeys.deleteExits(selection: start, hasMarkedText: false, modifiers: .option))
    }

    // MARK: Pill

    @Test func pillPreviewsTheDraftsFirstLineWithText() {
        #expect(HomeComposePill.preview(of: "") == nil)
        #expect(HomeComposePill.preview(of: "  \n\n") == nil)
        #expect(HomeComposePill.preview(of: "Fix the build\nthen ship") == "Fix the build")
        #expect(HomeComposePill.preview(of: "\n  Second line  \n") == "Second line")
    }
}
