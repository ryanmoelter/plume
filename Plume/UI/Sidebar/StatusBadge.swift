import SwiftUI

struct StatusBadge: View {
    let status: TaskStatus
    /// When the current stretch of work began. An active badge counts up from
    /// it; every other status ignores it.
    var workStartedAt: Date?
    /// Replaces the status glyph with a dot. The elapsed time stays, since a
    /// task can be reading unread in one tab while still working in another.
    var isUnread = false
    /// Off when the caller places the elapsed time itself.
    var showsElapsed = true
    /// Centers the glyph in a column this wide, so badges of different sizes
    /// stacked in one column share a center.
    var glyphWidth: CGFloat?
    /// Shrinks the unread dot with the font, for a badge drawn smaller than the task's.
    var scalesDotWithFont = false
    /// Draws a glyph for the resting states too, for a row that names one
    /// session and would otherwise lead with a blank.
    var showsRestingGlyph = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if showsElapsed, status.isActive, let workStartedAt {
                HStack(spacing: 4) {
                    ElapsedLabel(since: workStartedAt)
                        .font(.caption)
                        .emphasis(.secondary)
                    columnGlyph
                }
            } else {
                columnGlyph
            }
        }
        .animation(.default, value: status)
        .animation(.default, value: isUnread)
    }

    /// Whether the badge draws nothing, so a caller can put a placeholder there.
    static func isBlank(status: TaskStatus, isUnread: Bool, showsRestingGlyph: Bool = false) -> Bool {
        switch status {
        case .notStarted, .awaitingReply: return !isUnread && !showsRestingGlyph
        default: return false
        }
    }

    @ViewBuilder
    private var columnGlyph: some View {
        if let glyphWidth {
            glyph.frame(width: glyphWidth)
        } else {
            glyph
        }
    }

    @ViewBuilder
    private var glyph: some View {
        if isUnread {
            UnreadDot(scalesWithFont: scalesDotWithFont)
                .help("Finished a turn you haven't read")
                .transition(.opacity)
        } else {
            symbol
        }
    }

    // Each case is its own branch, so a status change replaces the view
    // rather than mutating it — `.transition` is what animates that swap.
    @ViewBuilder
    private var symbol: some View {
        switch status {
        // A finished turn the user has read is the resting state, so it
        // draws nothing unless asked; an unread one draws the dot instead.
        case .notStarted:
            if showsRestingGlyph {
                Image(systemName: StatusSymbol.notStarted.filled)
                    .emphasis(.secondary)
                    .transition(.symbolEffect)
            }
        // A dot rather than the awaiting-reply symbol, which is too loud for a
        // resting state; gray keeps it apart from the unread dot.
        case .awaitingReply:
            if showsRestingGlyph {
                StatusDot(fill: Emphasis.secondary.textHierarchy, scalesWithFont: true)
                    .transition(.opacity)
            }
        case .drafted:
            Image(systemName: StatusSymbol.draft.filled)
                .emphasis(.secondary)
                .transition(.symbolEffect)
        case .working:
            WorkingEllipsis(color: ChatRole.activity(for: colorScheme))
        case .waitingOnSubagents:
            Image(systemName: StatusSymbol.subagents.filled)
                .foregroundStyle(ChatRole.activity(for: colorScheme))
                .transition(.symbolEffect)
        case .done:
            Image(systemName: StatusSymbol.done.filled)
                .foregroundStyle(ChatRole.success(for: colorScheme))
                .transition(.symbolEffect)
        case .planApproval:
            Image(systemName: StatusSymbol.plan.filled)
                .foregroundStyle(ChatRole.attention(for: colorScheme))
                .transition(.symbolEffect)
        case .questionAsked:
            Image(systemName: StatusSymbol.question.filled)
                .foregroundStyle(ChatRole.attention(for: colorScheme))
                .transition(.symbolEffect)
        case .permissionNeeded:
            Image(systemName: StatusSymbol.permission.filled)
                .foregroundStyle(ChatRole.warning(for: colorScheme))
                .transition(.symbolEffect)
        case .needsTerminalInput:
            Image(systemName: StatusSymbol.terminalInput.filled)
                .foregroundStyle(ChatRole.attention(for: colorScheme))
                .transition(.symbolEffect)
        case .interrupted, .interruptedByRestart:
            Image(systemName: StatusSymbol.interruption.filled)
                .foregroundStyle(Emphasis.primary.textHierarchy)
                .transition(.symbolEffect)
        case .error:
            Image(systemName: StatusSymbol.error.filled)
                .foregroundStyle(ChatRole.danger(for: colorScheme))
                .transition(.symbolEffect)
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
    VStack(alignment: .leading, spacing: 8) {
        ForEach(TaskStatus.allCases, id: \.self) { status in
            HStack { StatusBadge(status: status); Text(status.rawValue) }
        }
    }
    .padding()
}
