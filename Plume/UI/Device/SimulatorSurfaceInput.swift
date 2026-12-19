import AppKit

/// Which key path a device takes: scrcpy key events for an Android phone, the emulator's own key
/// events, or HID keyboard usages for a simulator.
nonisolated enum DeviceKeyRoute: Equatable {
    case android
    case emulator
    case simulator

    init(isPhysical: Bool, isSimulator: Bool) {
        self = isSimulator ? .simulator : isPhysical ? .android : .emulator
    }
}

/// Turns Mac key events into simulator key usages, remembering which keys the simulator holds so
/// focus leaving can lift them. ⌘ stays on the Mac: its chords run Plume's menus.
nonisolated struct SimulatorPressedKeys {
    private static let commandKeyCodes: Set<UInt16> = [0x36, 0x37]
    private static let capsLockKeyCode: UInt16 = 0x39
    private static let modifierKeyCodes: Set<UInt16> = [0x38, 0x3C, 0x3B, 0x3E, 0x3A, 0x3D, capsLockKeyCode]

    private var held: [UInt16: UInt32] = [:]

    func holds(keyCode: UInt16) -> Bool { held[keyCode] != nil }

    /// Nil when the event isn't the simulator's to take.
    mutating func inputs(type: KeyEventType, keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, isRepeat: Bool) -> [DeviceInput]? {
        guard !Self.commandKeyCodes.contains(keyCode), let usage = SimulatorKeyboardUsage.usage(forMacKeyCode: keyCode) else { return nil }
        switch type {
        case .keyDown:
            // The guest repeats a held key itself.
            if isRepeat { return holds(keyCode: keyCode) ? [] : nil }
            guard !modifierFlags.contains(.command), !Self.modifierKeyCodes.contains(keyCode) else { return nil }
            held[keyCode] = usage
            return [.simulatorKey(usage: usage, phase: .down)]
        case .keyUp:
            guard held.removeValue(forKey: keyCode) != nil else { return nil }
            return [.simulatorKey(usage: usage, phase: .up)]
        case .flagsChanged:
            guard Self.modifierKeyCodes.contains(keyCode) else { return nil }
            // AppKit reports only Caps Lock's new state, so the guest follows the Mac's rather than toggling blind.
            if keyCode == Self.capsLockKeyCode { return [Self.capsLockSync(modifierFlags: modifierFlags)] }
            // The flags say which side is down, so a release after `releaseAll` never reads as a press.
            guard let key = AndroidModifierKey(macKeyCode: keyCode) else { return nil }
            let isDown = AndroidModifierKey.held(in: modifierFlags).contains(key)
            guard isDown != holds(keyCode: keyCode) else { return [] }
            if isDown {
                held[keyCode] = usage
                return [.simulatorKey(usage: usage, phase: .down)]
            }
            held[keyCode] = nil
            return [.simulatorKey(usage: usage, phase: .up)]
        }
    }

    /// Brings the guest's Caps Lock to the Mac's, which may have changed while another view had focus.
    static func capsLockSync(modifierFlags: NSEvent.ModifierFlags) -> DeviceInput {
        .simulatorCapsLock(on: modifierFlags.contains(.capsLock))
    }

    mutating func releaseAll() -> [DeviceInput] {
        defer { held = [:] }
        return held.values.sorted().map { .simulatorKey(usage: $0, phase: .up) }
    }
}

/// A trackpad scroll as a one-finger drag, the way iOS scrolls. The finger goes down only once the
/// fingers move, so a resting two-finger touch never taps. Momentum is left to the guest, which
/// flings from the drag's own speed; a mouse wheel's notches have no gesture to follow. A gesture
/// that begins outside the device image never touches down, since a finger landing on the clamped
/// edge would start an iOS edge gesture.
nonisolated struct SimulatorScrollDrag {
    struct Step: Equatable {
        var phase: DeviceTouchPhase
        /// In the view's flipped coordinates.
        var point: CGPoint
    }

    private var start: CGPoint?
    private var current: CGPoint?
    private var isDown = false

    mutating func handle(
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        location: CGPoint,
        deltaX: CGFloat,
        deltaY: CGFloat,
        isInsideImage: (CGPoint) -> Bool = { _ in true }
    ) -> [Step] {
        guard momentumPhase.isEmpty else { return [] }
        if phase.contains(.began) {
            let admitted = isInsideImage(location)
            start = admitted ? location : nil
            current = admitted ? location : nil
            isDown = false
        }
        if phase.contains(.began) || phase.contains(.changed) {
            guard let start, var current, deltaX != 0 || deltaY != 0 else { return [] }
            current.x += deltaX
            current.y += deltaY
            self.current = current
            if isDown { return [Step(phase: .move, point: current)] }
            isDown = true
            return [Step(phase: .down, point: start), Step(phase: .move, point: current)]
        }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            return reset()
        }
        return []
    }

    /// Lifts a finger still down, as when focus leaves mid-scroll.
    mutating func reset() -> [Step] {
        defer {
            start = nil
            current = nil
            isDown = false
        }
        guard isDown, let current else { return [] }
        return [Step(phase: .up, point: current)]
    }
}
