import AppKit
import Observation

/// Home either reads the agents or writes a new task.
nonisolated enum HomeMode: String {
    /// The agent sections, with a slim field that opens the composer.
    case read
    /// The full composer, with the agent sections hidden.
    case write
}

/// Outlives `HomeView`, so Home returns in the mode it was left in.
@Observable @MainActor
final class HomeModeModel {
    private(set) var mode: HomeMode = .read

    func show(_ mode: HomeMode) {
        guard self.mode != mode else { return }
        self.mode = mode
    }
}

/// Which key presses on Home start writing a task, so the key lands in the
/// composer rather than in whatever has focus.
nonisolated enum HomeTypeToWrite {
    /// Text a person types, never a command chord, a navigation key, a bare
    /// space or a chord the menu bar binds. Option is allowed, since it types
    /// characters on a Mac, and so is an Option dead key, which reports no
    /// characters until the next key composes with it.
    @MainActor
    static func startsWriting(
        characters: String?,
        charactersIgnoringModifiers: String?,
        modifiers: NSEvent.ModifierFlags,
        shortcuts: [MenuShortcut] = PlumeShortcuts.all
    ) -> Bool {
        guard !TerminalShortcutMonitor.isClaimed(
            shortcuts: shortcuts, characters: charactersIgnoringModifiers, flags: modifiers
        ) else { return false }
        if characters == "", modifiers.contains(.option), modifiers.isDisjoint(with: [.command, .control]) {
            return true
        }
        return isPrintable(characters, modifiers: modifiers)
    }

    /// Printable characters other than whitespace.
    static func isPrintable(_ characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.isDisjoint(with: [.command, .control, .function]),
              let characters, !characters.isEmpty
        else { return false }
        return characters.unicodeScalars.allSatisfy { scalar in
            !scalar.properties.isWhitespace
                && !CharacterSet.controlCharacters.contains(scalar)
                && !isFunctionKey(scalar)
        }
    }

    /// What a buffered key adds to the draft when it cannot be replayed into
    /// the composer: printable text and spaces, never a control key.
    static func draftText(characters: String?, modifiers: NSEvent.ModifierFlags) -> String? {
        guard let characters else { return nil }
        if characters == " ", modifiers.isDisjoint(with: [.command, .control]) { return characters }
        return isPrintable(characters, modifiers: modifiers) ? characters : nil
    }

    /// AppKit reports the arrows, Home, End and the F-keys as characters in
    /// this private-use range.
    private static func isFunctionKey(_ scalar: Unicode.Scalar) -> Bool {
        (0xF700...0xF8FF).contains(scalar.value)
    }
}

/// The keys that leave Home's composer for the read view. An open
/// autocomplete menu takes Esc before this is asked.
nonisolated enum ComposerExitKeys {
    /// Esc while text is being composed cancels the composition instead.
    static func escapeExits(modifiers: NSEvent.ModifierFlags, hasMarkedText: Bool) -> Bool {
        !hasMarkedText && modifiers.isDisjoint(with: [.command, .option, .control, .shift])
    }

    /// A fresh Delete with the caret at the very start, where it has nothing
    /// to delete. A held Delete that has just emptied the field stays.
    static func deleteExits(
        selection: NSRange, hasMarkedText: Bool, modifiers: NSEvent.ModifierFlags, isRepeat: Bool = false
    ) -> Bool {
        !isRepeat && !hasMarkedText
            && selection.location == 0 && selection.length == 0
            && modifiers.isDisjoint(with: [.command, .option, .control])
    }
}
