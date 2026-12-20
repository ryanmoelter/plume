import SwiftUI

/// The row folding a live turn's run of work between its text. A click
/// shows or hides the run's rows below it.
///
/// The newest group, while nothing the turn shows follows it, is also the
/// turn's working indicator: collapsed, it names what the turn is doing,
/// paced like the toggle row was, with the ellipsis and the turn's clock.
/// Once text follows it, it wipes to a summary of the run.
struct ChatTurnGroupRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.workStartedAt) private var workStartedAt

    let group: ChatTurnCollapse.Group
    let onToggle: (() -> Void)?

    var body: some View {
        TimelineView(ChatActivityPacerSchedule(pacer: group.activity == nil ? nil : group.pacer)) { context in
            row(showing: Self.displayedActivity(of: group, at: context.date), at: context.date)
        }
    }

    private func row(showing activity: ChatTurnCollapse.Activity?, at now: Date) -> some View {
        let live = group.isExpanded ? nil : activity
        return Button {
            onToggle?()
        } label: {
            HStack(spacing: 4) {
                ChatActivityCaption(
                    glyph: ChatTurnToggleRow.glyph(for: live),
                    caption: caption(for: live),
                    wipeKey: group.id,
                    clockStart: live != nil && live != .waitingForYou ? group.startedAt ?? workStartedAt : nil,
                    verbSeed: workStartedAt ?? group.startedAt,
                    reservesGlyph: true
                )
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .font(typography.caption.font)
                    .emphasis(.subtle)
                    .rotationEffect(.degrees(group.isExpanded ? 90 : 0))
                    .animation(.easeOut(duration: 0.2), value: group.isExpanded)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(group.isExpanded ? "Hide these steps" : "Show these steps")
        .plumeID(
            AccessibilityID.chatTurnGroup,
            label: group.id,
            value: Self.controlValue(of: group, at: now),
            invoke: onToggle
        )
        .disabled(onToggle == nil)
        .listItemPadding(vertical: false)
    }

    static func displayedActivity(of group: ChatTurnCollapse.Group, at now: Date) -> ChatTurnCollapse.Activity? {
        guard let activity = group.activity else { return nil }
        return group.pacer?.displayed(at: now) ?? activity
    }

    /// `collapsed: Read 3 files, ran 2 commands`, or, on the newest group,
    /// `collapsed, live: Run the unit tests`, with ` | latest: <activity>`
    /// while the paced label is catching up.
    static func controlValue(of group: ChatTurnCollapse.Group, at now: Date = Date()) -> String {
        let state = group.isExpanded ? "expanded" : "collapsed"
        guard let latest = group.activity else { return "\(state): \(group.label)" }
        let shown = displayedActivity(of: group, at: now) ?? latest
        let value = "\(state), live: \(shown.controlDescription)"
        return shown == latest ? value : "\(value) | latest: \(latest.controlDescription)"
    }

    private func caption(for activity: ChatTurnCollapse.Activity?) -> ChatActivityCaption.Caption {
        guard let activity else { return .fixed(group.label) }
        if let label = activity.toolLabel { return .fixed(label) }
        switch activity {
        case .waitingForYou: return .fixed("Waiting for you")
        case .working, .tool, .describedTool: return .verb
        }
    }
}
