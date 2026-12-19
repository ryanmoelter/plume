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
    enum Clock: Sendable {
        /// Stops while the Mac sleeps, like `DispatchTime`.
        case uptime
        /// Follows the realtime clock, so it counts time the Mac spends
        /// asleep, and a manual clock change or an NTP step moves it too.
        case wall
    }

    var clock: Clock = .uptime
    var queue: DispatchQueue = .global()

    func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let isCancelled = Mutex(false)
        let (seconds, attoseconds) = delay.components
        let interval = Double(seconds) + Double(attoseconds) / 1e18
        let run: @Sendable () -> Void = {
            if !isCancelled.withLock({ $0 }) { action() }
        }
        switch clock {
        case .uptime: queue.asyncAfter(deadline: .now() + interval, execute: run)
        case .wall: queue.asyncAfter(wallDeadline: .now() + interval, execute: run)
        }
        return { isCancelled.withLock { $0 = true } }
    }
}
