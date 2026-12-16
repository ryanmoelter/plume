import Foundation

/// Throwaway `UserDefaults` suites for tests. `removePersistentDomain` leaves
/// an empty `~/Library/Preferences/<suite>.plist` behind, so each suite's file
/// is deleted too. cfprefsd can write that file again after a removal, so every
/// suite is deleted a second time when the test process exits.
nonisolated enum ScratchDefaults {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: Set<String> = []
    nonisolated(unsafe) private static var sweepsAtExit = false

    static func make(suiteName: String) -> UserDefaults? {
        let defaults = UserDefaults(suiteName: suiteName)
        lock.lock()
        defer { lock.unlock() }
        known.insert(suiteName)
        if !sweepsAtExit {
            sweepsAtExit = true
            atexit { ScratchDefaults.removeAll() }
        }
        return defaults
    }

    static func remove(_ suiteName: String) {
        let defaults = UserDefaults(suiteName: suiteName)
        defaults?.removePersistentDomain(forName: suiteName)
        defaults?.synchronize()
        try? FileManager.default.removeItem(at: plistURL(for: suiteName))
    }

    static func plistURL(for suiteName: String) -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appending(path: "Library/Preferences/\(suiteName).plist")
    }

    /// Backstop for suites no test removed; whether the domain call stops the rewrite is unmeasured.
    static func removeAll() {
        lock.lock()
        let suites = known
        lock.unlock()
        for suite in suites { try? FileManager.default.removeItem(at: plistURL(for: suite)) }
    }
}
