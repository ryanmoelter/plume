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

    func record(_ isFolded: Bool, udid: String, boot: Date?) {
        guard let boot else { return }
        withEntry(udid) { $0.shown = (isFolded, boot) }
    }

    /// The last angle the guest took from Plume since `boot`.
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
}
