import SwiftUI

struct StatusBadge: View {
    let status: TaskStatus
    /// When the current stretch of work began. An active badge counts up from
    /// it; every other status ignores it.
    var workStartedAt: Date?
    /// Replaces the status glyph with a dot. The elapsed time stays, since a
    /// task can be reading unread in one tab while still working in another.
    var isUnread = false
    /// Off when the caller already left out unread tabs whose own delegated
    /// work is still running, as a task row does for its other tabs' sake.
    var delegatedWorkHidesUnread = true
    /// Off when the caller places the elapsed time itself.
    var showsElapsed = true
    /// Centers the glyph in a column this wide, so badges of different sizes
    /// stacked in one column share a center.
    var glyphWidth: CGFloat?
    /// Shrinks the dots with the font, for a badge drawn smaller than the task's.
    var scalesDotWithFont = false
    /// Draws a glyph for the resting states too, for a row that names one
    /// session and would otherwise lead with a blank.
    var showsRestingGlyph = false
    /// Distinguishes the rows a list recycles, so a badge that now shows
    /// another session changes without a transition.
    var changeKey: AnyHashable?
    @Environment(\.colorScheme) private var colorScheme

    /// A blank badge draws no view at all, so it takes no room or spacing in
    /// its caller's stack. Changes between glyphs belong to `IconTransition`;
    /// this animates only the badge appearing and disappearing.
    var body: some View {
        let glyph = Self.glyph(
            status: status,
            isUnread: isUnread,
            showsRestingGlyph: showsRestingGlyph,
            delegatedWorkHidesUnread: delegatedWorkHidesUnread
        )
        Group {
            if glyph != .blank {
                HStack(spacing: Spacing.xxs) {
                    if showsElapsed, status.showsElapsed, let workStartedAt {
                        ElapsedLabel(since: workStartedAt)
                            .font(.caption)
                            .emphasis(.secondary)
                            .transition(.opacity)
                    }
                    columnGlyph(glyph)
                }
                .animation(.default, value: status.showsElapsed)
                .transition(.opacity)
            }
        }
        .animation(.default, value: glyph == .blank)
    }

    /// Whether the badge draws nothing, so a caller can put a placeholder there.
    static func isBlank(status: TaskStatus, isUnread: Bool, showsRestingGlyph: Bool = false) -> Bool {
        glyph(status: status, isUnread: isUnread, showsRestingGlyph: showsRestingGlyph) == .blank
    }

    @ViewBuilder
    private func columnGlyph(_ glyph: Glyph) -> some View {
        let transition = IconTransition(glyph, key: changeKey, isSymbol: \.isSymbol) { glyph in
            glyphView(glyph)
        }
        if let glyphWidth {
            transition.frame(width: glyphWidth)
        } else {
            transition
        }
    }

    @ViewBuilder
    private func glyphView(_ glyph: Glyph) -> some View {
        switch glyph {
        case .blank:
            EmptyView()
        case .unreadDot:
            UnreadDot(scalesWithFont: scalesDotWithFont)
                .help("Finished a turn you haven't read")
        // A dot rather than the awaiting-reply symbol, which is too loud for a
        // resting state; gray keeps it apart from the unread dot.
        case .restingDot:
            StatusDot(fill: Color.primary.emphasized(.secondary, colorScheme: colorScheme), scalesWithFont: scalesDotWithFont)
        case .working:
            WorkingEllipsis(color: ChatRole.activity(for: colorScheme))
        case .symbol(let name, let tint):
            Image(systemName: name)
                .foregroundStyle(style(tint))
        }
    }

    private func style(_ tint: Glyph.Tint) -> AnyShapeStyle {
        switch tint {
        case .secondary: AnyShapeStyle(Emphasis.secondary.textHierarchy)
        case .primary: AnyShapeStyle(Emphasis.primary.textHierarchy)
        case .activity: AnyShapeStyle(ChatRole.activity(for: colorScheme))
        case .success: AnyShapeStyle(ChatRole.success(for: colorScheme))
        case .attention: AnyShapeStyle(ChatRole.attention(for: colorScheme))
        case .warning: AnyShapeStyle(ChatRole.warning(for: colorScheme))
        case .danger: AnyShapeStyle(ChatRole.danger(for: colorScheme))
        }
    }

    enum Glyph: Hashable {
        enum Tint: Hashable {
            case secondary, primary, activity, success, attention, warning, danger
        }

        case blank, unreadDot, restingDot, working
        case symbol(String, Tint)

        var isSymbol: Bool {
            if case .symbol = self { return true }
            return false
        }
    }

    static func glyph(
        status: TaskStatus,
        isUnread: Bool,
        showsRestingGlyph: Bool,
        delegatedWorkHidesUnread: Bool = true
    ) -> Glyph {
        if isUnread, !(delegatedWorkHidesUnread && status.hidesUnread) { return .unreadDot }
        switch status {
        // A finished turn the user has read is the resting state, so it
        // draws nothing unless asked; an unread one draws the dot instead.
        case .notStarted: return showsRestingGlyph ? .symbol(StatusSymbol.notStarted.filled, .secondary) : .blank
        case .awaitingReply: return showsRestingGlyph ? .restingDot : .blank
        case .drafted: return .symbol(StatusSymbol.draft.filled, .secondary)
        case .working: return .working
        case .waitingOnSubagents: return .symbol(StatusSymbol.subagents.filled, .activity)
        case .waitingOnBackgroundTasks: return .symbol(StatusSymbol.backgroundTasks.filled, .activity)
        case .monitoring: return .symbol(StatusSymbol.monitor.filled, .activity)
        case .done: return .symbol(StatusSymbol.done.filled, .success)
        case .planApproval: return .symbol(StatusSymbol.plan.filled, .attention)
        case .questionAsked: return .symbol(StatusSymbol.question.filled, .attention)
        case .permissionNeeded: return .symbol(StatusSymbol.permission.filled, .warning)
        case .needsTerminalInput: return .symbol(StatusSymbol.terminalInput.filled, .attention)
        case .interrupted, .interruptedByRestart: return .symbol(StatusSymbol.interruption.filled, .primary)
        case .error: return .symbol(StatusSymbol.error.filled, .danger)
        }
    }
}

/// Marks a finished turn the user hasn't read.
struct UnreadDot: View {
    var scalesWithFont = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        StatusDot(fill: ChatRole.attention(for: colorScheme), scalesWithFont: scalesWithFont)
    }
}

struct StatusDot<Fill: ShapeStyle>: View {
    let fill: Fill
    /// Sizes the dot from a symbol, so it shrinks with the font and image scale
    /// as the status symbols do. The fraction makes the dot 8 pt at the task
    /// row's default font.
    var scalesWithFont = false

    var body: some View {
        if scalesWithFont {
            Image(systemName: "circle.fill")
                .hidden()
                .overlay {
                    GeometryReader { proxy in
                        Circle()
                            .fill(fill)
                            .frame(width: proxy.size.width * 0.53, height: proxy.size.height * 0.53)
                            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    }
                }
        } else {
            Circle().fill(fill).frame(width: 8, height: 8)
        }
    }
}

/// How long the current stretch of work has been going, counting up.
///
/// Driven by `TimelineView` off the clock rather than by a timer writing
/// state, so the redraw stays inside this label instead of invalidating the
/// row — the reason `ChatWorkingIndicator` does the same. The schedule slows
/// itself once the text stops changing by the second.
struct ElapsedLabel: View {
    let since: Date

    var body: some View {
        TimelineView(ElapsedSchedule(since: since)) { context in
            Text(ElapsedTime.formatted(context.date.timeIntervalSince(since)))
                .monospacedDigit()
        }
    }
}

#Preview {
    VStack(alignment: .leading, spacing: Spacing.xs) {
        ForEach(TaskStatus.allCases, id: \.self) { status in
            HStack { StatusBadge(status: status); Text(status.rawValue) }
        }
    }
    .padding()
}
