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
        if let session = AgentSessionManager.shared.existingSession(for: tabID) as? HeadlessSession,
           let refusal = session.restartRefusal {
            FailureToast(text: refusal.message, dismiss: session.dismissRestartRefusal)
                .plumeID(AccessibilityID.restartRefusalToast, value: refusal.message)
        }
    }
}

/// Callers name it with `plumeID` and the text as the value, since the text is
/// SwiftUI's own and a driver cannot read it as AppKit text.
private struct FailureToast: View, ThemedView {
    @Environment(\.theme) var theme

    let text: String
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .imageScale(.small)
                Text(text)
                    .lineLimit(2)
            }
            .font(typography.caption.font)
            .foregroundStyle(colors.danger)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glassEffect(Glass.regular.tint(colors.surfaceTint), in: .capsule)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .help("Dismiss")
        .transition(.opacity)
    }
}
