import SwiftUI

/// The line through a stack's icons in a task row: solid between two
/// branches, dotted where it passes hidden ones, each fork bending into its
/// parent's lane. Each line draws the pieces that cross it, so they move and
/// fade with it.
nonisolated enum SidebarStackGraph {
    /// How far right each fork's icon sits.
    static let laneStep: CGFloat = 10
    static let nodeGap: CGFloat = 1.5
    /// Around a checked-out line's icons, which its lines stop short of.
    static let currentOutset: CGFloat = 2
    static let lineWidth: CGFloat = 1
    static let dotDiameter: CGFloat = 1.5
    static let dotPitch: CGFloat = 3
    /// Between a stub of hidden branches and the line above, which it doesn't join.
    static let stubGap: CGFloat = 3

    /// Extra height a line takes so the graph above and below its icon reads.
    /// A chip row already leaves enough below.
    static func room(for place: SidebarStackPlace, hasChipRow: Bool) -> (above: CGFloat, below: CGFloat) {
        // The outset hides as much of a stub as it covers.
        let stub: CGFloat = 5 + (place.isCurrent ? currentOutset : 0)
        let above = place.hasHiddenAbove ? stub + stubGap : 0
        guard let edge = place.edge else { return (above, 0) }
        if edge.runsUp { return (max(above, edge.isDotted || edge.bends ? 5 : 2), 0) }
        guard !hasChipRow else { return (above, 0) }
        if edge.end == .belowLastLine { return (above, stub) }
        return (above, edge.isDotted || edge.bends ? 5 : 2)
    }

    /// What a circle symbol draws in its cell.
    @MainActor static func ring(in cell: CGRect) -> CGRect {
        let diameter = cell.width * LinearProgressGlyphMetrics.ringShareOfBox
        return CGRect(x: cell.midX - diameter / 2, y: cell.midY - diameter / 2, width: diameter, height: diameter)
    }

    /// Dots evenly along `points`, as near `dotPitch` apart as leaves none
    /// short of the end. `includesEnd` is false where the next line's first
    /// dot sits there.
    static func dots(along points: [CGPoint], includesEnd: Bool) -> [CGPoint] {
        let lengths = zip(points, points.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        let length = lengths.reduce(0, +)
        guard length > 0 else { return [] }
        let count = max(1, Int((length / dotPitch).rounded()))
        var (segment, passed) = (0, CGFloat(0))
        return (0..<(includesEnd ? count + 1 : count)).map { index in
            let distance = length * CGFloat(index) / CGFloat(count)
            while segment < lengths.count - 1, passed + lengths[segment] < distance {
                passed += lengths[segment]
                segment += 1
            }
            let share = lengths[segment] > 0 ? min(1, (distance - passed) / lengths[segment]) : 0
            let (from, to) = (points[segment], points[segment + 1])
            return CGPoint(x: from.x + (to.x - from.x) * share, y: from.y + (to.y - from.y) * share)
        }
    }
}

/// One piece of the graph, in the coordinates of the line that draws it.
nonisolated struct SidebarStackPieceShape: Shape {
    let piece: SidebarStackPlace.Piece
    let lane: Int
    let isCurrent: Bool
    /// The front icon's ring.
    let icon: CGRect
    /// The line's extent, with the room it takes for the graph.
    let top: CGFloat
    let bottom: CGFloat
    /// The space down to the next line, which a piece that goes on fills.
    let spacing: CGFloat

    private var end: CGFloat { piece.ends ? bottom : bottom + spacing }

    /// Down the page.
    var points: [CGPoint] {
        let x = icon.midX + CGFloat(piece.lane - lane) * SidebarStackGraph.laneStep
        let gap = SidebarStackGraph.nodeGap + (isCurrent ? SidebarStackGraph.currentOutset : 0)
        switch piece.span {
        case .through:
            return down(from: CGPoint(x: x, y: top), to: CGPoint(x: x, y: end))
        case .above:
            let start = CGPoint(x: x, y: piece.ends ? top + SidebarStackGraph.stubGap : top)
            return down(from: start, to: CGPoint(x: icon.midX, y: icon.minY - gap))
        case .below:
            return down(from: CGPoint(x: icon.midX, y: icon.maxY + gap), to: CGPoint(x: x, y: end))
        }
    }

    /// Where a piece that leaves the stack is at full strength and where it
    /// is clear, one dot past its last.
    var fade: (start: CGFloat, end: CGFloat)? {
        guard piece.fades, let first = points.first, let last = points.last else { return nil }
        return piece.span == .above
            ? (last.y, first.y - SidebarStackGraph.dotPitch)
            : (first.y, last.y + SidebarStackGraph.dotPitch)
    }

    private func down(from start: CGPoint, to end: CGPoint) -> [CGPoint] {
        guard end.y > start.y else { return [] }
        guard let bend = StackGraphLayout.Bend(from: start, to: end, joinY: min(end.y, bottom)) else { return [start, end] }
        let curve = stride(from: 0, through: 1, by: 1.0 / 24).map { bend.point(at: $0) }
        return bend.end.y < end.y ? curve + [end] : curve
    }

    func path(in rect: CGRect) -> Path {
        let points = points
        guard points.count > 1 else { return Path() }
        guard piece.isDotted else {
            return Path { $0.addLines(points) }.strokedPath(StrokeStyle(lineWidth: SidebarStackGraph.lineWidth, lineJoin: .round))
        }
        let diameter = SidebarStackGraph.dotDiameter
        return Path { path in
            for dot in SidebarStackGraph.dots(along: points, includesEnd: piece.ends || piece.span == .above) {
                path.addEllipse(in: CGRect(x: dot.x - diameter / 2, y: dot.y - diameter / 2, width: diameter, height: diameter))
            }
        }
    }
}

/// Where a line's front icon is, as its leading icons report it.
struct SidebarStackNodeAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

private struct SidebarStackPieces: View, ThemedView {
    /// Told apart by the lines it joins, so one to a new line arrives with it.
    private struct DrawnPiece: Identifiable {
        struct ID: Hashable {
            var span: SidebarStackPlace.Piece.Span
            var lane: Int
            var isDotted: Bool
            var ends: Bool
            var child: String
            var parent: String?
        }

        let id: ID
        let piece: SidebarStackPlace.Piece
    }

    let place: SidebarStackPlace
    let lineID: (Int) -> String
    let room: (above: CGFloat, below: CGFloat)
    let node: Anchor<CGRect>
    /// How much of its move the line has yet to make.
    let travel: RowLineTravel
    let spacing: CGFloat
    @Environment(\.theme) var theme
    @Environment(\.rowLineChange) private var change

    var body: some View {
        GeometryReader { proxy in
            let (top, bottom) = (-room.above - travel.top, proxy.size.height + room.below - travel.bottom)
            ZStack {
                ForEach(drawnPieces) { drawn in
                    let shape = SidebarStackPieceShape(
                        piece: drawn.piece, lane: place.lane, isCurrent: place.isCurrent,
                        icon: SidebarStackGraph.ring(in: proxy[node]), top: top, bottom: bottom, spacing: spacing
                    )
                    shape
                        .fill(style(of: shape, height: proxy.size.height))
                        .transition(.rowLine(change))
                }
            }
            // A leaving piece goes on moving with its line.
            .geometryGroup()
            // One layer, so pieces that overlap draw no darker than one.
            .compositingGroup()
            .opacity(colors.emphasis[.disabled])
        }
        .allowsHitTesting(false)
    }

    private func style(of shape: SidebarStackPieceShape, height: CGFloat) -> AnyShapeStyle {
        guard let fade = shape.fade, height > 0 else { return AnyShapeStyle(colors.foreground) }
        return AnyShapeStyle(LinearGradient(
            colors: [colors.foreground, colors.foreground.opacity(0)],
            startPoint: UnitPoint(x: 0, y: fade.start / height),
            endPoint: UnitPoint(x: 0, y: fade.end / height)
        ))
    }

    private var drawnPieces: [DrawnPiece] {
        place.pieces.map { piece in
            DrawnPiece(
                id: DrawnPiece.ID(
                    span: piece.span, lane: piece.lane, isDotted: piece.isDotted, ends: piece.ends,
                    child: lineID(piece.child), parent: piece.parent.map(lineID)
                ),
                piece: piece
            )
        }
    }
}

private struct SidebarStackMember: ViewModifier {
    let place: SidebarStackPlace
    let hasChipRow: Bool
    let spacing: CGFloat
    let lineID: (Int) -> String

    func body(content: Content) -> some View {
        let room = SidebarStackGraph.room(for: place, hasChipRow: hasChipRow)
        content
            .modifier(RowLineSlide(room: room) { node, travel in
                if let node {
                    SidebarStackPieces(place: place, lineID: lineID, room: room, node: node, travel: travel, spacing: spacing)
                }
            })
            .padding(.leading, CGFloat(place.lane - 1) * SidebarStackGraph.laneStep)
            .padding(.top, room.above)
            .padding(.bottom, room.below)
    }
}

extension View {
    /// Slides a line, placed in its stack's lane with its share of the
    /// stack's graph if it is in one. `lineID` names the line so many
    /// lines below this one, and `spacing` separates the two.
    func sidebarStackMember(_ place: SidebarStackPlace?, hasChipRow: Bool, spacing: CGFloat, lineID: @escaping (Int) -> String) -> some View {
        modifier(SidebarStackMember(place: place ?? SidebarStackPlace(), hasChipRow: hasChipRow, spacing: spacing, lineID: lineID))
    }
}
