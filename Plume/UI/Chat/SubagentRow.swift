import SwiftUI

/// One subagent: what it was asked to do, and how it is doing.
///
/// Reading one is a separate act from scanning the list, so the row opens the
/// full transcript in an overlay rather than expanding in place; a nested
/// disclosure made the list unreadable with several subagents running at once.
struct SubagentRow: View, ThemedView {
    @Environment(\.theme) var theme

    let subagent: SubagentTranscript
    let onOpen: () -> Void
    let onOverride: (SubagentStatusOverrides.Override?) -> Void
    let currentOverride: SubagentStatusOverrides.Override?
    let columns: Columns
    let tabID: UUID
    /// Separate in the chat, so a driver can tell its row from the info pane's.
    let controlID: String
    let lineAnimation: Animation
    let showsProviderIcon: Bool

    typealias Columns = StatusRowColumns

    /// Routes a status override to the store that owns this subagent.
    init(
        subagent: SubagentTranscript,
        tabID: UUID,
        columns: Columns = Columns(),
        controlID: String = AccessibilityID.subagentRow,
        lineAnimation: Animation = StatusRowMotion.middleLine,
        showsProviderIcon: Bool = false,
        onOpen: @escaping () -> Void
    ) {
        self.subagent = subagent
        self.columns = columns
        self.tabID = tabID
        self.controlID = controlID
        self.lineAnimation = lineAnimation
        self.showsProviderIcon = showsProviderIcon
        self.onOpen = onOpen
        self.onOverride = { override in
            switch subagent.provider {
            case .claudeCode:
                TranscriptStore.shared.setOverride(override, tabID: tabID, subagentID: subagent.id)
            case .codex:
                CodexSubagentStore.shared.setOverride(override, tabID: tabID, subagentID: subagent.id)
            case .antigravity:
                AntigravitySubagentStore.shared.setOverride(tabID: tabID, subagentID: subagent.id, status: override?.status)
            }
        }
        self.currentOverride = SubagentStatusOverrides.shared.override(tabID: tabID, subagentID: subagent.id)
    }

    /// What the row leads with — the ask, not the agent type, which the
    /// caption below states instead. Falls back to the id, matching the help
    /// text below it.
    private var title: String {
        subagent.descriptor?.description ?? subagent.id
    }

    var body: some View {
        let pacer = ChatActivityPacing.forTab(tabID).pacer(for: subagent)
        let schedule = SubagentRowSchedule(
            pacer: pacer.latest == nil ? nil : pacer,
            elapsedSince: subagent.status == .working ? subagent.transcript.startedAt : nil
        )
        TimelineView(schedule) { context in
            StatusRow(
                title: title,
                caption: captionLine(SubagentCaption(subagent: subagent, now: context.date)),
                captionProvider: showsProviderIcon ? subagent.provider : nil,
                columns: columns,
                onOpen: onOpen,
                middleLine: pacer.displayed(at: context.date).map { AnyView(activityLine($0)) },
                middleLineAnimation: lineAnimation
            ) {
                StatusBadge(status: subagent.status)
            }
        }
        .help(subagent.descriptor?.description ?? subagent.id)
        .plumeID(controlID, label: subagent.title, value: subagent.status.rawValue, invoke: onOpen)
        .contextMenu { menu }
    }

    /// No glyph and no clock: the badge already says the subagent works, and
    /// the caption already counts its time.
    private func activityLine(_ activity: ChatTurnCollapse.Activity) -> some View {
        ChatActivityCaption(
            glyph: .none,
            caption: SubagentActivity.label(for: activity).map { .fixed($0) } ?? .verb,
            wipeKey: subagent.id,
            verbSeed: subagent.transcript.startedAt
        )
        .plumeID(
            AccessibilityID.subagentActivityLine(ofRow: controlID),
            label: subagent.title,
            value: activity.controlDescription
        )
    }

    /// Elapsed time leads, in tabular digits, so it doesn't jitter as it ticks.
    private func captionLine(_ caption: SubagentCaption) -> Text {
        guard let elapsed = caption.elapsedText else { return Text(caption.text) }
        let elapsedText = Text(elapsed).monospacedDigit()
        return caption.text.isEmpty ? elapsedText : elapsedText + Text(" · \(caption.text)")
    }

    /// The escape hatch for a row nothing can settle on its own. Offered only
    /// where it applies: a subagent still reporting working, or one the user
    /// already marked and may want to put back.
    @ViewBuilder
    private var menu: some View {
        if currentOverride != nil {
            Button("Clear Status Override") { onOverride(nil) }
                .plumeID(AccessibilityID.subagentClearOverride)
        } else if subagent.status == .working,
                  UUID(uuidString: subagent.id).flatMap({ PlumeSubagentStore.shared.child(id: $0) }) == nil {
            Button("Mark as Done") { onOverride(.done) }
                .plumeID(AccessibilityID.subagentMarkDone)
            Button("Mark as Interrupted") { onOverride(.interrupted) }
                .plumeID(AccessibilityID.subagentMarkInterrupted)
        }
    }
}

/// Where a `StatusRow`'s badge and text start, so a host with its own icon
/// column can line the row up with it.
struct StatusRowColumns {
    var badgeWidth: CGFloat = 12
    var spacing: CGFloat = Spacing.xs
    var leadingWashInset: CGFloat = StatusRowColumns.washInset
    var trailingWashInset: CGFloat = StatusRowColumns.washInset
    var washCornerRadius: CGFloat = CornerRadius.medium

    /// How far the hover wash reaches past the badge and the chevron.
    static let washInset: CGFloat = Spacing.xs
    static let verticalPadding: CGFloat = Spacing.rowEdge

    /// The badge in the info pane's icon column, under its section's icon.
    static let infoPane = StatusRowColumns(
        badgeWidth: InfoPaneLayout.iconColumnWidth,
        spacing: InfoPaneLayout.columnSpacing
    )
}

/// A status badge, a title over a one-line caption, and a chevron: a row that
/// opens another conversation, a subagent's or a child session's. Without
/// `onOpen` it only names the conversation, and draws no chevron.
///
/// A row that discloses rather than opens sets `isExpanded`: the chevron
/// points left, toward more detail, while collapsed, and down while open.
struct StatusRow<Badge: View>: View, ThemedView {
    @Environment(\.theme) var theme

    let title: String
    let caption: Text
    var captionProvider: AgentProviderKind?
    let columns: StatusRowColumns
    var changeKey: AnyHashable?
    let onOpen: (() -> Void)?
    /// Drawn before the chevron, such as a count.
    var detail: Text?
    var isExpanded: Bool?
    /// Drawn between the title and the caption while it is non-nil.
    var middleLine: AnyView?
    /// Moves the line, the caption and the row's height together. A host
    /// that moves the rows around this one passes its own animation, so
    /// they all close up at one pace.
    var middleLineAnimation: Animation = StatusRowMotion.middleLine
    @ViewBuilder let badge: Badge

    @State private var isHovering = false

    var body: some View {
        if let onOpen {
            Button(action: onOpen) { content }
                .buttonStyle(.plain)
                .plumeHover { isHovering = $0 }
        } else {
            content
        }
    }

    private var content: some View {
        HStack(alignment: .firstTextBaseline, spacing: columns.spacing) {
            badge
                .frame(width: columns.badgeWidth, alignment: .center)
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                FadeWipeText(title, key: changeKey) {
                    Text($0)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if let middleLine {
                    middleLine.transition(.modifier(
                        active: RevealedFromTop(fraction: 0),
                        identity: RevealedFromTop(fraction: 1)
                    ))
                }
                // Rendered even while empty, so a row keeps its height as
                // the facts arrive on the next read.
                HStack(spacing: Spacing.xs) {
                    if let captionProvider {
                        AgentProviderIcon(provider: captionProvider, size: 12)
                    }
                    caption
                }
                .font(typography.caption.font)
                .emphasis(.subtle)
                .lineLimit(1)
            }
            Spacer(minLength: Spacing.xs)
            if let detail {
                detail
                    .font(typography.caption.font)
                    .monospacedDigit()
                    .emphasis(.subtle)
            }
            if onOpen != nil {
                if let isExpanded {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.left")
                        .font(typography.caption.font)
                        .foregroundStyle(colors.selection)
                } else {
                    Image(systemName: "chevron.right")
                        .font(typography.caption.font)
                        .foregroundStyle(colors.selection)
                }
            }
        }
        .padding(.leading, columns.leadingWashInset)
        .padding(.trailing, columns.trailingWashInset)
        .padding(.vertical, StatusRowColumns.verticalPadding)
        .contentShape(.rect(cornerRadius: columns.washCornerRadius))
        .background(
            isHovering ? colors.surfaceTint : Color.clear,
            in: .rect(cornerRadius: columns.washCornerRadius)
        )
        .clipped()
        .animation(middleLineAnimation, value: middleLine != nil)
    }
}

enum StatusRowMotion {
    /// The chat list eases a row's height change over 0.12 s at the
    /// shortest, on a cubic ease-out. Finishing within it keeps the caption
    /// from drawing over the row below while the list closes up.
    static let middleLine: Animation = .timingCurve(0.33, 1, 0.68, 1, duration: 0.12)
}

/// Shows a line from its top down to `fraction` of its height, so as the
/// line leaves it is hidden from the bottom up at the pace the caption below
/// rises over its place.
private struct RevealedFromTop: ViewModifier, Animatable {
    var fraction: CGFloat

    var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }

    func body(content: Content) -> some View {
        content.mask(alignment: .top) {
            Rectangle().scaleEffect(x: 1, y: fraction, anchor: .top)
        }
    }
}
