import Synchronization
@testable import Plume

/// A timeout that fires only when a test calls `advance(by:)`, never because
/// the machine is slow.
nonisolated final class ManualTimeoutScheduler: TimeoutScheduler {
    private struct Pending {
        let deadline: Duration
        let action: @Sendable () -> Void
    }

    private struct State {
        var now = Duration.zero
        var nextID = 0
        var pending: [Int: Pending] = [:]
    }

    private let state = Mutex(State())

    var pendingCount: Int { state.withLock { $0.pending.count } }

    func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let id = state.withLock { state in
            defer { state.nextID += 1 }
            state.pending[state.nextID] = Pending(deadline: state.now + delay, action: action)
            return state.nextID
        }
        return { [self] in _ = state.withLock { $0.pending.removeValue(forKey: id) } }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now += duration
            let now = state.now
            let due = state.pending.filter { $0.value.deadline <= now }
            for id in due.keys { state.pending.removeValue(forKey: id) }
            return due.values.map(\.action)
        }
        due.forEach { $0() }
    }

    /// Waits for the code under test to schedule its timeout, then advances past it.
    func advanceOnceScheduled(by duration: Duration) async throws {
        while pendingCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        advance(by: duration)
    }
}
