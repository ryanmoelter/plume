import SwiftUI

/// Why a redo did not happen, floated above the composer until dismissed.
///
/// Most refusals are timing rather than breakage — `turn_running` and
/// `prompt_pending` both mean "not right now" — so this says what to do and
/// waits, rather than disappearing on a timer the user may not be looking at.
///
/// Sits beside `RemoteControlToast` and shares its chrome: both report a live
/// property of the session, which is not something that happened at a point in
/// the transcript and so is not a chat row.
struct RewindFailureToast: View {
    let tabID: UUID

    var body: some View {
        if let session = AgentSessionManager.shared.existingSession(for: tabID) as? HeadlessSession,
           let failure = session.rewindFailure {
            FailureToast(text: failure, dismiss: session.dismissRewindFailure)
                .plumeID(AccessibilityID.rewindFailureToast, value: failure)
        }
    }
}

/// Why a refresh, or a folder change applied now, left the running session
/// in place.
struct RestartRefusalToast: View {
    let tabID: UUID

    var body: some View {
        let existing = AgentSessionManager.shared.existingSession(for: tabID)
        if let session = existing as? HeadlessSession,
           let refusal = session.restartRefusal {
            FailureToast(text: refusal.message, dismiss: session.dismissRestartRefusal)
                .plumeID(AccessibilityID.restartRefusalToast, value: refusal.message)
        } else if let session = existing as? AntigravitySession,
                  let refusal = session.restartRefusal {
            FailureToast(text: refusal.message, dismiss: session.dismissRestartRefusal)
                .plumeID(AccessibilityID.restartRefusalToast, value: refusal.message)
        }
    }
}
