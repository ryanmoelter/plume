import Foundation

/// Which screen each foldable last showed, keyed by UDID and shared by every stream, since a
/// foldable whose screens are both dark or both lit doesn't tell which one is in use. A state recorded
/// under another boot is dropped.
nonisolated final class SimulatorFoldMemory: @unchecked Sendable {
    static let shared = SimulatorFoldMemory()

    private final class Entry: @unchecked Sendable {
        var shown: (isFolded: Bool, boot: Date)?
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
}
