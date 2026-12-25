import Observation
import Synchronization

/// Returns once `condition` holds, checking it again each time observable
/// state it read changes, so it never races a clock under a loaded run. A
/// condition that reads no observable state is never checked again. A
/// cancelled wait, such as one a time limit ended, returns at once.
@MainActor
func waitForObservedCondition(_ condition: () -> Bool) async {
    while !condition(), !Task.isCancelled {
        await waitForCallback { resume in
            withObservationTracking { _ = condition() } onChange: { resume() }
        }
    }
}

/// Returns once the closure handed to `install` is called, or at once when
/// the task is cancelled.
@MainActor
func waitForCallback(_ install: (@escaping @Sendable () -> Void) -> Void) async {
    let wait = OneShotWait()
    await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            wait.waiting(continuation)
            install { wait.resume() }
        }
    } onCancel: {
        wait.resume()
    }
}

private nonisolated final class OneShotWait: Sendable {
    private let state = Mutex<(continuation: CheckedContinuation<Void, Never>?, resumed: Bool)>((nil, false))

    func waiting(_ continuation: CheckedContinuation<Void, Never>) {
        let resumeNow = state.withLock { state in
            if state.resumed { return true }
            state.continuation = continuation
            return false
        }
        if resumeNow { continuation.resume() }
    }

    func resume() {
        let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.continuation = nil }
            state.resumed = true
            return state.continuation
        }
        continuation?.resume()
    }
}
