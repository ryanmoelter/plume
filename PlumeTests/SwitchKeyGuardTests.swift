import AppKit
import Testing

@testable import Plume

/// During a task switch the guard drops plain typing, with or without Shift,
/// Option or Control, and lets ⌘ keys through.
struct SwitchKeyGuardTests {
    @Test func dropsPlainTypingAndPassesCommandKeys() {
        #expect(SwitchKeyGuard.drops(modifiers: []))
        #expect(SwitchKeyGuard.drops(modifiers: [.shift, .option, .control]))
        #expect(!SwitchKeyGuard.drops(modifiers: .command))
        #expect(!SwitchKeyGuard.drops(modifiers: [.command, .shift]))
    }
}
