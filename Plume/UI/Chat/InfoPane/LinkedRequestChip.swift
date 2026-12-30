import SwiftUI

/// A pull request as a chip under its issue: its status, its number, then
/// the checks and review glyphs the status did not take.
struct LinkedRequestChip: View, ThemedView {
    struct Model: Identifiable {
        let id: String
        /// The number, or the branch's name while it has no pull request.
        let label: String
        let summary: PullRequestSummary?
        let help: String
        var hasPullRequest = true
        /// The branch the conversation runs on.
        var isCurrent = false
        var needsRestack = false
        var menuEntries: [RowMenu.Entry] = []
    }

    @Environment(\.theme) var theme

    let model: Model
    let expand: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: expand) {
            RequestChipContent(model: model)
                .imageScale(.small)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.xxxs)
                .background(isHovering ? colors.selection.opacity(0.2) : colors.surfaceTint, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .contextMenu { RowMenuItems(entries: model.menuEntries) }
        .plumeHover { isHovering = $0 }
        .help(model.help)
        .plumeID(
            AccessibilityID.infoPaneLinksRequestChip,
            label: model.label,
            value: ((model.isCurrent ? ["current"] : [])
                + [model.summary.map(PullRequestRowContent.accessibilityText) ?? (model.hasPullRequest ? "loading" : "no-pr")]
                + (model.needsRestack ? ["restack"] : [])).joined(separator: " "),
            invoke: expand
        )
    }

}

/// A pull request chip's marks, wherever it is drawn: its status, its
/// number, then the checks and review glyphs the status did not take.
struct RequestChipContent: View {
    let model: LinkedRequestChip.Model
    /// The sidebar marks its current chip with a tint instead.
    var boldsCurrent = true
    /// The strength of the glyphs that carry no verdict.
    var glyphEmphasis: Emphasis = .primary

    var body: some View {
        HStack(spacing: Spacing.xxs) {
            leading
            Text(verbatim: model.label)
                .lineLimit(1)
                .truncationMode(.middle)
                .fontWeight(model.isCurrent && boldsCurrent ? .semibold : nil)
                .sidebarEmphasis(model.isCurrent ? .primary : .secondary)
            if let summary = model.summary {
                ForEach(PullRequestRowContent.trailing(summary), id: \.role) { PullRequestGlyphImage(glyph: $0, emphasis: glyphEmphasis) }
            }
            if model.needsRestack {
                Image(systemName: StackGraphLayout.restackSymbol)
                    .emphasis(.subtle)
                    .help(StackGraphLayout.restackRowHelp)
            }
        }
    }

    @ViewBuilder
    private var leading: some View {
        if let summary = model.summary {
            PullRequestGlyphImage(glyph: PullRequestRowContent.leading(summary), emphasis: glyphEmphasis)
        } else if model.hasPullRequest {
            Image(systemName: "arrow.triangle.pull").emphasis(.subtle)
        } else {
            Circle()
                .fill(Emphasis.secondary.textHierarchy)
                .frame(width: StackGraphLayout.trunkNodeDiameter, height: StackGraphLayout.trunkNodeDiameter)
        }
    }
}

extension LinkedRequestChip.Model {
    /// `expands` says a click shows the issue's pull requests, which the
    /// tooltip then says too.
    init(_ item: InfoPanePullRequestItem, menuEntries: [RowMenu.Entry], expands: Bool = true) {
        let tooltip = PullRequestRowContent.tooltip(
            item.summary, number: item.number, forgeName: PullRequestMenuEntries.forgeName(item.forge)
        )
        self.init(
            id: item.id,
            label: item.numberLabel,
            summary: item.summary,
            help: expands ? tooltip + "\n" + Self.expandHint(item.forge ?? .github) : tooltip,
            menuEntries: menuEntries
        )
    }

    static func expandHint(_ forge: ForgeKind) -> String {
        "Click to show the issue's \(forge.requestNoun)s"
    }

    init(_ row: InfoPaneFacts.StackFacts.Row, stack: InfoPaneFacts.StackFacts, menuEntries: [RowMenu.Entry]) {
        let summary = row.pullRequest.map { PullRequestSummary($0, ignoredChecks: stack.ignoredChecks) }
        self.init(
            id: "branch:\(row.name)",
            label: row.pullRequest.map { stack.forge.requestNumberLabel($0.number) } ?? row.name,
            summary: summary,
            help: (row.isCurrent ? "\(row.name) (this branch)" : row.name) + "\n" + (summary.map {
                PullRequestRowContent.tooltip($0, number: $0.number, forgeName: PullRequestMenuEntries.forgeName(stack.forge))
            } ?? "No \(stack.forge.requestNoun)") + "\n" + Self.expandHint(stack.forge),
            hasPullRequest: summary != nil,
            isCurrent: row.isCurrent,
            needsRestack: row.needsRestack,
            menuEntries: menuEntries
        )
    }
}

/// An issue's chips, wrapping under its text.
struct LinkedRequestChips: View {
    let chips: [LinkedRequestChip.Model]
    /// Where the issue's own row starts.
    var indent: CGFloat = 0
    let expand: () -> Void

    var body: some View {
        FlowLayout(spacing: Spacing.xxs, lineSpacing: Spacing.xxs) {
            ForEach(chips) { LinkedRequestChip(model: $0, expand: expand) }
        }
        .padding(.leading, indent + InfoPaneLayout.iconColumnWidth + InfoPaneLayout.columnSpacing)
        .padding(.bottom, InfoPaneLayout.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One row's length of the line down from an expanded issue's icon, or a
/// flipped pull request's. The lengths join into one line, and clicking any
/// of it collapses what it hangs from. The click target is the indent's
/// full width and the row's full height, not just the line.
struct IssueIndentLine: View {
    /// The issue's identifier, or the flipped pull request's expansion key.
    let key: String
    /// What a driver finds it by, when not `key`.
    var label: String?
    /// False where the stack's own line already runs here.
    var draws = true
    /// False where the stack's lines draw the highlight.
    var highlights = true
    let collapse: () -> Void

    var body: some View {
        Button(action: collapse) {
            CollapseLineStroke(key: key, draws: draws, highlights: highlights)
                .frame(width: InfoPaneLayout.nestedIndent)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .modifier(CollapseLineHoverTarget(key: key))
        .help("Collapse")
        .plumeID(AccessibilityID.infoPaneLinksIndentLine, label: label ?? key, invoke: collapse)
        .padding(.leading, InfoPaneLayout.iconColumnWidth / 2 - InfoPaneLayout.nestedIndent / 2)
    }
}

/// The line down from a row's icon to the rows nested under it. With
/// `collapse`, the column under the icon collapses them, like an
/// `IssueIndentLine`.
struct ChildrenLine<Icon: View>: View {
    let key: String
    var draws = true
    var highlights = true
    /// What a driver finds the collapse target by, when not `key`.
    var label: String?
    var collapse: (() -> Void)?
    @ViewBuilder let icon: Icon

    var body: some View {
        VStack(spacing: gap) {
            InfoPaneIcon { icon }.hidden().allowsHitTesting(false)
            if let collapse {
                Button(action: collapse) {
                    stroke
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .modifier(CollapseLineHoverTarget(key: key))
                .help("Collapse")
                .plumeID(AccessibilityID.infoPaneLinksIndentLine, label: label ?? key, invoke: collapse)
            } else {
                stroke
            }
        }
        .frame(width: InfoPaneLayout.iconColumnWidth)
    }

    private var stroke: some View {
        CollapseLineStroke(key: key, draws: draws, highlights: highlights)
    }

    private var gap: CGFloat { 2 }
}

/// An issue as a chip under the flipped pull request that names it: its
/// status, then its identifier.
struct LinkedIssueChip: View, ThemedView {
    @Environment(\.openIssueTab) private var openIssueTab
    @Environment(\.openSettings) private var openSettings
    @Environment(\.theme) var theme

    let issue: InfoPaneFacts.LinearIssueFacts
    /// The pull request it sits under, which tells its repeats apart.
    let requestLabel: String
    /// Marks a mentioned issue lingering among the working ones.
    var showsBubble = false
    let actions: InfoPaneLinearActions
    let expand: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: expand) {
            IssueChipContent(issue: issue)
                .imageScale(.small)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.xxxs)
                .background(isHovering ? colors.selection.opacity(0.2) : colors.surfaceTint, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .contextMenu {
            RowMenuItems(entries: IssueRow.menuEntries(
                issue: issue, showsBubble: showsBubble, actions: actions, openIssueTab: openIssueTab, openSettings: openSettings
            ))
        }
        .plumeHover { isHovering = $0 }
        .help(issue.title.map { "\(issue.identifier) \($0)" } ?? issue.identifier)
        .plumeID(
            AccessibilityID.infoPaneLinksIssueChip,
            label: Self.label(issue.identifier, under: requestLabel),
            value: issue.statusWord ?? issue.stateName ?? "",
            invoke: expand
        )
    }

    static func label(_ identifier: String, under requestLabel: String) -> String {
        "\(identifier) on \(requestLabel)"
    }

}

/// An issue chip's marks, wherever it is drawn: its status, then its
/// identifier.
struct IssueChipContent: View {
    let issue: InfoPaneFacts.LinearIssueFacts

    var body: some View {
        HStack(spacing: Spacing.xxs) {
            glyph
            Text(verbatim: issue.identifier)
                .lineLimit(1)
                .sidebarEmphasis(.secondary)
        }
    }

    @ViewBuilder
    private var glyph: some View {
        if let type = issue.stateType {
            LinearIssueGlyph(stateType: type, progress: issue.startedProgress, colorHex: issue.stateColor, changeKey: issue.id)
        } else {
            Image(systemName: "circle.dotted").emphasis(.subtle)
        }
    }
}

/// A flipped pull request's issues, wrapping under its text.
struct LinkedIssueChips: View {
    let issues: [InfoPaneLinkedWork.Issue]
    let requestLabel: String
    /// Where the pull request's own row starts.
    var indent: CGFloat = 0
    var showsBubble = false
    let actions: InfoPaneLinearActions
    let expand: () -> Void

    var body: some View {
        FlowLayout(spacing: Spacing.xxs, lineSpacing: Spacing.xxs) {
            ForEach(issues) {
                LinkedIssueChip(issue: $0.issue, requestLabel: requestLabel, showsBubble: showsBubble, actions: actions, expand: expand)
            }
        }
        .padding(.leading, indent + InfoPaneLayout.iconColumnWidth + InfoPaneLayout.columnSpacing)
        .padding(.bottom, InfoPaneLayout.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The forge's mark under an issue's status glyph. It marks an issue that
/// has a pull request.
struct ForgeMarkBelow: ViewModifier {
    let forge: ForgeKind?

    private static let reach: CGFloat = 12

    func body(content: Content) -> some View {
        content
            .modifier(ForgeMarkTucked(forge: forge, edge: .bottom, reach: Self.reach, gap: 1))
            .padding(.bottom, forge?.markImageName == nil ? 0 : Self.reach)
    }
}

/// The forge's mark tucked behind a status glyph, with a gap cut around the
/// glyph, reaching past it at one edge. It takes no room there.
struct ForgeMarkTucked: ViewModifier {
    let forge: ForgeKind?
    let edge: Edge
    /// How far the mark reaches past the glyph's `edge`.
    let reach: CGFloat
    let gap: CGFloat
    var animation = InfoPaneLayout.sectionAnimation

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    if let markImageName = forge?.markImageName {
                        Color.clear
                            .overlay(alignment: alignment) {
                                CircleSizedMark(imageName: markImageName)
                                    .offset(offset)
                            }
                            .overlay {
                                Circle()
                                    .fill(.black)
                                    .padding(-gap)
                                    .blendMode(.destinationOut)
                            }
                            .compositingGroup()
                            .emphasis(.secondary)
                            .accessibilityHidden(true)
                            .transition(.opacity)
                    }
                }
                .animation(animation, value: forge)
            }
    }

    private var alignment: Alignment {
        switch edge {
        case .top: .top
        case .bottom: .bottom
        case .leading: .leading
        case .trailing: .trailing
        }
    }

    private var offset: CGSize {
        switch edge {
        case .top: CGSize(width: 0, height: -reach)
        case .bottom: CGSize(width: 0, height: reach)
        case .leading: CGSize(width: -reach, height: 0)
        case .trailing: CGSize(width: reach, height: 0)
        }
    }
}
