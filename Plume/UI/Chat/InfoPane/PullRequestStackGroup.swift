import AppKit
import Observation
import SwiftUI

/// Which folded runs of a tab's stack the user has opened. Per tab and in
/// memory: a fold is a reading aid, not a preference.
@MainActor
@Observable
final class StackFoldExpansion {
    static let shared = StackFoldExpansion()

    private var expanded: [UUID: Set<String>] = [:]

    func expandedFolds(for tabID: UUID) -> Set<String> {
        expanded[tabID] ?? []
    }

    func expand(_ fold: String, for tabID: UUID) {
        expanded[tabID, default: []].insert(fold)
    }

    func forget(tabID: UUID) {
        expanded[tabID] = nil
    }
}

enum StackGraphLayout {
    static let symbol = "square.stack.3d.up"
    static let restackSymbol = "arrow.triangle.2.circlepath"
    static let behindTrunkSymbol = "arrow.down.to.line"
    static let laneWidth: CGFloat = 10
    static let nodeDiameter: CGFloat = 6
    static let currentNodeDiameter: CGFloat = 8
    /// How far above and below a row's bottom edge a fork's line bends into
    /// its parent's lane.
    static let joinRise: CGFloat = 5

    static func restackHelp(count: Int) -> String {
        count == 1 ? "1 branch needs a restack" : "\(count) branches need a restack"
    }

    /// One line from `child` down to `parent`. A fork's line runs down its
    /// own lane, bends into its parent's lane across `joinY`, the bottom of
    /// the fork's row, and runs on down to the parent, so a second fork
    /// below it still has its lane to itself.
    static func edge(from child: CGPoint, to parent: CGPoint, joinY: CGFloat) -> Path {
        Path { path in
            path.move(to: child)
            if child.x != parent.x {
                let bendTop = max(child.y, joinY - joinRise)
                let bendBottom = min(parent.y, joinY + joinRise)
                path.addLine(to: CGPoint(x: child.x, y: bendTop))
                path.addCurve(
                    to: CGPoint(x: parent.x, y: bendBottom),
                    control1: CGPoint(x: child.x, y: joinY),
                    control2: CGPoint(x: parent.x, y: joinY)
                )
            }
            path.addLine(to: parent)
        }
    }
}

/// The tab branch's stack inside the pull request section, drawn the way
/// `plume stack list` draws it: newest branches on top, a line through the
/// branches, each fork one lane right, and the trunk at the bottom.
struct PullRequestStackGroup: View, ThemedView {
    @Environment(\.theme) var theme

    let stack: InfoPaneFacts.StackFacts
    let tabID: UUID
    /// The branch's own pull request, whose checks follow the current row.
    let branchItem: InfoPanePullRequestItem?
    @Binding var checksPopoverItemID: String?

    @State private var settings = AppSettings.shared
    @State private var folds = StackFoldExpansion.shared

    var body: some View {
        let isExpanded = settings.infoPaneStackExpanded
        InfoPaneBracketedSection(isExpanded: isExpanded, level: .nested) {
            header(isExpanded: isExpanded)
        } rows: {
            if isExpanded {
                graph
            }
        }
    }

    private func header(isExpanded: Bool) -> some View {
        let toggle = {
            withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneStackExpanded.toggle() }
        }
        return Button(action: toggle) {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneHeaderIcon()
                InfoPaneHeaderTitle(title: "Stack", count: stack.count)
                if !isExpanded, stack.needsRestackCount > 0 {
                    Image(systemName: StackGraphLayout.restackSymbol)
                        .foregroundStyle(colors.attention)
                        .help(StackGraphLayout.restackHelp(count: stack.needsRestackCount))
                }
                Spacer(minLength: 0)
            }
            .emphasis(.subtle)
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .plumeID(AccessibilityID.infoPaneStackToggle, value: isExpanded ? "expanded" : "collapsed", invoke: toggle)
    }

    private var graph: some View {
        let rows = stack.layout(expandedFolds: folds.expandedFolds(for: tabID))
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 0) {
                    self.row(row)
                    if case .branch(let branch) = row.kind, branch.isCurrent { checksRow }
                }
                .transformAnchorPreference(key: StackGraphAnchors.self, value: .bounds) { anchors, block in
                    anchors[row.id, default: StackGraphAnchors.Entry()].block = block
                }
            }
        }
        .backgroundPreferenceValue(StackGraphAnchors.self) { anchors in
            StackGraphLines(rows: rows, anchors: anchors, color: colors.surface(.disabled))
        }
        .transformPreference(StackGraphAnchors.self) { $0 = [:] }
    }

    @ViewBuilder
    private func row(_ row: InfoPaneFacts.StackFacts.GraphRow) -> some View {
        switch row.kind {
        case .branch(let branch):
            StackBranchRow(row: branch, graphRow: row, trunk: stack.trunk, forge: stack.forge)
        case .fold(let branches):
            foldRow(branches, graphRow: row)
        case .trunk(let name):
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon { Color.clear.frame(height: 0) }
                StackLaneCell(graphRow: row, node: .trunk)
                Text(name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .emphasis(.subtle)
                Spacer(minLength: 4)
            }
            .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
            .help("\(name), the trunk this stack is based on")
            .plumeID(AccessibilityID.infoPaneStackTrunkRow, label: name, value: "lane=\(row.lane)")
        }
    }

    @ViewBuilder
    private var checksRow: some View {
        if let item = branchItem, let summary = item.summary, summary.state == .open, !summary.checkContexts.isEmpty {
            PullRequestChecksRow(
                item: item,
                summary: summary,
                showsPopover: Binding(
                    get: { checksPopoverItemID == item.id },
                    set: { shows in
                        if shows {
                            checksPopoverItemID = item.id
                        } else if checksPopoverItemID == item.id {
                            checksPopoverItemID = nil
                        }
                    }
                )
            )
        }
    }

    private func foldRow(_ rows: [InfoPaneFacts.StackFacts.Row], graphRow: InfoPaneFacts.StackFacts.GraphRow) -> some View {
        let first = rows.first?.name ?? ""
        let needsRestack = graphRow.needsRestack
        let isBehindTrunk = graphRow.isBehindTrunk
        let expand = {
            withAnimation(InfoPaneLayout.sectionAnimation) { folds.expand(first, for: tabID) }
        }
        let value = [String(rows.count)]
            + (needsRestack ? ["restack"] : [])
            + (isBehindTrunk ? ["behind"] : [])
            + ["lane=\(graphRow.lane)"]
        return Button(action: expand) {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon { Image(systemName: "ellipsis").foregroundStyle(colors.selection) }
                StackLaneCell(graphRow: graphRow, node: .fold)
                Text("\(rows.count) more")
                    .emphasis(.subtle)
                Spacer(minLength: 4)
                if needsRestack {
                    Image(systemName: StackGraphLayout.restackSymbol)
                        .foregroundStyle(colors.attention)
                        .help(StackGraphLayout.restackHelp(count: rows.count { $0.needsRestack }))
                }
                if isBehindTrunk {
                    Image(systemName: StackGraphLayout.behindTrunkSymbol)
                        .emphasis(.subtle)
                        .help("Behind \(stack.trunk)")
                }
                LinkOpenIcon()
                    .frame(width: InfoPaneLayout.iconColumnWidth)
                    .hidden()
            }
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .help(rows.map(\.name).joined(separator: "\n"))
        .plumeID(AccessibilityID.infoPaneStackFoldRow, label: first, value: value.joined(separator: " "), invoke: expand)
    }
}

/// The node of each row and the bounds of the row with anything under it,
/// such as the current branch's checks.
private struct StackGraphAnchors: PreferenceKey {
    struct Entry {
        var node: Anchor<CGRect>?
        var block: Anchor<CGRect>?
    }

    static let defaultValue: [String: Entry] = [:]

    static func reduce(value: inout [String: Entry], nextValue: () -> [String: Entry]) {
        value.merge(nextValue()) { existing, next in
            Entry(node: next.node ?? existing.node, block: next.block ?? existing.block)
        }
    }
}

/// The lines between the nodes, drawn behind the rows so the nodes cover
/// their ends. Lines through a fold row are dashed, for the branches it hides.
private struct StackGraphLines: View {
    let rows: [InfoPaneFacts.StackFacts.GraphRow]
    let anchors: [String: StackGraphAnchors.Entry]
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            let edges = edges(in: proxy)
            ZStack {
                edges.solid.stroke(color, lineWidth: 1)
                edges.dashed.stroke(color, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            }
        }
        .allowsHitTesting(false)
    }

    private func edges(in proxy: GeometryProxy) -> (solid: Path, dashed: Path) {
        var solid = Path()
        var dashed = Path()
        let folds = Set(rows.filter { if case .fold = $0.kind { true } else { false } }.map(\.id))
        for row in rows {
            guard let parentID = row.parentID,
                  let node = anchors[row.id]?.node,
                  let parentNode = anchors[parentID]?.node,
                  let block = anchors[row.id]?.block
            else { continue }
            let child = proxy[node]
            let parent = proxy[parentNode]
            let edge = StackGraphLayout.edge(
                from: CGPoint(x: child.midX, y: child.midY),
                to: CGPoint(x: parent.midX, y: parent.midY),
                joinY: proxy[block].maxY
            )
            if folds.contains(row.id) || folds.contains(parentID) {
                dashed.addPath(edge)
            } else {
                solid.addPath(edge)
            }
        }
        return (solid, dashed)
    }
}

/// The lanes left of a row's name: empty up to the row's own lane, then its
/// node, whose center the lines run between.
private struct StackLaneCell: View, ThemedView {
    @Environment(\.theme) var theme

    enum Node {
        case branch(isCurrent: Bool)
        case fold
        case trunk
    }

    let graphRow: InfoPaneFacts.StackFacts.GraphRow
    let node: Node

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: CGFloat(graphRow.lane) * StackGraphLayout.laneWidth, height: 1)
            dot
                .frame(width: StackGraphLayout.laneWidth, height: StackGraphLayout.laneWidth)
                .anchorPreference(key: StackGraphAnchors.self, value: .bounds) { [graphRow.id: StackGraphAnchors.Entry(node: $0)] }
        }
    }

    @ViewBuilder
    private var dot: some View {
        switch node {
        case .branch(let isCurrent):
            Circle()
                .fill(isCurrent ? colors.selection : colors.surface(.subtle))
                .frame(
                    width: isCurrent ? StackGraphLayout.currentNodeDiameter : StackGraphLayout.nodeDiameter,
                    height: isCurrent ? StackGraphLayout.currentNodeDiameter : StackGraphLayout.nodeDiameter
                )
        case .trunk:
            Circle()
                .fill(colors.surface(.disabled))
                .frame(width: StackGraphLayout.nodeDiameter, height: StackGraphLayout.nodeDiameter)
        case .fold:
            Color.clear
        }
    }
}

/// One branch of the stack: its pull request's state in the icon column, its
/// node on its lane, the name, and markers for what needs doing.
private struct StackBranchRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.chatLinkDirectory) private var linkDirectory
    @Environment(\.openSettings) private var openSettings

    let row: InfoPaneFacts.StackFacts.Row
    let graphRow: InfoPaneFacts.StackFacts.GraphRow
    let trunk: String
    let forge: ForgeKind

    var body: some View {
        if let url = row.url {
            let open = { ChatLinkOpener.open(.web(url), directory: linkDirectory) }
            Button(action: open) { content(opens: true) }
                .buttonStyle(InfoPaneRowButtonStyle())
                .contextMenu { RowMenuItems(entries: menuEntries(url: url)) }
                .help(help)
                .plumeID(AccessibilityID.infoPaneStackRow, label: row.name, value: value, invoke: open)
                .background { RowMenuItemRegistrations(entries: menuEntries(url: url), label: row.name) }
        } else {
            content(opens: false)
                .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
                .help(help)
                .plumeID(AccessibilityID.infoPaneStackRow, label: row.name, value: value)
                .disabled(true)
        }
    }

    private func content(opens: Bool) -> some View {
        HStack(spacing: InfoPaneLayout.columnSpacing) {
            InfoPaneIcon { glyph }
            StackLaneCell(graphRow: graphRow, node: .branch(isCurrent: row.isCurrent))
            Text(row.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .fontWeight(row.isCurrent ? .semibold : nil)
                .emphasis(row.isCurrent ? .primary : .secondary)
            Spacer(minLength: 4)
            if row.needsRestack {
                Image(systemName: StackGraphLayout.restackSymbol)
                    .foregroundStyle(colors.attention)
                    .help("Needs a restack: a branch below it moved. Run plume stack restack to rebase it.")
            }
            if row.isBehindTrunk {
                Image(systemName: StackGraphLayout.behindTrunkSymbol)
                    .emphasis(.subtle)
                    .help("Behind \(trunk)")
            }
            if let pullRequest = row.pullRequest {
                Text(forge.requestNumberLabel(pullRequest.number))
                    .emphasis(.subtle)
                    .fixedSize()
            }
            LinkOpenIcon()
                .frame(width: InfoPaneLayout.iconColumnWidth)
                .opacity(opens ? 1 : 0)
        }
    }

    @ViewBuilder
    private var glyph: some View {
        if let pullRequest = row.pullRequest {
            PullRequestGlyphImage(glyph: PullRequestRowContent.leadingWithoutChecks(PullRequestSummary(pullRequest)))
        } else {
            Image(systemName: "arrow.triangle.branch")
                .emphasis(.subtle)
        }
    }

    private var forgeName: String { forge == .gitlab ? "GitLab" : "GitHub" }

    private func menuEntries(url: URL) -> [RowMenu.Entry] {
        var entries: [RowMenu.Entry] = []
        let reference = forge == .github ? PullRequestReference(parsing: url.absoluteString) : nil
        let showsPlume = reference != nil && AppSettings.shared.labsReviewEnabled
        if let reference, showsPlume {
            entries.append(.action("Open in Plume", AccessibilityID.infoPaneLinkedPullRequestOpenInPlumeButton, isEnabled: PullRequestOpening.shared.isAvailable) {
                PullRequestOpening.shared.open(reference)
            })
        }
        entries.append(.action("Open on \(forgeName)", AccessibilityID.infoPaneLinkedPullRequestOpenButton, isEnabled: true) {
            ChatLinkOpener.open(.web(url), directory: linkDirectory, allowsPlume: false)
        })
        entries.append(.action("Copy URL", AccessibilityID.infoPaneLinkedPullRequestCopyButton, isEnabled: true) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        })
        if showsPlume {
            entries.append(.action("Always Open PRs In…", AccessibilityID.infoPaneLinkedPullRequestAlwaysOpenInButton, isEnabled: true) {
                UserDefaults.standard.set(SettingsPane.projects.rawValue, forKey: SettingsPane.selectionKey)
                openSettings()
            })
        }
        return entries
    }

    private var stateWord: String? {
        guard let pullRequest = row.pullRequest else { return nil }
        switch pullRequest.state {
        case .open: return pullRequest.isDraft ? "draft" : "open"
        case .merged: return "merged"
        case .closed: return "closed"
        }
    }

    private var help: String {
        var lines = [row.isCurrent ? "\(row.name) (this branch)" : row.name]
        if let pullRequest = row.pullRequest, let stateWord {
            lines.append("\(forge.requestNumberLabel(pullRequest.number)) \(stateWord)"
                + (pullRequest.title.map { ": \($0)" } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    /// What a driver reads back: `current`, the pull request and its state,
    /// `restack` and `behind` when they apply, then the row's lane.
    private var value: String {
        var words: [String] = []
        if row.isCurrent { words.append("current") }
        if let pullRequest = row.pullRequest, let stateWord {
            words.append("\(forge.requestNumberLabel(pullRequest.number)) \(stateWord)")
        } else {
            words.append("no-pr")
        }
        if row.needsRestack { words.append("restack") }
        if row.isBehindTrunk { words.append("behind") }
        words.append("lane=\(graphRow.lane)")
        return words.joined(separator: " ")
    }
}
