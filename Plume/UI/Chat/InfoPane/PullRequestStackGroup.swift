import AppKit
import SwiftUI

enum StackGraphLayout {
    static let symbol = "square.stack.3d.up"
    static let restackSymbol = firstAvailableSymbol(restackSymbolCandidates)
    static let restackSymbolCandidates = [
        "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
        "clock.arrow.trianglehead.counterclockwise.rotate.90",
        "arrow.triangle.2.circlepath",
    ]
    static let restackRowHelp = "Needs restack"
    static let lookupFailedSymbol = "wifi.exclamationmark"
    /// Lane 1 is the pane's icon column, so a linear stack keeps its glyphs
    /// where every other row has its icon.
    static let laneWidth = InfoPaneLayout.iconColumnWidth
    /// From a node's center to where its row's text starts, so each fork's
    /// track runs under its parent's name.
    static let laneStep = InfoPaneLayout.nestedIndent
    /// The most height an issue's line takes to bend into its parent's lane.
    static let issueBendHeight: CGFloat = 28
    static let trunkNodeDiameter: CGFloat = 5
    /// Between a node and the lines touching it.
    static let nodeGap: CGFloat = 2

    /// The space before a row's node. The trunk shares lane 1's column, its
    /// dot at the column's leading edge, so it never pushes lane 1 right.
    static func nodeLeading(lane: Int) -> CGFloat {
        CGFloat(max(lane - 1, 0)) * laneStep
    }

    static func labelLeading(lane: Int) -> CGFloat {
        nodeLeading(lane: lane) + laneWidth + InfoPaneLayout.columnSpacing
    }

    static func firstAvailableSymbol(_ names: [String]) -> String {
        names.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? names.last ?? ""
    }

    static func restackHelp(count: Int) -> String {
        count == 1 ? "1 branch needs a restack" : "\(count) branches need a restack"
    }

    /// One line from the bottom of `child`'s node down to the top of
    /// `parent`'s, stopping `nodeGap` short of each.
    static func edge(fromNode child: CGRect, toNode parent: CGRect, joinY: CGFloat) -> Path {
        edge(
            from: CGPoint(x: child.midX, y: child.maxY + nodeGap),
            to: CGPoint(x: parent.midX, y: parent.minY - nodeGap),
            joinY: joinY
        )
    }

    /// A fork's line bends from its node into its parent's lane, reaching it
    /// by `joinY`, the bottom of the fork's row, and runs on down to the
    /// parent, so a second fork below it still has its lane to itself.
    static func edge(from child: CGPoint, to parent: CGPoint, joinY: CGFloat) -> Path {
        Path { path in
            path.move(to: child)
            if let bend = Bend(from: child, to: parent, joinY: joinY) {
                path.addCurve(to: bend.end, control1: bend.control1, control2: bend.control2)
            }
            path.addLine(to: parent)
        }
    }

    /// The cubic of a fork's S-curve, which exists only when the two lanes differ.
    nonisolated struct Bend {
        let start: CGPoint
        let control1: CGPoint
        let control2: CGPoint
        let end: CGPoint

        init?(from child: CGPoint, to parent: CGPoint, joinY: CGFloat) {
            guard child.x != parent.x else { return nil }
            let bendBottom = max(child.y, min(joinY, parent.y))
            let midY = (child.y + bendBottom) / 2
            start = child
            control1 = CGPoint(x: child.x, y: midY)
            control2 = CGPoint(x: parent.x, y: midY)
            end = CGPoint(x: parent.x, y: bendBottom)
        }

        func point(at t: CGFloat) -> CGPoint {
            let u = 1 - t
            let (a, b, c, d) = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
            return CGPoint(
                x: a * start.x + b * control1.x + c * control2.x + d * end.x,
                y: a * start.y + b * control1.y + c * control2.y + d * end.y
            )
        }

        /// Both coordinates only move one way along the curve, so a bisection finds it.
        func x(atY y: CGFloat) -> CGFloat {
            var (low, high): (CGFloat, CGFloat) = (0, 1)
            for _ in 0..<40 {
                let mid = (low + high) / 2
                if point(at: mid).y < y { low = mid } else { high = mid }
            }
            return point(at: (low + high) / 2).x
        }

        /// The y, walking up from the end, where the curve's x is `distance`
        /// from the end's x. Nil when the curve never gets that far.
        func y(whereXLeavesEndBy distance: CGFloat) -> CGFloat? {
            guard abs(start.x - end.x) >= distance else { return nil }
            var (low, high): (CGFloat, CGFloat) = (0, 1)
            for _ in 0..<40 {
                let mid = (low + high) / 2
                if abs(point(at: mid).x - end.x) >= distance { low = mid } else { high = mid }
            }
            return point(at: low).y
        }
    }

    /// How far the trunk's line must lie from the root's curve before it starts.
    static let trunkLineSeparation: CGFloat = 1.5

    /// The trunk's line on up past its dot into the root's row, for trunk
    /// commits the stack's base lacks. It starts where it leaves the root's
    /// curve, stops short of the root's glyph and never leaves the root's row.
    static func trunkContinuation(fromNode dot: CGRect, toRootNode root: CGRect, rootRowTop: CGFloat) -> Path {
        Path { path in
            path.move(to: CGPoint(x: dot.midX, y: trunkContinuationStart(fromNode: dot, toRootNode: root, rootRowTop: rootRowTop)))
            path.addLine(to: CGPoint(x: dot.midX, y: trunkContinuationTop(fromNode: dot, toRootNode: root, rootRowTop: rootRowTop)))
        }
    }

    static func trunkContinuationStart(fromNode dot: CGRect, toRootNode root: CGRect, rootRowTop: CGFloat) -> CGFloat {
        let dotTop = dot.minY - nodeGap
        let bend = Bend(
            from: CGPoint(x: root.midX, y: root.maxY + nodeGap),
            to: CGPoint(x: dot.midX, y: dotTop),
            joinY: dot.minY
        )
        let top = trunkContinuationTop(fromNode: dot, toRootNode: root, rootRowTop: rootRowTop)
        guard let separated = bend?.y(whereXLeavesEndBy: trunkLineSeparation) else { return dotTop }
        return min(dotTop, max(separated, top))
    }

    static func trunkContinuationTop(fromNode dot: CGRect, toRootNode root: CGRect, rootRowTop: CGFloat) -> CGFloat {
        min(dot.minY - nodeGap, max(root.maxY + nodeGap, rootRowTop))
    }

    /// The trunk's line gradient, in the lines' own coordinates: opaque up to
    /// halfway up the line, clear at its top. Nil when the line has no
    /// height, so it stays opaque.
    static func trunkFade(atX x: CGFloat, lineBottom: CGFloat, lineTop: CGFloat) -> (start: CGPoint, end: CGPoint)? {
        lineBottom > lineTop ? (CGPoint(x: x, y: (lineBottom + lineTop) / 2), CGPoint(x: x, y: lineTop)) : nil
    }
}

/// The Linear issues a stack's branches are for, and what a row does with them.
struct StackIssues {
    let issues: [String: InfoPaneLinkedWork.Issue]
    let issueIDs: [String: String]
    /// The issues each flipped branch names, which show under it.
    let flipped: [String: [InfoPaneLinkedWork.Issue]]
    let pins: [PullRequestReference]
    let unpin: (PullRequestReference) -> Void
    let expanded: Set<String>
    let linearActions: InfoPaneLinearActions
    let chip: (InfoPanePullRequestItem) -> LinkedRequestChip.Model
    /// A pull request's full rows at an indent.
    let requestRows: (InfoPanePullRequestItem, CGFloat) -> AnyView
    let toggle: (String) -> Void
}

/// The tab branch's stack inside the pull request section, drawn the way
/// `plume stack list` draws it: newest branches on top, a line through the
/// branches' pull request glyphs, each fork one lane right, and the trunk at
/// the bottom.
struct PullRequestStackGroup: View, ThemedView {
    @Environment(\.theme) var theme

    let stack: InfoPaneFacts.StackFacts
    /// The branch's own pull request, whose checks follow the current row.
    let branchItem: InfoPanePullRequestItem?
    /// Nil draws every branch as its own row.
    var issues: StackIssues?
    /// False where the section's own header already names the stack.
    var showsHeader = true
    @Binding var checksPopoverItemID: String?

    @Environment(\.chatLinkDirectory) private var linkDirectory
    @Environment(\.openSettings) private var openSettings
    @Environment(\.collapseLineHover) private var lineHover
    @State private var settings = AppSettings.shared

    var body: some View {
        if showsHeader {
            let isExpanded = settings.infoPaneStackExpanded
            InfoPaneBracketedSection(isExpanded: isExpanded, level: .nested) {
                header(isExpanded: isExpanded)
            } rows: {
                if isExpanded {
                    graph
                }
            }
        } else {
            graph
        }
    }

    private var foldScope: String { stack.commonDirectory ?? "" }

    private func header(isExpanded: Bool) -> some View {
        let toggle = {
            withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneStackExpanded.toggle() }
        }
        return Button(action: toggle) {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneHeaderIcon()
                Text("Stack")
                Image(systemName: StackGraphLayout.symbol)
                InfoPaneHeaderCount(count: stack.count)
                if !isExpanded, stack.needsRestackCount > 0 {
                    Image(systemName: StackGraphLayout.restackSymbol)
                        .help(StackGraphLayout.restackHelp(count: stack.needsRestackCount))
                }
                if stack.pullRequestsFailed {
                    StackLookupFailedMark(forge: stack.forge)
                }
                Spacer(minLength: 0)
            }
            .emphasis(.subtle)
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .plumeID(
            AccessibilityID.infoPaneStackToggle,
            value: ([isExpanded ? "expanded" : "collapsed"] + (stack.pullRequestsFailed ? ["lookup-failed"] : [])).joined(separator: " "),
            invoke: toggle
        )
    }

    private var graph: some View {
        let rows = stack.layout(
            openedBranches: settings.openedStackBranches(in: foldScope),
            issueIDs: issues?.issueIDs ?? [:],
            expandedIssues: issues?.expanded ?? []
        )
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 0) {
                    self.row(row)
                    if case .branch(let branch) = row.kind, branch.isCurrent {
                        checksRow(under: branch)
                            .padding(.leading, StackGraphLayout.nodeLeading(lane: row.lane))
                    }
                    if let issueID = row.issueID, row.parentID == nil {
                        ForEach(requestsOutsideStack(of: issueID, headedBy: rows.first { $0.lastBranchID == row.id }?.id)) {
                            issues?.requestRows($0, StackGraphLayout.nodeLeading(lane: row.lane))
                        }
                    }
                    if case .branch(let branch) = row.kind, let flipped = issues?.flipped[branch.name] {
                        flippedIssues(flipped, under: branch, graphRow: row)
                    }
                }
                .environment(\.infoPaneSuppressesRowWash, row.issueID.map { lineHover?.suppressesWash(for: $0) ?? false } ?? false)
                .overlay(alignment: .leading) { collapseLine(row) }
                .transformAnchorPreference(key: StackGraphAnchors.self, value: .bounds) { anchors, block in
                    anchors[row.id, default: StackGraphAnchors.Entry()].block = block
                }
                .padding(.bottom, rows.contains { $0.lastBranchID == row.id } ? InfoPaneLayout.expandedIssueSpacing : 0)
            }
        }
        // Above the rows, so a hover wash never hides a line.
        .overlayPreferenceValue(StackGraphAnchors.self) { anchors in
            StackGraphLines(
                rows: rows,
                anchors: anchors,
                isTrunkAhead: stack.isTrunkAhead,
                color: colors.foreground,
                opacity: colors.emphasis[.disabled]
            )
            if let issues {
                StackGraphHighlight(rows: rows, anchors: anchors)
                StackCollapseTargets(rows: rows, anchors: anchors, collapse: issues.toggle)
            }
        }
        .transformPreference(StackGraphAnchors.self) { $0 = [:] }
    }

    @ViewBuilder
    private func row(_ row: InfoPaneFacts.StackFacts.GraphRow) -> some View {
        switch row.kind {
        case .branch(let branch):
            StackBranchRow(row: branch, graphRow: row, forge: stack.forge, ignoredChecks: stack.ignoredChecks, unpin: unpin(branch))
        case .issue(let issueID, let branches, let isExpanded):
            if let issues, let linked = issues.issues[issueID] {
                IssueRow(
                    issue: linked.issue,
                    showsBubble: false,
                    actions: issues.linearActions,
                    requestForge: linked.forge,
                    otherRequests: linked.otherRequests,
                    graphRow: row
                )
                if !isExpanded {
                    LinkedRequestChips(
                        chips: branches.map(chip) + requestsOutsideStack(of: issueID, headedBy: row.id).map(issues.chip),
                        indent: StackGraphLayout.nodeLeading(lane: row.lane)
                    ) { issues.toggle(issueID) }
                }
            }
        case .fold(let branches):
            foldRow(branches, graphRow: row)
        case .foldHeader(let branches):
            foldHeaderRow(branches, graphRow: row)
        case .trunk(let name):
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                StackNode(graphRow: row) {
                    Circle()
                        .fill(colors.surface(.disabled))
                        .frame(width: StackGraphLayout.trunkNodeDiameter, height: StackGraphLayout.trunkNodeDiameter)
                }
                Text(name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .emphasis(.subtle)
                Spacer(minLength: Spacing.xxs)
            }
            .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
            .contentShape(Rectangle())
            .help("\(name), the trunk this stack is based on")
            .plumeID(
                AccessibilityID.infoPaneStackTrunkRow,
                label: name,
                value: ((stack.isTrunkAhead ? ["trunk-ahead"] : []) + ["lane=\(row.lane)"]).joined(separator: " ")
            )
        }
    }

    /// An issue heading several runs shows these under its first.
    private func requestsOutsideStack(of issueID: String, headedBy headerID: String?) -> [InfoPanePullRequestItem] {
        let first = stack.rows.first { issues?.issueIDs[$0.name] == issueID }
        guard let first, headerID == "issue:\(issueID):\(first.name)" else { return [] }
        return issues?.issues[issueID]?.pullRequests ?? []
    }

    private func chip(_ branch: InfoPaneFacts.StackFacts.Row) -> LinkedRequestChip.Model {
        LinkedRequestChip.Model(branch, stack: stack, menuEntries: branch.url.map {
            StackBranchRow.menuEntries(
                url: $0, forge: stack.forge, unpin: unpin(branch), directory: linkDirectory, openSettings: openSettings
            )
        } ?? [])
    }

    private func unpin(_ branch: InfoPaneFacts.StackFacts.Row) -> (() -> Void)? {
        guard let issues, let pin = issues.pins.first(where: { $0.matches(url: branch.pullRequest?.url) }) else { return nil }
        return { issues.unpin(pin) }
    }

    /// Over the graph's own line beside an expanded issue's branches.
    @ViewBuilder
    private func collapseLine(_ row: InfoPaneFacts.StackFacts.GraphRow) -> some View {
        if let issues, let issueID = row.issueID {
            IssueIndentLine(key: issueID, draws: false, highlights: false) { issues.toggle(issueID) }
                .padding(.leading, StackGraphLayout.nodeLeading(lane: row.lane - 1))
        }
    }

    /// A flipped branch's issues: chips, or rows beside its own line once
    /// expanded.
    @ViewBuilder
    private func flippedIssues(
        _ flipped: [InfoPaneLinkedWork.Issue],
        under branch: InfoPaneFacts.StackFacts.Row,
        graphRow: InfoPaneFacts.StackFacts.GraphRow
    ) -> some View {
        if let issues {
            let key = InfoPaneLinkedWork.stackExpansionKey(branch.name)
            let label = branch.pullRequest.map { stack.forge.requestNumberLabel($0.number) } ?? branch.name
            let leading = StackGraphLayout.nodeLeading(lane: graphRow.lane)
            if issues.expanded.contains(key) {
                ForEach(flipped) { linked in
                    IssueRow(
                        issue: linked.issue,
                        showsBubble: false,
                        actions: issues.linearActions,
                        otherRequests: linked.otherRequests,
                        indent: leading + InfoPaneLayout.nestedIndent
                    )
                    .environment(\.infoPaneSuppressesRowWash, lineHover?.suppressesWash(for: key) ?? false)
                    .overlay(alignment: .leading) {
                        IssueIndentLine(key: key, label: label, draws: false, highlights: false) { issues.toggle(key) }
                            .padding(.leading, leading)
                    }
                    .padding(.bottom, linked.id == flipped.last?.id ? InfoPaneLayout.expandedIssueSpacing : 0)
                }
            } else {
                LinkedIssueChips(issues: flipped, requestLabel: label, indent: leading, actions: issues.linearActions) { issues.toggle(key) }
            }
        }
    }

    /// The branch's own item when it names the row's pull request, else one
    /// built from the stack lookup's answer. `plume stack submit` pushes
    /// without setting an upstream, so `PullRequestStore` may have no item.
    static func checksItem(
        under row: InfoPaneFacts.StackFacts.Row,
        branchItem: InfoPanePullRequestItem?,
        stack: InfoPaneFacts.StackFacts
    ) -> InfoPanePullRequestItem? {
        if let branchItem, branchItem.url != nil, branchItem.url == row.url { return branchItem }
        guard let pullRequest = row.pullRequest else { return nil }
        let summary = PullRequestSummary(pullRequest, ignoredChecks: stack.ignoredChecks)
        return InfoPanePullRequestItem(
            id: "branch",
            role: .branch,
            number: pullRequest.number,
            summary: summary,
            url: row.url,
            reference: nil,
            forge: stack.forge,
            placeholderTitle: stack.forge.requestNumberLabel(pullRequest.number)
        )
    }

    @ViewBuilder
    private func checksRow(under branch: InfoPaneFacts.StackFacts.Row) -> some View {
        if let item = Self.checksItem(under: branch, branchItem: branchItem, stack: stack),
           let summary = item.summary, summary.state == .open, !summary.checkContexts.isEmpty {
            PullRequestChecksRow(
                item: item,
                summary: summary,
                aboveChips: issues.map {
                    $0.flipped[branch.name] != nil && !$0.expanded.contains(InfoPaneLinkedWork.stackExpansionKey(branch.name))
                } ?? false,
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
        let open = {
            withAnimation(InfoPaneLayout.sectionAnimation) { settings.openStackFold(rows.map(\.name), in: foldScope) }
        }
        let value = [String(rows.count)]
            + (needsRestack ? ["restack"] : [])
            + ["lane=\(graphRow.lane)"]
        return Button(action: open) {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                StackNode(graphRow: graphRow) {
                    Image(systemName: "ellipsis").foregroundStyle(colors.selection)
                }
                HStack(spacing: Spacing.xxs) {
                    Text("\(rows.count) more")
                    if needsRestack {
                        Image(systemName: StackGraphLayout.restackSymbol)
                            .help(StackGraphLayout.restackHelp(count: rows.count { $0.needsRestack }))
                    }
                }
                .emphasis(.subtle)
                Spacer(minLength: Spacing.xxs)
                LinkOpenIcon()
                    .frame(width: InfoPaneLayout.iconColumnWidth)
                    .hidden()
            }
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .help(rows.map(\.name).joined(separator: "\n"))
        .plumeID(AccessibilityID.infoPaneStackFoldRow, label: first, value: value.joined(separator: " "), invoke: open)
    }

    private func foldHeaderRow(_ rows: [InfoPaneFacts.StackFacts.Row], graphRow: InfoPaneFacts.StackFacts.GraphRow) -> some View {
        let fold = {
            withAnimation(InfoPaneLayout.sectionAnimation) { settings.closeStackFold(rows.map(\.name), in: foldScope) }
        }
        return Button(action: fold) {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                StackNode(graphRow: graphRow) {
                    Image(systemName: "chevron.up").foregroundStyle(colors.selection)
                }
                Text("Hide \(rows.count)")
                    .emphasis(.subtle)
                Spacer(minLength: Spacing.xxs)
            }
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .help("Fold \(rows.map(\.name).joined(separator: ", ")) again")
        .plumeID(
            AccessibilityID.infoPaneStackFoldRow,
            label: rows.first?.name ?? "",
            value: "open \(rows.count) lane=\(graphRow.lane)",
            invoke: fold
        )
    }
}

struct StackLookupFailedMark: View {
    let forge: ForgeKind

    var body: some View {
        Image(systemName: StackGraphLayout.lookupFailedSymbol)
            .help("Couldn't load \(forge.requestNoun) status for this stack, so a branch may have one it doesn't show")
    }
}

/// The bounds of each row's node glyph, and of the row with anything under
/// it, such as the current branch's checks.
struct StackGraphAnchors: PreferenceKey {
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

/// The lines between the nodes, each stopping short of the glyphs it joins.
/// Lines into or out of a fold row are dashed, for the branches it hides,
/// and so is the trunk's line above its dot.
///
/// Every line strokes in opaque `color` within one layer drawn at `opacity`,
/// so where lines overlap they don't darken, and the trunk's line fades from
/// exactly the other lines' strength.
struct StackGraphLines: View {
    let rows: [InfoPaneFacts.StackFacts.GraphRow]
    let anchors: [String: StackGraphAnchors.Entry]
    let isTrunkAhead: Bool
    let color: Color
    let opacity: Double

    var body: some View {
        GeometryReader { proxy in
            let edges = edges(in: proxy)
            Canvas { context, _ in
                context.drawLayer { layer in
                    layer.opacity = opacity
                    // A round cap adds half the line width to each end of a dash.
                    let dash = StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 3])
                    layer.stroke(edges.solid, with: .color(color), style: StrokeStyle(lineWidth: 1, lineCap: .round))
                    layer.stroke(edges.dashed, with: .color(color), style: dash)
                    if let line = edges.trunkLine {
                        layer.stroke(line.path, with: line.shading(color), style: dash)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func edges(in proxy: GeometryProxy) -> (solid: Path, dashed: Path, trunkLine: TrunkLine?) {
        var solid = Path()
        var dashed = Path()
        let folds = Set(rows.filter { if case .fold = $0.kind { true } else { false } }.map(\.id))
        let trunkID = rows.first { if case .trunk = $0.kind { true } else { false } }?.id
        var trunkLine: TrunkLine?
        if isTrunkAhead, let trunkID, let dot = anchors[trunkID]?.node,
           let rootRow = rows.first(where: { $0.parentID == trunkID }),
           let rootNode = anchors[rootRow.id]?.node, let rootBlock = anchors[rootRow.id]?.block {
            let (dotRect, rowRect) = (proxy[dot], proxy[rootBlock])
            let rootRect = bendNode(of: rootRow, node: proxy[rootNode], joinY: dotRect.minY)
            let top = StackGraphLayout.trunkContinuationTop(fromNode: dotRect, toRootNode: rootRect, rootRowTop: rowRect.minY)
            let bottom = StackGraphLayout.trunkContinuationStart(fromNode: dotRect, toRootNode: rootRect, rootRowTop: rowRect.minY)
            trunkLine = TrunkLine(
                path: StackGraphLayout.trunkContinuation(fromNode: dotRect, toRootNode: rootRect, rootRowTop: rowRect.minY),
                fade: StackGraphLayout.trunkFade(atX: dotRect.midX, lineBottom: bottom, lineTop: top)
            )
        }
        for row in rows {
            guard let parentID = row.parentID,
                  let node = anchors[row.id]?.node,
                  let parentNode = anchors[parentID]?.node,
                  let block = anchors[row.lastBranchID ?? row.id]?.block
            else { continue }
            let joinY = parentID == trunkID ? proxy[parentNode].minY : proxy[block].maxY
            let bendNode = bendNode(of: row, node: proxy[node], joinY: joinY)
            var edge = StackGraphLayout.edge(fromNode: bendNode, toNode: proxy[parentNode], joinY: joinY)
            if bendNode != proxy[node] {
                edge.move(to: CGPoint(x: bendNode.midX, y: proxy[node].maxY + StackGraphLayout.nodeGap))
                edge.addLine(to: CGPoint(x: bendNode.midX, y: bendNode.maxY + StackGraphLayout.nodeGap))
            }
            if folds.contains(row.id) || folds.contains(parentID) {
                dashed.addPath(edge)
            } else {
                solid.addPath(edge)
            }
        }
        return (solid, dashed, trunkLine)
    }

    /// An issue's line runs straight down past its chips or branches before
    /// it bends, so the bend starts from a node stretched that far.
    private func bendNode(of row: InfoPaneFacts.StackFacts.GraphRow, node: CGRect, joinY: CGFloat) -> CGRect {
        Self.bendNode(of: row, node: node, joinY: joinY)
    }

    fileprivate static func bendNode(of row: InfoPaneFacts.StackFacts.GraphRow, node: CGRect, joinY: CGFloat) -> CGRect {
        guard case .issue = row.kind else { return node }
        let bottom = joinY - StackGraphLayout.issueBendHeight - StackGraphLayout.nodeGap
        return bottom > node.maxY ? CGRect(x: node.minX, y: node.minY, width: node.width, height: bottom - node.minY) : node
    }

    struct HighlightSegment: Identifiable {
        let id: String
        let key: String
        let x: CGFloat
        let top: CGFloat
        let bottom: CGFloat
        /// In the segment's own coordinates, `x` across and `top` down.
        var bend: StackGraphLayout.Bend?
    }

    /// The lengths of every collapse line in the stack: an expanded issue's
    /// line beside its branches, the line through them, and a flipped
    /// branch's own line beside its issues, each on round its bend.
    static func highlightSegments(
        rows: [InfoPaneFacts.StackFacts.GraphRow],
        nodeRect: (String) -> CGRect?,
        blockRect: (String) -> CGRect?
    ) -> [HighlightSegment] {
        var segments: [HighlightSegment] = []
        func add(
            _ row: InfoPaneFacts.StackFacts.GraphRow, key: String, x: CGFloat, from top: CGFloat, to bottom: CGFloat,
            bend: StackGraphLayout.Bend? = nil
        ) {
            guard bottom > top else { return }
            segments.append(HighlightSegment(id: "\(row.id):\(key)", key: key, x: x, top: top, bottom: bottom, bend: bend))
        }
        let gap = StackGraphLayout.nodeGap
        let trunkID = rows.first { if case .trunk = $0.kind { true } else { false } }?.id
        /// The bend of `row`'s line to its parent, turning off at `bendTop`,
        /// in the coordinates of a segment on `node`'s lane starting at `top`.
        func bend(
            of row: InfoPaneFacts.StackFacts.GraphRow, node: CGRect, top: CGFloat, bendTop: CGFloat, joinY: CGFloat
        ) -> StackGraphLayout.Bend? {
            guard let parent = row.parentID.flatMap(nodeRect) else { return nil }
            return StackGraphLayout.Bend(
                from: CGPoint(x: 0, y: bendTop - top),
                to: CGPoint(x: parent.midX - node.midX, y: parent.minY - gap - top),
                joinY: joinY - top
            )
        }
        func joinY(of parentID: String, under block: CGRect) -> CGFloat {
            parentID == trunkID ? nodeRect(parentID)?.minY ?? block.maxY : block.maxY
        }
        for row in rows {
            guard let node = nodeRect(row.id) else { continue }
            switch row.kind {
            case .issue(let id, _, isExpanded: true):
                guard let parentID = row.parentID, nodeRect(parentID) != nil,
                      let block = blockRect(row.lastBranchID ?? row.id) else { continue }
                let joinY = joinY(of: parentID, under: block)
                let top = node.maxY + gap
                let bendTop = bendNode(of: row, node: node, joinY: joinY).maxY + gap
                let turn = bend(of: row, node: node, top: top, bendTop: bendTop, joinY: joinY)
                // Straight on, it lights as far as the last branch's rows reach, which is what a click collapses.
                add(row, key: id, x: node.midX, from: top, to: turn.map { top + $0.end.y } ?? joinY, bend: turn)
            case .branch(let branch):
                if let issueID = row.issueID, let parentID = row.parentID, let parent = nodeRect(parentID) {
                    add(row, key: issueID, x: node.midX, from: node.maxY + gap, to: parent.minY - gap)
                }
                let flippedKey = InfoPaneLinkedWork.stackExpansionKey(branch.name)
                if flippedKey != row.issueID, let block = blockRect(row.id) {
                    let top = node.maxY + gap
                    let turn = row.parentID.flatMap { parentID in
                        bend(of: row, node: node, top: top, bendTop: top, joinY: joinY(of: parentID, under: block))
                    }
                    add(row, key: flippedKey, x: node.midX, from: top, to: turn.map { top + $0.end.y } ?? block.maxY, bend: turn)
                }
            default:
                break
            }
        }
        return segments
    }

    private struct TrunkLine {
        let path: Path
        let fade: (start: CGPoint, end: CGPoint)?

        func shading(_ color: Color) -> GraphicsContext.Shading {
            guard let fade else { return .color(color) }
            return .linearGradient(Gradient(colors: [color, color.opacity(0)]), startPoint: fade.start, endPoint: fade.end)
        }
    }
}

/// The stack's lengths of the collapse lines, which light like an
/// `IssueIndentLine`.
private struct StackGraphHighlight: View {
    let rows: [InfoPaneFacts.StackFacts.GraphRow]
    let anchors: [String: StackGraphAnchors.Entry]

    var body: some View {
        GeometryReader { proxy in
            let segments = StackGraphLines.highlightSegments(
                rows: rows,
                nodeRect: { id in anchors[id]?.node.map { proxy[$0] } },
                blockRect: { id in anchors[id]?.block.map { proxy[$0] } }
            )
            ForEach(segments) { segment in
                CollapseLineStroke(key: segment.key, draws: false, bend: segment.bend)
                    .frame(width: 1, height: segment.bottom - segment.top)
                    .position(x: segment.x, y: (segment.top + segment.bottom) / 2)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Click targets over the line through an expanded issue's branches, one
/// between each pair of nodes, so a click on a node still opens its pull
/// request.
private struct StackCollapseTargets: View {
    let rows: [InfoPaneFacts.StackFacts.GraphRow]
    let anchors: [String: StackGraphAnchors.Entry]
    let collapse: (String) -> Void

    private struct Target: Identifiable {
        let id: String
        let branch: String
        let issueID: String
        let rect: CGRect
    }

    var body: some View {
        GeometryReader { proxy in
            ForEach(targets(in: proxy)) { target in
                Button { collapse(target.issueID) } label: {
                    Color.clear.contentShape(.rect)
                }
                .buttonStyle(.plain)
                .frame(width: target.rect.width, height: target.rect.height)
                .modifier(CollapseLineHoverTarget(key: target.issueID))
                .help("Collapse")
                .plumeID(AccessibilityID.infoPaneLinksStackLine, label: target.branch, value: target.issueID, invoke: {
                    collapse(target.issueID)
                })
                .position(x: target.rect.midX, y: target.rect.midY)
            }
        }
    }

    private func targets(in proxy: GeometryProxy) -> [Target] {
        let gap = StackGraphLayout.nodeGap
        return rows.compactMap { row in
            guard let issueID = row.issueID, case .branch(let branch) = row.kind, let parentID = row.parentID,
                  let node = anchors[row.id]?.node, let parentNode = anchors[parentID]?.node else { return nil }
            let (top, bottom) = (proxy[node].maxY + gap, proxy[parentNode].minY - gap)
            guard bottom > top else { return nil }
            let width = max(StackGraphLayout.laneStep, InfoPaneLayout.nestedIndent)
            return Target(
                id: row.id,
                branch: branch.name,
                issueID: issueID,
                rect: CGRect(x: proxy[node].midX - width / 2, y: top, width: width, height: bottom - top)
            )
        }
    }
}

/// A row's node on its lane: empty lanes before it, then its glyph in a
/// lane-wide column. The trunk's dot sits at the column's leading edge.
struct StackNode<Glyph: View>: View {
    let graphRow: InfoPaneFacts.StackFacts.GraphRow
    @ViewBuilder let glyph: Glyph

    var body: some View {
        glyph
            .anchorPreference(key: StackGraphAnchors.self, value: .bounds) { [graphRow.id: StackGraphAnchors.Entry(node: $0)] }
            .frame(width: StackGraphLayout.laneWidth, alignment: graphRow.lane == 0 ? .leading : .center)
            .padding(.leading, StackGraphLayout.nodeLeading(lane: graphRow.lane))
    }
}

/// One branch of the stack, on two lines like the other pull request rows:
/// its pull request's state as its node on its lane, or a dot without one, the name and markers
/// for what needs doing, then the pull request's number under it.
private struct StackBranchRow: View {
    @Environment(\.chatLinkDirectory) private var linkDirectory
    @Environment(\.infoPaneRowsMovedAt) private var rowsMovedAt
    @Environment(\.openSettings) private var openSettings

    let row: InfoPaneFacts.StackFacts.Row
    let graphRow: InfoPaneFacts.StackFacts.GraphRow
    let forge: ForgeKind
    let ignoredChecks: Set<String>
    /// Set when the user also pinned its pull request.
    var unpin: (() -> Void)?

    @State private var isHoveringMenu = false

    var body: some View {
        if let url = row.url {
            let open = {
                guard RowsMovedGuard.allowsActivation(rowsMovedAt: rowsMovedAt) else { return }
                ChatLinkOpener.open(.web(url), directory: linkDirectory)
            }
            Button(action: open) { content(opens: true) }
                .buttonStyle(InfoPaneRowButtonStyle(suppressesWash: isHoveringMenu))
                .contextMenu { RowMenuItems(entries: menuEntries(url: url)) }
                .help(help)
                .plumeID(AccessibilityID.infoPaneStackRow, label: row.name, value: value, invoke: open)
                .overlay(alignment: .bottomTrailing) { actionsMenu(url: url) }
        } else {
            content(opens: false)
                .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
                .contentShape(Rectangle())
                .help(help)
                .plumeID(AccessibilityID.infoPaneStackRow, label: row.name, value: value)
                .disabled(true)
        }
    }

    private var title: String { row.pullRequest?.title ?? row.name }

    private func content(opens: Bool) -> some View {
        HStack(alignment: .stackRowFirstLine, spacing: InfoPaneLayout.columnSpacing) {
            StackNode(graphRow: graphRow) { glyph }
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                HStack(spacing: Spacing.xxs) {
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(title == row.name ? .middle : .tail)
                        .fontWeight(row.isCurrent ? .semibold : nil)
                        .emphasis(row.isCurrent ? .primary : .secondary)
                    if row.needsRestack {
                        Image(systemName: StackGraphLayout.restackSymbol)
                            .emphasis(.subtle)
                            .help(StackGraphLayout.restackRowHelp)
                    }
                }
                .alignmentGuide(.stackRowFirstLine) { $0[VerticalAlignment.center] }
                if let lines = PullRequestDetailLines.lines(for: row) {
                    PullRequestDetailLines(lines: lines, statusGlyph: checksGlyph)
                } else {
                    Text("No \(forge.requestNoun)")
                        .lineLimit(1)
                        .emphasis(.disabled)
                }
            }
            Spacer(minLength: Spacing.xxs)
            LinkOpenIcon()
                .frame(width: InfoPaneLayout.iconColumnWidth)
                .opacity(opens ? 1 : 0)
        }
    }

    private func actionsMenu(url: URL) -> some View {
        let entries = menuEntries(url: url)
        return Menu { RowMenuItems(entries: entries) } label: {
            RowMenuLabel(isHovering: isHoveringMenu)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(Emphasis.subtle.textHierarchy)
        .plumeHover { isHoveringMenu = $0 }
        .padding(-OverlaidControlWash.inset)
        .padding(.bottom, InfoPaneLayout.rowVerticalPadding)
        .help("\(forge.requestNoun.capitalized) Actions")
        .plumeID(AccessibilityID.infoPaneStackRowMenu, label: row.name, invoke: { RowMenu.popUp(entries) })
        .background { RowMenuItemRegistrations(entries: entries, label: row.name) }
    }

    @ViewBuilder
    private var glyph: some View {
        if let pullRequest = row.pullRequest {
            PullRequestGlyphImage(glyph: PullRequestRowContent.leadingWithoutChecks(PullRequestSummary(pullRequest)))
        } else {
            Circle()
                .fill(Emphasis.primary.textHierarchy)
                .frame(width: StackGraphLayout.trunkNodeDiameter, height: StackGraphLayout.trunkNodeDiameter)
        }
    }

    private func menuEntries(url: URL) -> [RowMenu.Entry] {
        Self.menuEntries(url: url, forge: forge, unpin: unpin, directory: linkDirectory, openSettings: openSettings)
    }

    static func menuEntries(
        url: URL,
        forge: ForgeKind,
        unpin: (() -> Void)?,
        directory: URL?,
        openSettings: OpenSettingsAction
    ) -> [RowMenu.Entry] {
        let entries = PullRequestMenuEntries.opening(
            url: url, reference: nil, forge: forge, directory: directory, openSettings: openSettings
        )
        guard let unpin else { return entries }
        return entries + [
            .divider,
            .action(
                "Unpin from Conversation", AccessibilityID.infoPaneLinkedPullRequestUnpinButton, isEnabled: true, perform: unpin
            ),
        ]
    }

    private var checksGlyph: PullRequestGlyph? {
        PullRequestDetailLines.checksGlyph(for: row, ignoredChecks: ignoredChecks)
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
    /// its checks when the row shows them, `restack` when it applies, then
    /// the row's lane.
    private var value: String {
        var words: [String] = []
        if row.isCurrent { words.append("current") }
        if let pullRequest = row.pullRequest, let stateWord {
            words.append("\(forge.requestNumberLabel(pullRequest.number)) \(stateWord)")
        } else {
            words.append("no-pr")
        }
        if let checksGlyph { words.append(checksGlyph.label.replacingOccurrences(of: " ", with: "-")) }
        if row.needsRestack { words.append("restack") }
        words.append("lane=\(graphRow.lane)")
        return words.joined(separator: " ")
    }
}

private extension VerticalAlignment {
    /// The middle of a stack row's first line, where its node and open mark sit.
    enum StackRowFirstLine: AlignmentID {
        static func defaultValue(in dimensions: ViewDimensions) -> CGFloat {
            dimensions[VerticalAlignment.center]
        }
    }

    static let stackRowFirstLine = VerticalAlignment(StackRowFirstLine.self)
}
