import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Plume

/// Home starts in read mode, composing switches it to write, and the mode
/// lives on Home's composer tab so it survives Home leaving the screen.
/// Printable text typed on Home starts writing; command chords, navigation
/// keys, spaces and chords the menu binds do not. Esc and a Delete at the field's start leave the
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

    @Test func showSetsTheMode() {
        let model = HomeModeModel()
        model.show(.write)
        #expect(model.mode == .write)
        model.show(.read)
        #expect(model.mode == .read)
    }

    // MARK: Type to write

    private func starts(
        _ characters: String?, ignoring: String? = nil,
        _ modifiers: NSEvent.ModifierFlags = [], shortcuts: [MenuShortcut] = []
    ) -> Bool {
        HomeTypeToWrite.startsWriting(
            characters: characters, charactersIgnoringModifiers: ignoring ?? characters,
            modifiers: modifiers, shortcuts: shortcuts
        )
    }

    @Test(arguments: ["a", "Z", "1", "/", "@", "é", "™"])
    func printableTextStartsWriting(_ characters: String) {
        #expect(starts(characters))
        #expect(starts(characters, .shift))
    }

    @Test func optionTypedTextStartsWriting() {
        #expect(starts("™", ignoring: "2", .option))
    }

    /// ⌥E reports no characters until the next key composes the accent.
    @Test func anOptionDeadKeyStartsWriting() {
        #expect(starts("", ignoring: "e", .option))
        #expect(!starts("", ignoring: "e", []))
    }

    @Test func aChordTheMenuBindsDoesNot() {
        let newTerminalTask = MenuShortcut("t", modifiers: .option)
        #expect(!starts("†", ignoring: "t", .option, shortcuts: [newTerminalTask]))
        #expect(starts("†", ignoring: "t", .option))
    }

    @Test func commandAndControlChordsDoNot() {
        #expect(!starts("n", .command))
        #expect(!starts("a", .control))
    }

    @Test(arguments: [" ", "\r", "\t", "\u{1B}", "\u{7F}", "\u{F700}", "\u{F72C}", ""])
    func whitespaceControlAndNavigationKeysDoNot(_ characters: String) {
        #expect(!starts(characters))
    }

    @Test func functionFlaggedKeysDoNot() {
        #expect(!starts("a", .function))
        #expect(!starts(nil))
    }

    @Test func onlyTextAndSpacesFallBackIntoTheDraft() {
        #expect(HomeTypeToWrite.draftText(characters: "a", modifiers: []) == "a")
        #expect(HomeTypeToWrite.draftText(characters: " ", modifiers: []) == " ")
        for key in ["\u{1B}", "\r", "\t", "\u{7F}", "\u{F700}", ""] {
            #expect(HomeTypeToWrite.draftText(characters: key, modifiers: []) == nil)
        }
        #expect(HomeTypeToWrite.draftText(characters: nil, modifiers: []) == nil)
    }

    // MARK: Leaving the composer

    @Test func plainEscapeExits() {
        #expect(ComposerExitKeys.escapeExits(modifiers: [], hasMarkedText: false))
        for modifier: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            #expect(!ComposerExitKeys.escapeExits(modifiers: modifier, hasMarkedText: false))
        }
    }

    @Test func escapeWhileComposingTextStays() {
        #expect(!ComposerExitKeys.escapeExits(modifiers: [], hasMarkedText: true))
    }

    @Test func deleteExitsOnlyFromAnEmptySelectionAtTheStart() {
        let start = NSRange(location: 0, length: 0)
        #expect(ComposerExitKeys.deleteExits(selection: start, hasMarkedText: false, modifiers: []))
        #expect(!ComposerExitKeys.deleteExits(selection: NSRange(location: 1, length: 0), hasMarkedText: false, modifiers: []))
        #expect(!ComposerExitKeys.deleteExits(selection: NSRange(location: 0, length: 3), hasMarkedText: false, modifiers: []))
        #expect(!ComposerExitKeys.deleteExits(selection: start, hasMarkedText: true, modifiers: []))
        #expect(!ComposerExitKeys.deleteExits(selection: start, hasMarkedText: false, modifiers: .option))
    }

    @Test func aHeldDeleteThatEmptiesTheFieldStays() {
        let start = NSRange(location: 0, length: 0)
        #expect(!ComposerExitKeys.deleteExits(selection: start, hasMarkedText: false, modifiers: [], isRepeat: true))
    }

    // MARK: Pill

    @Test func pillPreviewsTheDraftsFirstLineWithText() {
        #expect(HomeComposePill.preview(of: "") == nil)
        #expect(HomeComposePill.preview(of: "  \n\n") == nil)
        #expect(HomeComposePill.preview(of: "Fix the build\nthen ship") == "Fix the build")
        #expect(HomeComposePill.preview(of: "\n  Second line  \n") == "Second line")
    }

    @Test func pillCountsTheImagesOfADraftWithNoText() {
        #expect(HomeComposePill.preview(of: "", imageCount: 1) == "1 image")
        #expect(HomeComposePill.preview(of: " ", imageCount: 3) == "3 images")
        #expect(HomeComposePill.preview(of: "Look", imageCount: 2) == "Look")
    }
}
