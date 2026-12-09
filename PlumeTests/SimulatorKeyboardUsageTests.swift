import Testing
@testable import Plume

struct SimulatorKeyboardUsageTests {
    @Test func lettersMapToTheKeyboardPageInOrder() {
        #expect(SimulatorKeyboardUsage.keyStroke(for: "a") == SimulatorKeyStroke(usage: 0x04, shift: false))
        #expect(SimulatorKeyboardUsage.keyStroke(for: "z") == SimulatorKeyStroke(usage: 0x1D, shift: false))
        #expect(SimulatorKeyboardUsage.keyStroke(for: "Q") == SimulatorKeyStroke(usage: 0x14, shift: true))
    }

    @Test func digitsPutZeroAfterNine() {
        #expect(SimulatorKeyboardUsage.keyStroke(for: "1")?.usage == 0x1E)
        #expect(SimulatorKeyboardUsage.keyStroke(for: "9")?.usage == 0x26)
        #expect(SimulatorKeyboardUsage.keyStroke(for: "0")?.usage == 0x27)
    }

    @Test func shiftedSymbolsShareTheirUnshiftedKey() {
        let pairs: [(Character, Character)] = [
            ("1", "!"), ("2", "@"), ("0", ")"), ("-", "_"), ("=", "+"), ("[", "{"), ("]", "}"),
            ("\\", "|"), (";", ":"), ("'", "\""), ("`", "~"), (",", "<"), (".", ">"), ("/", "?"),
        ]
        for (plain, shifted) in pairs {
            let plainStroke = SimulatorKeyboardUsage.keyStroke(for: plain)
            #expect(plainStroke?.shift == false)
            #expect(SimulatorKeyboardUsage.keyStroke(for: shifted) == plainStroke.map { SimulatorKeyStroke(usage: $0.usage, shift: true) })
        }
    }

    @Test func whitespaceMapsToItsKeys() {
        #expect(SimulatorKeyboardUsage.keyStroke(for: " ")?.usage == 0x2C)
        #expect(SimulatorKeyboardUsage.keyStroke(for: "\t")?.usage == 0x2B)
        #expect(SimulatorKeyboardUsage.keyStroke(for: "\n")?.usage == 0x28)
        #expect(SimulatorKeyboardUsage.keyStroke(for: "\r")?.usage == 0x28)
        #expect(SimulatorKeyboardUsage.keyStroke(for: "\r\n")?.usage == 0x28)
    }

    @Test func everyPrintableASCIICharacterHasAStroke() {
        let missing = (0x20...0x7E).compactMap(Unicode.Scalar.init).map(Character.init)
            .filter { SimulatorKeyboardUsage.keyStroke(for: $0) == nil }
        #expect(missing.isEmpty)
    }

    @Test func charactersOffTheUSLayoutHaveNone() {
        #expect(SimulatorKeyboardUsage.keyStroke(for: "é") == nil)
        #expect(SimulatorKeyboardUsage.keyStroke(for: "🙂") == nil)
    }

    /// Mac key codes are positional (`kVK_ANSI_*`), not alphabetical.
    @Test func macKeyCodesMapToTheSameKeys() {
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x00) == 0x04) // A
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x0B) == 0x05) // B
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x06) == 0x1D) // Z
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x1D) == 0x27) // 0
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x17) == 0x22) // 5
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x24) == 0x28) // Return
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x33) == 0x2A) // Delete
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x75) == 0x4C) // Forward Delete
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x35) == 0x29) // Escape
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x30) == 0x2B) // Tab
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x7B) == 0x50) // Left
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x7C) == 0x4F) // Right
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x7D) == 0x51) // Down
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x7E) == 0x52) // Up
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x38) == SimulatorKeyboardUsage.leftShift)
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x37) == 0xE3) // Command
        #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: 0x3F) == nil) // Fn
    }

    @Test func macLetterKeysAgreeWithTypedLetters() {
        let ansiLetterKeyCodes: [Character: UInt16] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08,
            "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "o": 0x1F,
            "u": 0x20, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "k": 0x28, "n": 0x2D, "m": 0x2E,
        ]
        for (letter, keyCode) in ansiLetterKeyCodes {
            #expect(SimulatorKeyboardUsage.usage(forMacKeyCode: keyCode) == SimulatorKeyboardUsage.keyStroke(for: letter)?.usage)
        }
    }
}
