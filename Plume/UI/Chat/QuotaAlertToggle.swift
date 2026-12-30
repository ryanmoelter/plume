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
        VStack(alignment: .leading, spacing: Spacing.xxxs) {
            Toggle("Alert this agent", isOn: Binding(get: { isOn }, set: { coordinator.setWatching($0, tab) }))
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .help("Plume messages this agent as quota runs low, so it can wrap up. This can start a turn.")
                .plumeID(
                    AccessibilityID.quotaAlertToggle,
                    value: isOn ? "on" : "off",
                    invoke: { coordinator.setWatching(!isOn, tab) }
                )
            // Two lines of one width either way, so the popover keeps its size as it toggles.
            Text(caption)
                .lineLimit(2, reservesSpace: true)
                .foregroundStyle(colors.foreground.opacity(colors.emphasis[.secondary]))
                .contentTransition(.opacity)
                .animation(QuotaTransition.animation, value: caption)
                .frame(width: Self.captionWidth, alignment: .leading)
                .plumeID(AccessibilityID.quotaAlertCaption, value: caption)
        }
        .font(typography.caption.font)
    }

    private var caption: String {
        Self.caption(
            watch: coordinator.watches[tab.id],
            windows: coordinator.windows(for: tab),
            creditsAreOn: coordinator.creditsAreOn(for: tab)
        )
    }

    /// What fits two lines at `captionWidth`.
    private static let maxCaptionLength = 66

    /// Off, names the levels and `windows` a watch would cover. On, names the
    /// level each window reaches next, by window only when they differ.
    static func caption(watch: QuotaWatch?, windows: [QuotaWatch.Window] = [], creditsAreOn: Bool) -> String {
        guard let watch else { return offCaption(windows: windows, creditsAreOn: creditsAreOn) }
        let label = labels(for: Array(watch.windows.values))
        let end = "Ends when \(watch.endWindow.map { label($0.window) } ?? "the shortest window") resets."
        // Without credits, a watch at 100% alone has nothing else to name.
        let creditsCount = creditsAreOn || !watch.thresholds.contains { $0 < 100 }
        let windows = watch.windows
            .sorted { ($0.value.length ?? .infinity, $0.key) < ($1.value.length ?? .infinity, $1.key) }
            .map { (label: label($0.value), next: levels(watch.ahead(in: $0.key), creditsAreOn: creditsCount).first) }
        let ahead = windows.compactMap { window in window.next.map { (label: window.label, level: $0) } }
        let levelsAhead = windows.isEmpty
            ? levels(watch.thresholds, creditsAreOn: creditsCount).prefix(1).map { $0 }
            : ahead.map(\.level).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        guard let lowest = levelsAhead.min() else { return "No alerts left. \(end)" }
        let next = watch.isQuiet ? "Next, quietly:" : "Next:"
        guard levelsAhead.count > 1 || ahead.count < windows.count else { return "\(next) \(lowest)% used. \(end)" }
        let named = levelsAhead.map { level in
            "\(ahead.filter { $0.level == level }.map(\.label).formatted(.list(type: .and))) at \(level)%"
        }.joined(separator: ", ")
        let caption = "\(next) \(named). \(end)"
        if caption.count <= maxCaptionLength { return caption }
        if levelsAhead.count == 1 { return "\(next) \(lowest)% used. \(end)" }
        return "\(watch.isQuiet ? "Quiet alerts vary" : "Next level varies") by window, from \(lowest)%. \(end)"
    }

    private static func offCaption(windows: [QuotaWatch.Window], creditsAreOn: Bool) -> String {
        let levels = levels(QuotaWatch.defaultThresholds, creditsAreOn: creditsAreOn)
            .map { "\($0)%" }.formatted(.list(type: .and))
        guard !windows.isEmpty else { return "Alerts at \(levels) used." }
        let names = windows.sorted { ($0.length ?? .infinity) < ($1.length ?? .infinity) }.map(labels(for: windows))
        let caption = "Alerts for \(names.formatted(.list(type: .and))) at \(levels) used."
        return caption.count <= maxCaptionLength ? caption : "Alerts for every window at \(levels) used."
    }

    /// Names a window without its group when every window shares that group.
    private static func labels(for windows: [QuotaWatch.Window]) -> (QuotaWatch.Window) -> String {
        guard let group = windows.first?.group, !group.isEmpty, windows.allSatisfy({ $0.group == group }) else {
            return { $0.label }
        }
        return { window in
            window.label.hasPrefix(group + " ") ? String(window.label.dropFirst(group.count + 1)) : window.label
        }
    }

    private static func levels(_ thresholds: [Int], creditsAreOn: Bool) -> [Int] {
        thresholds.filter { $0 < 100 || creditsAreOn }
    }
}
