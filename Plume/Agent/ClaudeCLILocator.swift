import Foundation

/// Whether `claude` is reachable from the login shell the agent transports
/// actually launch through.
///
/// A GUI-launched app inherits none of the user's shell PATH, so asking
/// `ProcessInfo` or probing the app's own PATH answers a different question
/// than the one that matters. The probe runs the same `$SHELL -lic` wrapper
/// `LoginShellCommand` builds for the real launch.
nonisolated enum ClaudeCLILocator {
    /// Cached because this is read on the launch path and each miss costs a
    /// full login shell — profile sourcing included. A user who installs the
    /// CLI mid-session gets a correct answer after `invalidate()`, which the
    /// failure UI's retry calls.
    private static let cache = Cache()

    static func isAvailable(commandName: String = "claude", refresh: Bool = false) -> Bool {
        if !refresh, let cached = cache.value(for: commandName) { return cached }
        guard let found = probe(commandName: commandName) else {
            // A probe failure says nothing about whether the actual launch will work.
            return cache.value(for: commandName) ?? true
        }
        cache.set(found, for: commandName)
        return found
    }

    static func invalidate() {
        cache.clear()
    }

    /// `command -v` rather than `which`: it is a shell builtin, so it answers
    /// for aliases and functions too, and needs no binary on the bare PATH
    /// the probe starts from.
    private static func probe(commandName: String) -> Bool? {
        let lookup = "command -v \(shellQuoted(commandName))"
        let command = TestHost.isRunning ? lookup : LoginShellCommand.wrap(lookup)
        guard let result = try? ChildProcess.run(
            executable: "/bin/sh",
            arguments: ["-c", "\(command) >/dev/null 2>&1"],
            environment: TestHost.isRunning ? ["PATH": "/dev/null"] : nil,
            timeout: .seconds(15)
        ), !result.timedOut, result.status >= 0 else { return nil }
        return result.status == 0
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: Bool] = [:]

        func value(for command: String) -> Bool? { lock.withLock { stored[command] } }
        func set(_ value: Bool, for command: String) { lock.withLock { stored[command] = value } }
        func clear() { lock.withLock { stored.removeAll() } }
    }
}
