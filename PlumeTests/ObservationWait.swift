import Observation

/// Returns once `condition` holds, checking it again each time observable
/// state it read changes, so it never races a clock under a loaded run. A
/// condition that reads no observable state is never checked again.
@MainActor
func waitForObservedCondition(_ condition: () -> Bool) async {
    while !condition() {
        await withCheckedContinuation { continuation in
            withObservationTracking { _ = condition() } onChange: { continuation.resume() }
        }
    }
}
