import SwiftUI

/// Whether this chat's agent is told as its quota is used up: the same watch
/// `plume quota watch` starts, with the default settings.
struct QuotaAlertToggle: View, ThemedView {
    @Environment(\.theme) var theme

    let tab: TaskTab
    var coordinator: QuotaWatchCoordinator = .shared

    static let captionWidth: CGFloat = 220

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
                .frame(maxWidth: Self.captionWidth, alignment: .leading)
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

    /// What fits two lines at `captionWidth`.
    private static let maxCaptionLength = 66

    /// Names the level each window reaches next, by window only when they
    /// differ.
    static func caption(watch: QuotaWatch?, creditsAreOn: Bool) -> String {
        guard let watch else {
            let levels = levels(QuotaWatch.defaultThresholds, creditsAreOn: creditsAreOn).map { "\($0)%" }
            return "Alerts at \(levels.formatted(.list(type: .and))) used."
        }
        let end = "Ends when \(watch.endWindow?.window.label ?? "the shortest window") resets."
        // Without credits, a watch at 100% alone has nothing else to name.
        let creditsCount = creditsAreOn || !watch.thresholds.contains { $0 < 100 }
        let windows = watch.windows
            .sorted { ($0.value.length ?? .infinity, $0.key) < ($1.value.length ?? .infinity, $1.key) }
            .map { (label: $0.value.label, next: levels(watch.ahead(in: $0.key), creditsAreOn: creditsCount).first) }
        let ahead = windows.compactMap { window in window.next.map { (label: window.label, level: $0) } }
        let levelsAhead = windows.isEmpty
            ? levels(watch.thresholds, creditsAreOn: creditsCount).prefix(1).map { $0 }
            : Set(ahead.map(\.level)).sorted()
        guard let lowest = levelsAhead.first, let highest = levelsAhead.last else { return "No alerts left. \(end)" }
        let next = watch.isQuiet ? "Next, quietly:" : "Next:"
        guard lowest != highest || ahead.count < windows.count else { return "\(next) \(lowest)% used. \(end)" }
        let named = levelsAhead.reversed().map { level in
            "\(level)% of \(ahead.filter { $0.level == level }.map(\.label).formatted(.list(type: .and)))"
        }.joined(separator: ", ")
        let caption = "\(next) \(named). \(end)"
        if caption.count <= maxCaptionLength { return caption }
        return "\(next) \(lowest == highest ? "\(lowest)%" : "\(lowest) to \(highest)%") used. \(end)"
    }

    private static func levels(_ thresholds: [Int], creditsAreOn: Bool) -> [Int] {
        thresholds.filter { $0 < 100 || creditsAreOn }
    }
}
