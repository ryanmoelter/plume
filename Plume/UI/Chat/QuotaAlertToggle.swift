import SwiftUI

/// Whether this chat's agent is told as its quota is used up: the same watch
/// `plume quota watch` starts, with the default settings.
struct QuotaAlertToggle: View, ThemedView {
    @Environment(\.theme) var theme

    let tab: TaskTab
    var coordinator: QuotaWatchCoordinator = .shared

    private var isOn: Bool { coordinator.isWatching(tab) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle("Alert this agent", isOn: Binding(get: { isOn }, set: { coordinator.setWatching($0, tab) }))
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .plumeID(
                    AccessibilityID.quotaAlertToggle,
                    value: isOn ? "on" : "off",
                    invoke: { coordinator.setWatching(!isOn, tab) }
                )
            // Two lines either way, so the popover keeps its size as it toggles.
            Text(caption)
                .lineLimit(2, reservesSpace: true)
                .foregroundStyle(colors.foreground.opacity(colors.emphasis[.secondary]))
                .contentTransition(.opacity)
                .animation(QuotaTransition.animation, value: caption)
                .frame(maxWidth: 220, alignment: .leading)
                .plumeID(AccessibilityID.quotaAlertCaption, value: caption)
        }
        .font(typography.caption.font)
    }

    private var caption: String {
        Self.caption(
            watch: coordinator.watches[tab.id],
            creditsAreOn: coordinator.creditsAreOn(for: tab)
        )
    }

    static func caption(watch: QuotaWatch?, creditsAreOn: Bool) -> String {
        let thresholds = (watch?.thresholds ?? QuotaWatch.defaultThresholds).filter { $0 < 100 || creditsAreOn }
        let levels = thresholds.isEmpty ? "100" : thresholds.map(String.init).formatted(.list(type: .and))
        guard let watch else { return "Sends it a message at \(levels)% used." }
        let end = watch.endWindow.map { "the \($0.window.label) window" } ?? "the shortest window"
        let quietly = watch.isQuiet ? ", without waking it" : ""
        return "At \(levels)% used\(quietly), until \(end) resets."
    }
}
