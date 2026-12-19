import SwiftUI

/// The row opening a turn. A click folds or unfolds the turn's work, which
/// sits in the rows below it rather than inside this one.
///
/// While the turn works, the row says what it is doing, paced by the
/// toggle's `ChatActivityPacer` so a burst of calls stays readable.
/// Collapsed, it also draws the ellipsis and the clock, standing in for the
/// working indicator the list then leaves out. Expanded, that indicator is
/// back at the tail, so the row drops both and two clocks never disagree.
struct ChatTurnToggleRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.workStartedAt) private var workStartedAt

    let toggle: ChatTurnCollapse.Toggle
    let key: String
    let onToggle: (() -> Void)?

    var body: some View {
        TimelineView(ChatActivityPacerSchedule(pacer: toggle.activity == nil ? nil : toggle.pacer)) { context in
            row(showing: Self.displayedActivity(of: toggle, at: context.date), at: context.date)
        }
    }

    private func row(showing activity: ChatTurnCollapse.Activity?, at now: Date) -> some View {
        let showsProgress = activity != nil && !toggle.isExpanded
        return Button {
            onToggle?()
        } label: {
            HStack(spacing: 4) {
                ChatActivityCaption(
                    glyph: showsProgress ? Self.glyph(for: activity) : .none,
                    caption: caption(for: activity),
                    wipeKey: key,
                    clockStart: showsProgress && activity != .waitingForYou
                        ? toggle.startedAt ?? workStartedAt
                        : nil,
                    verbSeed: workStartedAt ?? toggle.startedAt,
                    trailing: summaryTrailer(for: activity)
                )
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .font(typography.caption.font)
                    .emphasis(.secondary)
                    .rotationEffect(.degrees(toggle.isExpanded ? 90 : 0))
                    .animation(.easeOut(duration: 0.2), value: toggle.isExpanded)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(toggle.isExpanded ? "Hide this turn's work" : "Show this turn's work")
        .plumeID(
            AccessibilityID.chatTurnToggle,
            label: key,
            value: Self.controlValue(of: toggle, at: now),
            invoke: onToggle
        )
        .disabled(onToggle == nil)
        .listItemPadding(vertical: false)
    }

    static func displayedActivity(of toggle: ChatTurnCollapse.Toggle, at now: Date) -> ChatTurnCollapse.Activity? {
        guard let activity = toggle.activity else { return nil }
        return toggle.pacer?.displayed(at: now) ?? activity
    }

    /// `collapsed: Worked for 1m 34s`, or `collapsed, live: Bash: npm test`
    /// while the turn works, naming the activity on screen. While the label
    /// is still catching up, ` | latest: <activity>` names the newest one.
    /// A summary the row shows adds `, summary: <text>`.
    static func controlValue(of toggle: ChatTurnCollapse.Toggle, at now: Date = Date()) -> String {
        let state = toggle.isExpanded ? "expanded" : "collapsed"
        let summary = summaryControlSuffix(of: toggle)
        guard let latest = toggle.activity else {
            return "\(state): \(ChatTurnCollapse.label(duration: toggle.duration))\(summary)"
        }
        let shown = displayedActivity(of: toggle, at: now) ?? latest
        let value = "\(state), live: \(shown.controlDescription)"
        return (shown == latest ? value : "\(value) | latest: \(latest.controlDescription)") + summary
    }

    private static func summaryControlSuffix(of toggle: ChatTurnCollapse.Toggle) -> String {
        switch toggle.summary {
        case .oneLine(let text): ", summary: \(text)"
        case .bullets(let bullets) where !toggle.isExpanded: ", summary: \(bullets.joined(separator: "; "))"
        case .bullets, nil: ""
        }
    }

    /// The duration after a one-line summary, which takes "Worked"'s place.
    private func summaryTrailer(for activity: ChatTurnCollapse.Activity?) -> String? {
        guard activity == nil, toggle.summary?.oneLine != nil, let duration = toggle.duration else { return nil }
        return "· \(ChatTurnCollapse.formatted(duration))"
    }

    private static func glyph(for activity: ChatTurnCollapse.Activity?) -> ChatActivityCaption.Glyph {
        switch activity {
        case .waitingForYou, nil: .none
        case .tool, .describedTool, .working: .ellipsis
        }
    }

    private func caption(for activity: ChatTurnCollapse.Activity?) -> ChatActivityCaption.Caption {
        guard let activity else {
            return .fixed(toggle.summary?.oneLine ?? ChatTurnCollapse.label(duration: toggle.duration))
        }
        if let label = activity.toolLabel { return .fixed(label) }
        switch activity {
        case .waitingForYou: return .fixed("Waiting for you")
        case .working, .tool, .describedTool: return .verb
        }
    }
}

/// Ticks only when the paced label changes on its own.
struct ChatActivityPacerSchedule: TimelineSchedule {
    var pacer: ChatActivityPacer?

    func entries(from startDate: Date, mode: Mode) -> AnyIterator<Date> {
        var next: Date? = startDate
        return AnyIterator {
            guard let entry = next else { return nil }
            next = pacer?.nextChange(after: entry).map { max($0, entry.addingTimeInterval(0.01)) }
            return entry
        }
    }
}

/// A subagent row's schedule: the pacer's changes, plus the elapsed label's
/// own while the subagent works.
struct SubagentRowSchedule: TimelineSchedule {
    var pacer: ChatActivityPacer?
    var elapsedSince: Date?

    func entries(from startDate: Date, mode: Mode) -> AnyIterator<Date> {
        var next: Date? = startDate
        return AnyIterator {
            guard let entry = next else { return nil }
            let candidates = [
                pacer?.nextChange(after: entry),
                elapsedSince.map { ElapsedTime.nextLabelChange(since: $0, after: entry) },
            ].compactMap { $0 }
            next = candidates.min().map { max($0, entry.addingTimeInterval(0.01)) }
            return entry
        }
    }
}
