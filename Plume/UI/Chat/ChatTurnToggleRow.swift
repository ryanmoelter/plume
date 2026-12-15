import SwiftUI

/// The row opening a turn. A click folds or unfolds the turn's work, which
/// sits in the rows below it rather than inside this one.
///
/// While the turn works, the row says what it is doing. Collapsed, it also
/// draws the ellipsis and the clock, standing in for the working indicator
/// the list then leaves out. Expanded, that indicator is back at the tail,
/// so the row drops both and two clocks never disagree.
struct ChatTurnToggleRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.workStartedAt) private var workStartedAt

    let toggle: ChatTurnCollapse.Toggle
    let key: String
    let onToggle: (() -> Void)?

    var body: some View {
        Button {
            onToggle?()
        } label: {
            HStack(spacing: 4) {
                ChatActivityCaption(
                    glyph: glyph,
                    caption: caption,
                    wipeKey: key,
                    clockStart: showsProgress && toggle.activity != .waitingForYou
                        ? toggle.startedAt ?? workStartedAt
                        : nil,
                    verbSeed: workStartedAt ?? toggle.startedAt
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
            value: Self.controlValue(of: toggle),
            invoke: onToggle
        )
        .disabled(onToggle == nil)
        .listItemPadding(vertical: false)
    }

    /// `collapsed: Worked for 1m 34s`, or `collapsed, live: Bash: npm test`
    /// while the turn works.
    static func controlValue(of toggle: ChatTurnCollapse.Toggle) -> String {
        let state = toggle.isExpanded ? "expanded" : "collapsed"
        guard let activity = toggle.activity else {
            return "\(state): \(ChatTurnCollapse.label(duration: toggle.duration))"
        }
        return "\(state), live: \(activity.controlDescription)"
    }

    private var showsProgress: Bool { toggle.activity != nil && !toggle.isExpanded }

    private var glyph: ChatActivityCaption.Glyph {
        guard showsProgress else { return .none }
        switch toggle.activity {
        case .waitingOnSubagents: return .subagents
        case .waitingForYou, nil: return .none
        case .tool, .describedTool, .working: return .ellipsis
        }
    }

    private var caption: ChatActivityCaption.Caption {
        switch toggle.activity {
        case nil: .fixed(ChatTurnCollapse.label(duration: toggle.duration))
        case .waitingOnSubagents: .fixed(ChatWorkingIndicator.waitingCaption)
        case .waitingForYou: .fixed("Waiting for you")
        case .tool, .describedTool: .fixed(toggle.activity?.toolLabel ?? "")
        case .working: .verb
        }
    }
}
