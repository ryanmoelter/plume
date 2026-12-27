import Foundation

/// Which screen each foldable last showed and where Plume last moved its hinge, keyed by UDID and
/// shared by every stream and fold, since a foldable whose screens are both dark or both lit doesn't
/// tell which one is in use, and nothing reads the hinge. A state recorded under another boot is dropped.
///
/// It also runs one fold of a simulator at a time: two at once would interleave their hinge angles.
nonisolated final class SimulatorFoldMemory: @unchecked Sendable {
    static let shared = SimulatorFoldMemory()

    private final class Entry: @unchecked Sendable {
        let turn = NSLock()
        var shown: (isFolded: Bool, boot: Date)?
        var hinge: (degrees: Double, boot: Date)?
        var isSwinging = false
        var observers: [UUID: @Sendable (Bool) -> Void] = [:]
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    private func withEntry<T>(_ udid: String, _ body: (Entry) -> T) -> T {
        lock.withLock {
            let key = udid.uppercased()
            let entry = entries[key] ?? Entry()
            entries[key] = entry
            return body(entry)
        }
    }

    /// Nil when nothing showed it since `boot`, or that can't be told.
    func isFolded(udid: String, boot: Date?) -> Bool? {
        withEntry(udid) { entry in entry.shown.flatMap { $0.boot == boot ? $0.isFolded : nil } }
    }

    /// A screen that changed outside `whileSwinging` was folded by something other than Plume, so the
    /// hinge is no longer where Plume left it.
    func record(_ isFolded: Bool, udid: String, boot: Date?) {
        guard let boot else { return }
        withEntry(udid) { entry in
            if let shown = entry.shown, shown.boot == boot, shown.isFolded != isFolded, !entry.isSwinging { entry.hinge = nil }
            entry.shown = (isFolded, boot)
        }
    }

    /// The last angle the guest took from Plume since `boot`, nil once something else folded it.
    func hinge(udid: String, boot: Date?) -> Double? {
        withEntry(udid) { entry in entry.hinge.flatMap { $0.boot == boot ? $0.degrees : nil } }
    }

    func recordHinge(_ degrees: Double, udid: String, boot: Date?) {
        guard let boot else { return }
        withEntry(udid) { $0.hinge = (degrees, boot) }
    }

    /// Blocks until no other fold of this simulator runs.
    func oneFoldAtATime<T>(udid: String, _ fold: () throws -> T) rethrows -> T {
        try withEntry(udid, \.turn).withLock(fold)
    }

    /// Tells the observers that the hinge swings while `swing` runs.
    func whileSwinging<T>(udid: String, _ swing: () throws -> T) rethrows -> T {
        notify(udid, isSwinging: true)
        defer { notify(udid, isSwinging: false) }
        return try swing()
    }

    /// Calls `onChange` on the folding thread until the observation is released.
    func observeSwings(udid: String, _ onChange: @escaping @Sendable (_ isSwinging: Bool) -> Void) -> SimulatorSwingObservation {
        let id = UUID()
        withEntry(udid) { $0.observers[id] = onChange }
        return SimulatorSwingObservation { [weak self] in self?.withEntry(udid) { $0.observers[id] = nil } }
    }

    private func notify(_ udid: String, isSwinging: Bool) {
        let observers = withEntry(udid) { entry in
            entry.isSwinging = isSwinging
            return Array(entry.observers.values)
        }
        for observer in observers { observer(isSwinging) }
    }
}

nonisolated final class SimulatorSwingObservation: Sendable {
    private let end: @Sendable () -> Void

    fileprivate init(end: @escaping @Sendable () -> Void) { self.end = end }

    deinit { end() }
}
