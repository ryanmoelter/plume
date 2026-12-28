import SwiftUI

/// The row folding a turn's work, or a run of it between the turn's
/// text (`ChatTurnCollapse.RowLabel`). A click folds or unfolds what sits in
/// the rows below it rather than inside this one.
///
/// While live, it says what the turn is doing, paced by its
/// `ChatActivityPacer` so a burst of calls stays readable. Collapsed, it
/// also draws the ellipsis and a clock from its start, standing in for the
/// working indicator the list then leaves out. Expanded, that indicator is
/// back at the tail, so the row drops both and two clocks never disagree.
/// Settled, it reads "Worked for 8s", or the turn summary's one line.
struct ChatTurnRow<Label: ChatTurnCollapse.RowLabel>: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.workStartedAt) private var workStartedAt

    let label: Label
    /// The row's key, which labels it for the control server and keys its
    /// caption's wipe.
    let key: String
    let controlID: String
    let help: (show: String, hide: String)
    let onToggle: (() -> Void)?
    /// What the row this one took over from read (`caption(of:)`).
    var wipesFrom: String? = nil

    var body: some View {
        TimelineView(ChatActivityPacerSchedule(pacer: label.activity == nil ? nil : label.pacer)) { context in
            row(showing: Self.displayedActivity(of: label, at: context.date), at: context.date)
        }
    }

    private func row(showing activity: ChatTurnCollapse.Activity?, at now: Date) -> some View {
        let showsProgress = activity != nil && !label.isExpanded
        return Button {
            onToggle?()
        } label: {
            HStack(spacing: Spacing.xxs) {
                ChatActivityCaption(
                    glyph: showsProgress ? Self.glyph(for: activity) : .none,
                    caption: caption(for: activity),
                    wipeKey: key,
                    clockStart: showsProgress && activity != .waitingForYou
                        ? label.startedAt ?? workStartedAt
                        : nil,
                    verbSeed: workStartedAt ?? label.startedAt,
                    trailing: summaryTrailer(for: activity),
                    wipesFrom: wipesFrom
                )
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .font(typography.caption.font)
                    .emphasis(.secondary)
                    .rotationEffect(.degrees(label.isExpanded ? 90 : 0))
                    .animation(.easeOut(duration: 0.2), value: label.isExpanded)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(label.isExpanded ? help.hide : help.show)
        .plumeID(controlID, label: key, value: Self.controlValue(of: label, at: now), invoke: onToggle)
        .disabled(onToggle == nil)
        .listItemPadding(vertical: false)
    }

    /// The words a row shows at `now`, for a row taking over from it to
    /// wipe from. Nil while it shows the working verb, which rotates.
    static func caption(of label: Label, at now: Date = Date()) -> String? {
        guard let activity = displayedActivity(of: label, at: now) else {
            return label.summary?.oneLine ?? ChatTurnCollapse.label(duration: label.duration)
        }
        return activity == .waitingForYou ? "Waiting for you" : activity.toolLabel
    }

    static func displayedActivity(of label: Label, at now: Date) -> ChatTurnCollapse.Activity? {
        guard let activity = label.activity else { return nil }
        return label.pacer?.displayed(at: now) ?? activity
    }

    /// `collapsed: Worked for 1m 34s`, or `collapsed, live: Bash: npm test · 3s`
    /// while the turn works, naming the activity on screen and the clock
    /// beside it. While the label is still catching up, ` | latest: <activity>`
    /// names the newest one. A summary the row shows adds `, summary: <text>`.
    static func controlValue(of label: Label, at now: Date = Date()) -> String {
        let state = label.isExpanded ? "expanded" : "collapsed"
        let summary = summaryControlSuffix(of: label)
        guard let latest = label.activity else {
            return "\(state): \(ChatTurnCollapse.label(duration: label.duration))\(summary)"
        }
        let shown = displayedActivity(of: label, at: now) ?? latest
        let clock = label.isExpanded || shown == .waitingForYou
            ? nil
            : label.startedAt.map { " · \(ChatTurnCollapse.formatted(max(0, now.timeIntervalSince($0))))" }
        let value = "\(state), live: \(shown.controlDescription)\(clock ?? "")"
        return (shown == latest ? value : "\(value) | latest: \(latest.controlDescription)") + summary
    }

    private static func summaryControlSuffix(of label: Label) -> String {
        switch label.summary {
        case .oneLine(let text): ", summary: \(text)"
        case .bullets(let bullets) where !label.isExpanded: ", summary: \(bullets.joined(separator: "; "))"
        case .bullets, nil: ""
        }
    }

    /// The duration after a one-line summary, which takes "Worked"'s place.
    private func summaryTrailer(for activity: ChatTurnCollapse.Activity?) -> String? {
        guard activity == nil, label.summary?.oneLine != nil, let duration = label.duration else { return nil }
        return "· \(ChatTurnCollapse.formatted(duration))"
    }

    static func glyph(for activity: ChatTurnCollapse.Activity?) -> ChatActivityCaption.Glyph {
        switch activity {
        case .waitingForYou, nil: .none
        case .tool, .describedTool, .working: .ellipsis
        }
    }

    private func caption(for activity: ChatTurnCollapse.Activity?) -> ChatActivityCaption.Caption {
        guard let activity else {
            return .fixed(label.summary?.oneLine ?? ChatTurnCollapse.label(duration: label.duration))
        }
        if let toolLabel = activity.toolLabel { return .fixed(toolLabel) }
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
        FiniteTimeline.entries(from: startDate) { entry in
            pacer?.nextChange(after: entry).map { max($0, entry.addingTimeInterval(0.01)) }
        }
    }
}

/// Entries for a schedule that runs out. SwiftUI never draws a schedule's
/// last future entry: it ends the timeline once the entry after it comes
/// back nil. So a `distantFuture` entry follows the last real one.
enum FiniteTimeline {
    static func entries(from start: Date, next: @escaping (Date) -> Date?) -> AnyIterator<Date> {
        var upcoming: Date? = start
        return AnyIterator {
            guard let entry = upcoming else { return nil }
            upcoming = entry == .distantFuture ? nil : next(entry) ?? .distantFuture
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
        FiniteTimeline.entries(from: startDate) { entry in
            let candidates = [
                pacer?.nextChange(after: entry),
                elapsedSince.map { ElapsedTime.nextLabelChange(since: $0, after: entry) },
            ].compactMap { $0 }
            return candidates.min().map { max($0, entry.addingTimeInterval(0.01)) }
        }
    }
}
