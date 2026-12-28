import Foundation

nonisolated struct SimulatorKeyEvent: Equatable, Sendable {
    let usage: UInt32
    let phase: SimulatorKeyPhase
}

nonisolated struct SimulatorKeyStroke: Equatable, Sendable {
    /// USB HID keyboard page (0x07) usage.
    let usage: UInt32
    let shift: Bool
}

/// Maps Mac keys and typed characters to the HID usages the simulator's keyboard takes, for a US
/// layout. The guest applies its own layout to the usage, as with a real USB keyboard.
nonisolated enum SimulatorKeyboardUsage {
    static let leftShift: UInt32 = 0xE1
    static let capsLock: UInt32 = 0x39
    private static let letters: ClosedRange<UInt32> = 0x04...0x1D
    /// The longest paste typed, so touches and buttons queued behind one wait seconds, not minutes.
    static let pasteLimit = 4_096

    /// `keyCode` is an `NSEvent.keyCode` (a Carbon `kVK_` virtual key code).
    static func usage(forMacKeyCode keyCode: UInt16) -> UInt32? {
        macKeyCodes[keyCode]
    }

    static func keyStroke(for character: Character) -> SimulatorKeyStroke? {
        if let usage = unshifted[character] { return SimulatorKeyStroke(usage: usage, shift: false) }
        if let usage = shifted[character] { return SimulatorKeyStroke(usage: usage, shift: true) }
        return nil
    }

    /// Whether Caps Lock makes `usage` a capital that needs Shift, with `held` already down. Control
    /// and Option make something else of a letter, which Shift would change and a real Caps Lock doesn't.
    static func capsLockShifts(_ usage: UInt32, held: Set<UInt32>) -> Bool {
        letters.contains(usage) && held.isDisjoint(with: [0xE0, 0xE4, leftShift, 0xE5, 0xE2, 0xE6])
    }

    /// The keys that type the first `limit` characters of `text`, skipping those without a US key.
    static func keyEvents(typing text: String, limit: Int = pasteLimit) -> [SimulatorKeyEvent] {
        var events: [SimulatorKeyEvent] = []
        for stroke in text.prefix(limit).compactMap(keyStroke(for:)) {
            if stroke.shift { events.append(SimulatorKeyEvent(usage: leftShift, phase: .down)) }
            events.append(SimulatorKeyEvent(usage: stroke.usage, phase: .down))
            events.append(SimulatorKeyEvent(usage: stroke.usage, phase: .up))
            if stroke.shift { events.append(SimulatorKeyEvent(usage: leftShift, phase: .up)) }
        }
        return events
    }

    private static let unshifted: [Character: UInt32] = {
        var map: [Character: UInt32] = [
            // "\r\n" is one Character, so a CRLF line break needs its own entry.
            "\n": 0x28, "\r": 0x28, "\r\n": 0x28, "\t": 0x2B, " ": 0x2C,
            "-": 0x2D, "=": 0x2E, "[": 0x2F, "]": 0x30, "\\": 0x31,
            ";": 0x33, "'": 0x34, "`": 0x35, ",": 0x36, ".": 0x37, "/": 0x38,
        ]
        for (offset, letter) in "abcdefghijklmnopqrstuvwxyz".enumerated() { map[letter] = 0x04 + UInt32(offset) }
        for (offset, digit) in "1234567890".enumerated() { map[digit] = 0x1E + UInt32(offset) }
        return map
    }()

    private static let shifted: [Character: UInt32] = {
        var map: [Character: UInt32] = [
            "_": 0x2D, "+": 0x2E, "{": 0x2F, "}": 0x30, "|": 0x31,
            ":": 0x33, "\"": 0x34, "~": 0x35, "<": 0x36, ">": 0x37, "?": 0x38,
        ]
        for (offset, letter) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ".enumerated() { map[letter] = 0x04 + UInt32(offset) }
        for (offset, symbol) in "!@#$%^&*()".enumerated() { map[symbol] = 0x1E + UInt32(offset) }
        return map
    }()

    private static let macKeyCodes: [UInt16: UInt32] = [
        // Letters
        0x00: 0x04, 0x0B: 0x05, 0x08: 0x06, 0x02: 0x07, 0x0E: 0x08, 0x03: 0x09, 0x05: 0x0A,
        0x04: 0x0B, 0x22: 0x0C, 0x26: 0x0D, 0x28: 0x0E, 0x25: 0x0F, 0x2E: 0x10, 0x2D: 0x11,
        0x1F: 0x12, 0x23: 0x13, 0x0C: 0x14, 0x0F: 0x15, 0x01: 0x16, 0x11: 0x17, 0x20: 0x18,
        0x09: 0x19, 0x0D: 0x1A, 0x07: 0x1B, 0x10: 0x1C, 0x06: 0x1D,
        // Digits 1–9, 0
        0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x17: 0x22, 0x16: 0x23, 0x1A: 0x24,
        0x1C: 0x25, 0x19: 0x26, 0x1D: 0x27,
        // Return, Escape, Delete, Tab, Space
        0x24: 0x28, 0x35: 0x29, 0x33: 0x2A, 0x30: 0x2B, 0x31: 0x2C,
        // - = [ ] \ ; ' ` , . /
        0x1B: 0x2D, 0x18: 0x2E, 0x21: 0x2F, 0x1E: 0x30, 0x2A: 0x31, 0x29: 0x33, 0x27: 0x34,
        0x32: 0x35, 0x2B: 0x36, 0x2F: 0x37, 0x2C: 0x38,
        // Caps Lock, F1–F12
        0x39: 0x39, 0x7A: 0x3A, 0x78: 0x3B, 0x63: 0x3C, 0x76: 0x3D, 0x60: 0x3E, 0x61: 0x3F,
        0x62: 0x40, 0x64: 0x41, 0x65: 0x42, 0x6D: 0x43, 0x67: 0x44, 0x6F: 0x45,
        // Home, Page Up, Forward Delete, End, Page Down, arrows
        0x73: 0x4A, 0x74: 0x4B, 0x75: 0x4C, 0x77: 0x4D, 0x79: 0x4E,
        0x7C: 0x4F, 0x7B: 0x50, 0x7D: 0x51, 0x7E: 0x52,
        // Keypad Clear, / * - + Enter, 1–9, 0, decimal point, =
        0x47: 0x53, 0x4B: 0x54, 0x43: 0x55, 0x4E: 0x56, 0x45: 0x57, 0x4C: 0x58,
        0x53: 0x59, 0x54: 0x5A, 0x55: 0x5B, 0x56: 0x5C, 0x57: 0x5D, 0x58: 0x5E, 0x59: 0x5F,
        0x5B: 0x60, 0x5C: 0x61, 0x52: 0x62, 0x41: 0x63, 0x51: 0x67,
        // The ISO key beside 1 (§), which HID calls Non-US \ and |
        0x0A: 0x64,
        // Control, Shift, Option, Command, then their right-hand keys
        0x3B: 0xE0, 0x38: 0xE1, 0x3A: 0xE2, 0x37: 0xE3,
        0x3E: 0xE4, 0x3C: 0xE5, 0x3D: 0xE6, 0x36: 0xE7,
    ]
}
