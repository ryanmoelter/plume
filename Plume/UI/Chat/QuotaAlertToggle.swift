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
        guard let watch else {
            return "Sends it a message at \(list(levels(QuotaWatch.defaultThresholds, creditsAreOn: creditsAreOn)))% used."
        }
        let end = watch.endWindow.map { "the \($0.window.label) window" } ?? "the shortest window"
        // Without credits, a watch at 100% alone has nothing else to name.
        let creditsCount = creditsAreOn || !watch.thresholds.contains { $0 < 100 }
        let ahead = watch.windows
            .sorted { ($0.value.length ?? .infinity, $0.key) < ($1.value.length ?? .infinity, $1.key) }
            .map { (label: $0.value.label, levels: levels(watch.ahead(in: $0.key), creditsAreOn: creditsCount)) }
        let quietly = watch.isQuiet ? ", without waking it" : ""
        guard let first = ahead.first else {
            return "At \(list(levels(watch.thresholds, creditsAreOn: creditsCount)))% used\(quietly), until \(end) resets."
        }
        if first.levels.isEmpty, ahead.allSatisfy(\.levels.isEmpty) { return "No levels left before \(end) resets." }
        if ahead.allSatisfy({ $0.levels == first.levels }) {
            return "At \(list(first.levels))% used\(quietly), until \(end) resets."
        }
        var windowsByLevels: [(levels: [Int], labels: [String])] = []
        for window in ahead where !window.levels.isEmpty {
            if let index = windowsByLevels.firstIndex(where: { $0.levels == window.levels }) {
                windowsByLevels[index].labels.append(window.label)
            } else {
                windowsByLevels.append((window.levels, [window.label]))
            }
        }
        let named = windowsByLevels.map { "\(list($0.levels))% of \($0.labels.formatted(.list(type: .and)))" }
        return "At \(named.formatted(.list(type: .or)))\(quietly), until \(end) resets."
    }

    private static func levels(_ thresholds: [Int], creditsAreOn: Bool) -> [Int] {
        thresholds.filter { $0 < 100 || creditsAreOn }
    }

    private static func list(_ levels: [Int]) -> String { levels.map(String.init).formatted(.list(type: .and)) }
}
