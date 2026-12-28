import Foundation

/// The Caps Lock state Plume assumes each simulator's guest has, keyed by UDID and shared by every
/// HID client, since the guest's state outlives a client and two tabs can show one simulator.
/// A key can only toggle it, never read it, so it starts off, as a fresh boot does. A boot turns
/// it off, so a state recorded under another boot is dropped.
///
/// Each simulator's state has its own lock, held across a whole toggle or Indigo paste so two clients
/// never interleave them. A paste through `dtuhidd` leaves Caps Lock alone and may wait for the guest,
/// so it takes no lock.
nonisolated final class SimulatorGuestCapsLock: @unchecked Sendable {
    static let shared = SimulatorGuestCapsLock()

    private final class Entry {
        // Recursive: a send inside a held toggle can find the device gone, which resets it.
        let lock = NSRecursiveLock()
        var isOn = false
        var boot: Date?
        var resets = 0
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    private func entry(for udid: String) -> Entry {
        lock.withLock {
            let key = udid.uppercased()
            if let entry = entries[key] { return entry }
            let entry = Entry()
            entries[key] = entry
            return entry
        }
    }

    /// `boot` identifies the guest's current boot, nil when it can't be read.
    func withState<T>(udid: String, boot: Date?, _ body: (inout Bool) throws -> T) rethrows -> T {
        let entry = entry(for: udid)
        entry.lock.lock()
        defer { entry.lock.unlock() }
        if let boot, boot != entry.boot {
            if entry.boot != nil { entry.isOn = false }
            entry.boot = boot
        }
        var isOn = entry.isOn
        let resets = entry.resets
        defer { if entry.resets == resets { entry.isOn = isOn } }
        return try body(&isOn)
    }

    /// For a guest seen shut down or about to boot, which leaves its Caps Lock off. A reset from
    /// inside `withState` wins over whatever that body writes.
    func reset(udid: String) {
        let entry = entry(for: udid)
        entry.lock.withLock {
            entry.isOn = false
            entry.resets += 1
        }
    }
}
