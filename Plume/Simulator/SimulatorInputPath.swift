/// How input reaches a guest.
nonisolated enum SimulatorInputPath: Sendable {
    /// Indigo HID messages, the way Simulator.app sends them.
    case indigo
    /// `dtuhidd`, the way Device Hub sends them.
    case guestDaemon
}

/// The path of each gesture in progress. The guest can switch paths at any time, and a gesture ends
/// on the one it began on.
nonisolated struct SimulatorGesturePaths {
    private var touch: SimulatorInputPath?
    private var keys: [UInt32: SimulatorInputPath] = [:]

    var heldKeys: Set<UInt32> { Set(keys.keys) }

    mutating func path(for phase: SimulatorTouchPhase, current: () -> SimulatorInputPath) -> SimulatorInputPath {
        let path = phase == .down ? current() : touch ?? current()
        touch = phase == .up ? nil : path
        return path
    }

    mutating func path(forKey usage: UInt32, _ phase: SimulatorKeyPhase, current: () -> SimulatorInputPath) -> SimulatorInputPath {
        let path = phase == .down ? current() : keys[usage] ?? current()
        keys[usage] = phase == .up ? nil : path
        return path
    }
}

nonisolated extension SimulatorDevice {
    private static let guestDaemonActiveNotification = "com.apple.coredevice.dtuhidd.active"

    /// The path the guest listens on. It goes by the same state: while that is 1, it disconnects the
    /// services Indigo touches, keys and buttons go through, even once `dtuhidd` has exited.
    var inputPath: SimulatorInputPath {
        notificationState(Self.guestDaemonActiveNotification) == 1 ? .guestDaemon : .indigo
    }
}
