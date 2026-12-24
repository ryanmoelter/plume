import SwiftUI

/// A stack line's place, front icon and extent, by its index in the row.
struct SidebarStackAnchors: PreferenceKey {
    struct Entry {
        var place: SidebarStackPlace
        /// The cell of the front icon.
        var node: Anchor<CGRect>
        var block: Anchor<CGRect>
        var visibility: CGFloat = 1
    }

    static let defaultValue: [Int: Entry] = [:]

    static func reduce(value: inout [Int: Entry], nextValue: () -> [Int: Entry]) {
        value.merge(nextValue()) { existing, _ in existing }
    }
}

/// The line through a stack's icons in a task row: solid between two
/// branches, dotted where it passes hidden ones, each fork bending into its
/// parent's lane.
enum SidebarStackGraph {
    /// How far right each fork's icon sits.
    static let laneStep: CGFloat = 10
    static let nodeGap: CGFloat = 1.5
    /// Around a checked-out line's icons, which its lines stop short of.
    static let currentOutset: CGFloat = 2

    /// Extra height a line takes so the graph above and below its icon reads.
    /// A chip row already leaves enough below.
    static func room(for place: SidebarStackPlace, hasChipRow: Bool) -> (above: CGFloat, below: CGFloat) {
        let above: CGFloat = place.hasHiddenAbove ? 5 : 0
        if let edge = place.edge, edge.runsUp { return (max(above, edge.isDotted || edge.bends ? 5 : 2), 0) }
        guard let edge = place.edge, !hasChipRow else { return (above, 0) }
        return (above, edge.isDotted || edge.bends ? 5 : 2)
    }

    /// One dash is a dot: no length, and the round cap draws it.
    static let dots = StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [0, 3])

    /// What a circle symbol draws in its cell.
    static func ring(in cell: CGRect) -> CGRect {
        let diameter = cell.width * LinearProgressGlyphMetrics.ringShareOfBox
        return CGRect(x: cell.midX - diameter / 2, y: cell.midY - diameter / 2, width: diameter, height: diameter)
    }

    /// A line's own edges, in the row's coordinates.
    struct Edges {
        var solid = Path()
        var dotted = Path()
    }

    struct Node {
        var place: SidebarStackPlace
        var icon: CGRect
        var block: CGRect

        /// Lane 1's center, whatever lane the icon is in.
        var trunkX: CGFloat { icon.midX - CGFloat(place.lane - 1) * laneStep }
        var gap: CGFloat { nodeGap + (place.isCurrent ? currentOutset : 0) }
    }

    /// The edges leaving the node at `index`, among the row's `nodes`.
    static func edges(from index: Int, nodes: [Int: Node]) -> Edges {
        var edges = Edges()
        guard let node = nodes[index] else { return edges }
        let top = node.icon.minY - node.gap
        if node.place.hasHiddenAbove, node.block.minY < top {
            // From the icon out, so a dot always sits next to it.
            edges.dotted.move(to: CGPoint(x: node.icon.midX, y: top))
            edges.dotted.addLine(to: CGPoint(x: node.icon.midX, y: node.block.minY))
        }
        guard let edge = node.place.edge else { return edges }
        if edge.runsUp {
            guard case .line(let offset) = edge.end, let parent = nodes[index + offset] else { return edges }
            let start = CGPoint(x: node.icon.midX, y: top)
            let end = CGPoint(x: parent.icon.midX, y: parent.icon.maxY + parent.gap)
            guard end.y < start.y else { return edges }
            let flip = CGAffineTransform(scaleX: 1, y: -1)
            let path = StackGraphLayout.edge(from: start.applying(flip), to: end.applying(flip), joinY: -node.block.minY).applying(flip)
            if edge.isDotted { edges.dotted.addPath(path) } else { edges.solid.addPath(path) }
            return edges
        }
        let start = CGPoint(x: node.icon.midX, y: node.icon.maxY + node.gap)
        let end: CGPoint
        switch edge.end {
        case .line(let offset):
            guard let parent = nodes[index + offset] else { return edges }
            end = CGPoint(x: parent.icon.midX, y: parent.icon.minY - parent.gap)
        case .belowLastLine:
            var last = index
            while nodes[last + 1] != nil { last += 1 }
            end = CGPoint(x: node.trunkX, y: nodes[last]?.block.maxY ?? node.block.maxY)
        }
        guard end.y > start.y else { return edges }
        // The parent's lane already has a line down it, whose dots a second
        // set would fill in.
        let stop = edge.isDotted && edge.bends ? CGPoint(x: end.x, y: min(end.y, node.block.maxY)) : end
        let path = StackGraphLayout.edge(from: start, to: stop, joinY: node.block.maxY)
        if edge.isDotted { edges.dotted.addPath(path) } else { edges.solid.addPath(path) }
        return edges
    }

    /// Strokes opaque lines into one layer at `opacity`, so where edges
    /// overlap they don't darken, and a solid one clears the dots it covers.
    static func draw(_ edges: [(edges: Edges, visibility: CGFloat)], color: Color, opacity: Double, in context: GraphicsContext) {
        var context = context
        context.opacity = opacity
        context.drawLayer { layer in
            for (edges, visibility) in edges {
                layer.stroke(edges.dotted, with: .color(color.opacity(visibility)), style: dots)
            }
            layer.blendMode = .destinationOut
            for (edges, visibility) in edges {
                layer.stroke(edges.solid, with: .color(.black.opacity(visibility)), style: StrokeStyle(lineWidth: dots.lineWidth + 1))
            }
            layer.blendMode = .normal
            for (edges, visibility) in edges {
                layer.stroke(edges.solid, with: .color(color.opacity(visibility)), style: StrokeStyle(lineWidth: 1, lineCap: .round))
            }
        }
    }
}

private struct SidebarStackLines: View, ThemedView {
    @Environment(\.theme) var theme
    let entries: [Int: SidebarStackAnchors.Entry]

    var body: some View {
        GeometryReader { proxy in
            let nodes = entries.mapValues {
                SidebarStackGraph.Node(place: $0.place, icon: SidebarStackGraph.ring(in: proxy[$0.node]), block: proxy[$0.block])
            }
            Canvas { context, _ in
                SidebarStackGraph.draw(
                    nodes.keys.sorted().map { (SidebarStackGraph.edges(from: $0, nodes: nodes), visibility(of: $0)) },
                    color: colors.foreground,
                    opacity: colors.emphasis[.disabled],
                    in: context
                )
            }
        }
        .allowsHitTesting(false)
    }

    /// An edge shows no more than the lines it joins.
    private func visibility(of index: Int) -> CGFloat {
        guard let entry = entries[index] else { return 0 }
        guard case .line(let offset) = entry.place.edge?.end, let parent = entries[index + offset] else { return entry.visibility }
        return min(entry.visibility, parent.visibility)
    }
}

/// Where a line's front icon is, as its leading icons report it.
struct SidebarStackNodeAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

private struct SidebarStackMember: ViewModifier {
    let place: SidebarStackPlace
    let hasChipRow: Bool
    let index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let room = SidebarStackGraph.room(for: place, hasChipRow: hasChipRow)
        content
            .padding(.leading, CGFloat(place.lane - 1) * SidebarStackGraph.laneStep)
            .animation(reduceMotion ? nil : RowLineMotion.animation) {
                $0.padding(.top, room.above).padding(.bottom, room.below)
            }
            .overlayPreferenceValue(SidebarStackNodeAnchor.self) { node in
                if let node {
                    Color.clear.anchorPreference(key: SidebarStackAnchors.self, value: .bounds) { block in
                        [index: SidebarStackAnchors.Entry(place: place, node: node, block: block)]
                    }
                }
            }
    }
}

extension View {
    /// Places a line in its stack's lane and reports it to `sidebarStackLines`.
    @ViewBuilder
    func sidebarStackMember(_ place: SidebarStackPlace?, hasChipRow: Bool, at index: Int) -> some View {
        if let place {
            modifier(SidebarStackMember(place: place, hasChipRow: hasChipRow, index: index))
        } else {
            self
        }
    }

    /// Draws the graph of the stacks reported inside this view.
    func sidebarStackLines() -> some View {
        overlayPreferenceValue(SidebarStackAnchors.self) { entries in
            if !entries.isEmpty { SidebarStackLines(entries: entries) }
        }
        .transformPreference(SidebarStackAnchors.self) { $0 = [:] }
    }
}
