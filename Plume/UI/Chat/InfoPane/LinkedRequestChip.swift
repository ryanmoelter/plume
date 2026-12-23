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
            HStack(spacing: 3) {
                leading
                Text(verbatim: model.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fontWeight(model.isCurrent ? .semibold : nil)
                    .emphasis(model.isCurrent ? .primary : .secondary)
                if let summary = model.summary {
                    ForEach(PullRequestRowContent.trailing(summary), id: \.role) { PullRequestGlyphImage(glyph: $0) }
                }
                if model.needsRestack {
                    Image(systemName: StackGraphLayout.restackSymbol)
                        .emphasis(.subtle)
                        .help(StackGraphLayout.restackRowHelp)
                }
            }
            .imageScale(.small)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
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

    @ViewBuilder
    private var leading: some View {
        if let summary = model.summary {
            PullRequestGlyphImage(glyph: PullRequestRowContent.leading(summary))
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
    init(_ item: InfoPanePullRequestItem, menuEntries: [RowMenu.Entry]) {
        self.init(
            id: item.id,
            label: item.numberLabel,
            summary: item.summary,
            help: PullRequestRowContent.tooltip(
                item.summary, number: item.number, forgeName: PullRequestMenuEntries.forgeName(item.forge)
            ),
            menuEntries: menuEntries
        )
    }

    init(_ row: InfoPaneFacts.StackFacts.Row, stack: InfoPaneFacts.StackFacts, menuEntries: [RowMenu.Entry]) {
        let summary = row.pullRequest.map { PullRequestSummary($0, ignoredChecks: stack.ignoredChecks) }
        self.init(
            id: "branch:\(row.name)",
            label: row.pullRequest.map { stack.forge.requestNumberLabel($0.number) } ?? row.name,
            summary: summary,
            help: (row.isCurrent ? "\(row.name) (this branch)" : row.name) + "\n" + (summary.map {
                PullRequestRowContent.tooltip($0, number: $0.number, forgeName: PullRequestMenuEntries.forgeName(stack.forge))
            } ?? "No \(stack.forge.requestNoun)"),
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
        FlowLayout(spacing: 4, lineSpacing: 4) {
            ForEach(chips) { LinkedRequestChip(model: $0, expand: expand) }
        }
        .padding(.leading, indent + InfoPaneLayout.iconColumnWidth + InfoPaneLayout.columnSpacing)
        .padding(.bottom, InfoPaneLayout.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One row's length of the line down from an expanded issue's icon. The
/// lengths join into one line, and clicking any of it collapses the issue.
struct IssueIndentLine: View, ThemedView {
    static let gap: CGFloat = 2

    @Environment(\.theme) var theme

    let issueID: String
    /// False where the stack's own line already runs here.
    var draws = true
    /// The issue whose line the pointer is on, so every length lights up.
    @Binding var hoveredIssueID: String?
    let collapse: () -> Void

    private var isHovering: Bool { hoveredIssueID == issueID }

    var body: some View {
        Button(action: collapse) {
            Rectangle()
                .fill(isHovering ? AnyShapeStyle(colors.selection) : AnyShapeStyle(colors.surface(.disabled)))
                .frame(width: isHovering ? 2 : 1)
                .opacity(draws || isHovering ? 1 : 0)
                .frame(width: InfoPaneLayout.nestedIndent)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .plumeHover { hoveredIssueID = $0 ? issueID : isHovering ? nil : hoveredIssueID }
        .help("Collapse")
        .plumeID(AccessibilityID.infoPaneLinksIndentLine, label: issueID, invoke: collapse)
        .padding(.leading, InfoPaneLayout.iconColumnWidth / 2 - InfoPaneLayout.nestedIndent / 2)
    }
}

/// The forge's mark under an issue's status glyph, tucked a little behind it
/// with a gap cut around the glyph. It marks an issue that has a pull request.
struct ForgeMarkBelow: ViewModifier {
    let forge: ForgeKind?

    private static let markSize: CGFloat = 12
    /// How far the mark reaches past the glyph's bottom.
    private static let drop: CGFloat = 12
    private static let gap: CGFloat = 1

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    if let markImageName = forge?.markImageName {
                        Color.clear
                            .overlay(alignment: .bottom) {
                                Image(markImageName)
                                    .renderingMode(.template)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: Self.markSize, height: Self.markSize)
                                    .offset(y: Self.drop)
                            }
                            .overlay {
                                Circle()
                                    .fill(.black)
                                    .padding(-Self.gap)
                                    .blendMode(.destinationOut)
                            }
                            .compositingGroup()
                            .emphasis(.secondary)
                            .accessibilityHidden(true)
                            .transition(.opacity)
                    }
                }
                .animation(InfoPaneLayout.sectionAnimation, value: forge)
            }
            .padding(.bottom, forge?.markImageName == nil ? 0 : Self.drop)
    }
}
