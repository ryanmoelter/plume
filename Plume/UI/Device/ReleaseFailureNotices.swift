import SwiftUI

/// Reservations the tab left behind that may still be billed, one card each.
struct ReleaseFailureNotices: View, ThemedView {
    @Environment(\.theme) var theme
    let session: DeviceSession

    var body: some View {
        VStack(spacing: Spacing.xs) {
            ForEach(session.releaseFailures) { failure in
                ReleaseFailureNotice(
                    failure: failure,
                    retry: { session.retryRelease(failure) },
                    dismiss: { session.dismissReleaseFailure(failure) }
                )
                .transition(.opacity)
            }
        }
        .padding(session.releaseFailures.isEmpty ? 0 : Spacing.xs)
        .animation(.easeInOut(duration: 0.25), value: session.releaseFailures.map(\.id))
        .plumeTheme(bodySize: CGFloat(AppSettings.defaultChatFontSize), setsAmbientFont: false)
    }
}

private struct ReleaseFailureNotice: View, ThemedView {
    @Environment(\.theme) var theme
    let failure: ReleaseFailure
    let retry: () -> Void
    let dismiss: () -> Void

    private let shape = RoundedRectangle(cornerRadius: CornerRadius.large)

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            ReleaseWarningIcon()
            Text(failure.message)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(failure.reservation.releaseFailure ?? "")
                .plumeID(AccessibilityID.deviceReleaseFailureNotice, label: failure.name, value: failure.message)
            Button(failure.isEnding ? "Ending…" : "Try Again", action: retry)
                .controlSize(.small)
                .plumeID(
                    AccessibilityID.deviceReleaseFailureRetryButton,
                    label: failure.name,
                    value: failure.isEnding ? "ending" : nil,
                    invoke: retry
                )
                .disabled(failure.isEnding)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
            .plumeID(AccessibilityID.deviceReleaseFailureDismissButton, label: failure.name, invoke: dismiss)
        }
        .font(typography.caption.font)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .background(Color(colors.backgroundRGB), in: shape)
        .overlay { shape.strokeBorder(colors.divider) }
    }
}

struct ReleaseWarningIcon: View, ThemedView {
    @Environment(\.theme) var theme

    var body: some View {
        Image(systemName: "exclamationmark.triangle")
            .foregroundStyle(colors.danger)
            .accessibilityHidden(true)
    }
}
