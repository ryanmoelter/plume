import Foundation
import Testing
@testable import Plume

/// 600 polls is about 30 seconds of a responsive test host. A stall uses up
/// only one, and a regression fails its test long before the hang guard.
private let pollLimit = 600
private let pollInterval = Duration.milliseconds(50)

/// The process ID a shell's `echo` wrote to `file`, or nil until the whole
/// line is there.
func processID(in file: URL) -> pid_t? {
    guard let text = try? String(contentsOf: file, encoding: .utf8), text.hasSuffix("\n") else { return nil }
    return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// Whether the process went away. A killed one lingers as a zombie until its
/// parent or launchd reaps it, so this polls. It kills one that is still
/// running at the end, so a failed test leaves nothing behind, and never
/// signals one that went away, whose ID may already name another process.
func isGone(_ pid: pid_t) async -> Bool {
    for _ in 0..<pollLimit {
        if kill(pid, 0) == -1, errno == ESRCH { return true }
        try? await Task.sleep(for: pollInterval)
    }
    if kill(pid, 0) == -1, errno == ESRCH { return true }
    kill(pid, SIGKILL)
    return false
}

/// Runs `body`, which blocks and can't be cancelled, on its own thread. If it
/// hasn't returned after 600 polls, records `failure` and calls `end`, which
/// has to make it return.
func blockingRun<T: Sendable>(
    failure: Comment,
    end: @escaping @Sendable () -> Void,
    _ body: @escaping @Sendable () throws -> T
) async throws -> T {
    let giveUp = Task {
        for _ in 0..<pollLimit { try await Task.sleep(for: pollInterval) }
        Issue.record(failure)
        end()
    }
    defer { giveUp.cancel() }
    return try await BlockingWork.run(body)
}
