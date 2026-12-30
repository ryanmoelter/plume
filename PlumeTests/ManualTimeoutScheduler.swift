import Foundation
import Synchronization
import Testing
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
        var waiters: [(id: UUID, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    var scheduledCount: Int { state.withLock { $0.nextID } }
    var pendingCount: Int { state.withLock { $0.pending.count } }

    func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let (id, ready) = state.withLock { state in
            defer { state.nextID += 1 }
            state.pending[state.nextID] = Pending(deadline: state.now + delay, action: action)
            let count = state.pending.count
            let ready = state.waiters.filter { $0.count <= count }.map(\.continuation)
            state.waiters.removeAll { $0.count <= count }
            return (state.nextID, ready)
        }
        ready.forEach { $0.resume() }
        return { [self] in _ = state.withLock { $0.pending.removeValue(forKey: id) } }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now += duration
            let now = state.now
            let due = state.pending.filter { $0.value.deadline <= now }
            for id in due.keys { state.pending.removeValue(forKey: id) }
            return due.sorted { $0.value.deadline < $1.value.deadline }.map(\.value.action)
        }
        due.forEach { $0() }
    }

    /// Returns once at least `count` timeouts are pending, or the task is
    /// cancelled.
    func waitUntilScheduled(_ count: Int = 1) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state in
                    guard state.pending.count < count, !Task.isCancelled else { return true }
                    state.waiters.append((id, count, continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0).continuation }
            }
            waiter?.resume()
        }
    }

    /// Waits for the code under test to schedule its timeout, then advances past it.
    func advanceOnceScheduled(by duration: Duration) async throws {
        await waitUntilScheduled()
        advance(by: duration)
    }

    /// Stands in for `Task.sleep`. Cancelling the task drops the timeout at once.
    func sleep(for duration: Duration) async throws {
        let (fired, continuation) = AsyncStream.makeStream(of: Void.self)
        let cancel = schedule(after: duration) { continuation.finish() }
        await withTaskCancellationHandler {
            for await _ in fired {}
        } onCancel: {
            cancel()
        }
        try Task.checkCancellation()
    }
}

extension Trait where Self == TimeLimitTrait {
    /// Ends a test whose awaited event never comes. Only a hang reaches it:
    /// a test waits on events and `ManualTimeoutScheduler`, never on the wall
    /// clock, so a loaded run only makes it slower. It is long because a full
    /// run can hold the main actor or the cooperative pool for over a minute.
    static var hangGuard: Self { .timeLimit(.minutes(5)) }
}
