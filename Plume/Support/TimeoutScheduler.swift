import Foundation
import Synchronization

/// Runs an action once a timeout passes, so a test can fire it on demand.
///
/// Code that blocks a thread while it waits takes this rather than a `Clock`:
/// a `Clock`'s sleep resumes on the cooperative pool, which that same blocking
/// can starve, so a stalled command would never time out.
nonisolated protocol TimeoutScheduler: Sendable {
    /// Returns a closure that cancels the action if it hasn't run yet.
    func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void
}

nonisolated struct DispatchTimeoutScheduler: TimeoutScheduler {
    func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let isCancelled = Mutex(false)
        let (seconds, attoseconds) = delay.components
        DispatchQueue.global().asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18) {
            if !isCancelled.withLock({ $0 }) { action() }
        }
        return { isCancelled.withLock { $0 = true } }
    }
}
