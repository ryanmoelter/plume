import SwiftUI

/// How a sidebar row's lines arrive and leave.
///
/// A line that leaves fades out where it was while the row grows, if it has
/// to. An arriving line then fades in at its final place, once there is room
/// for it. A line that stays only slides, after the fade out if it would
/// cross a leaving line. With Reduce Motion nothing slides or grows: lines
/// only fade.
nonisolated enum RowLineMotion {
    /// Each of fading out, moving and fading in.
    static let phase: TimeInterval = 0.15
    static let fadeOut: Animation = .easeIn(duration: phase)
    static let fadeIn: Animation = .easeOut(duration: phase)

    static func move(delay: TimeInterval, reduceMotion: Bool) -> Animation {
        // Not nil, which would drop the delay and move over a fading line.
        (reduceMotion ? Animation.linear(duration: 0.001) : .easeOut(duration: phase)).delay(delay)
    }

    /// Marks the checked-out item. What loses the mark keeps it until lines
    /// and chips arrive, since the one that takes it over may be among them.
    static func highlight(isCurrent: Bool, change: RowLineChange) -> Animation {
        isCurrent ? fadeIn : fadeOut.delay(change.arrivalDelay)
    }
}

/// How far something has moved in all, which its layout already shows and
/// `animation` lets it catch up with.
private nonisolated struct RowLineMoves<Amount: VectorArithmetic & Sendable>: Equatable {
    private(set) var total = Amount.zero
    private(set) var animation: Animation?

    mutating func add(_ amount: Amount, animation: Animation?) {
        total += amount
        self.animation = animation
    }
}

private extension View {
    /// Applies `held` with how much of `moves` it has yet to make. Only that
    /// eases: in `withAnimation`, the rows below would ease a second time
    /// after this row's height.
    func easing<Amount, Held: ViewModifier>(
        _ moves: RowLineMoves<Amount>, held: @escaping (Amount) -> Held
    ) -> some View {
        animation(moves.animation) {
            $0.modifier(HeldByMoves(total: moves.total, eased: moves.total, held: held))
        }
    }
}

private struct HeldByMoves<Amount: VectorArithmetic & Sendable, Held: ViewModifier>: ViewModifier, Animatable {
    let total: Amount
    var eased: Amount
    let held: (Amount) -> Held

    nonisolated var animatableData: Amount {
        get { eased }
        set { eased = newValue }
    }

    func body(content: Content) -> some View {
        content.modifier(held(total - eased))
    }
}

/// When a row's lines move and arrive, from their IDs before and after.
nonisolated struct RowLineChange: Equatable {
    private var before: [String] = []
    var current: [String] = []
    var hasLeaving = false
    var movesLate = false

    init() {}

    init(from old: [String], to new: [String]) {
        before = old
        current = new
        let (oldIDs, newIDs) = (Set(old), Set(new))
        hasLeaving = !oldIDs.isSubset(of: newIDs)
        guard hasLeaving else { return }
        movesLate = old.indices.contains { index in
            guard let place = new.firstIndex(of: old[index]) else { return false }
            let shift = place - index
            return shift < 0 || shift > 0 && old[index...].contains { !newIDs.contains($0) }
        }
    }

    /// The change to `new`, `elapsed` after this one began. Until this one's
    /// lines arrive, the next also waits for what this one has fading out.
    func next(to new: [String], elapsed: TimeInterval?) -> RowLineChange {
        var next = RowLineChange(from: current, to: new)
        guard let elapsed, elapsed < arrivalDelay else { return next }
        let whole = RowLineChange(from: before, to: new)
        next.before = before
        next.hasLeaving = next.hasLeaving || whole.hasLeaving
        next.movesLate = next.movesLate || whole.movesLate
        return next
    }

    var moveDelay: TimeInterval { movesLate ? RowLineMotion.phase : 0 }
    var arrivalDelay: TimeInterval { moveDelay + RowLineMotion.phase }
    /// A shorter row would let the next one over a line still fading out.
    var shrinkDelay: TimeInterval { hasLeaving ? RowLineMotion.phase : 0 }
}

extension EnvironmentValues {
    @Entry var rowLineChange = RowLineChange()
}

extension AnyTransition {
    /// Runs on its own animations, so a container can change without one.
    static func rowLine(_ change: RowLineChange) -> AnyTransition {
        .asymmetric(
            insertion: .opacity.animation(RowLineMotion.fadeIn.delay(change.arrivalDelay)),
            removal: .opacity.animation(RowLineMotion.fadeOut)
        )
    }
}

extension View {
    /// Slides a line to its new place in the row when others arrive or leave.
    func rowLineSlide() -> some View {
        modifier(RowLineSlide { _, _ in EmptyView() })
    }

    /// Eases the height of a row's lines, whose `rowLineSlide`s and
    /// transitions follow `change`.
    func rowLines(_ change: RowLineChange) -> some View {
        modifier(RowLines(change: change))
    }
}

extension View {
    /// Extra room after a view, which eases as its layout does: padding alone
    /// would jump.
    func trailingRoom(_ room: CGFloat, animation: Animation) -> some View {
        self.animation(animation) { $0.modifier(TrailingRoom(room: room)) }
    }

    /// Eases a text's emphasis alone. Its place follows whatever moves it.
    func sidebarEmphasis(_ emphasis: Emphasis, animation: Animation) -> some View {
        sidebarEmphasis(emphasis)
            .animation(animation, value: emphasis)
            .geometryGroup()
    }
}

private struct TrailingRoom: ViewModifier, Animatable {
    var room: CGFloat

    nonisolated var animatableData: CGFloat {
        get { room }
        set { room = newValue }
    }

    func body(content: Content) -> some View {
        content.padding(.trailing, room)
    }
}

private struct RowLines: ViewModifier {
    nonisolated static let space = "rowLines"

    let change: RowLineChange
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var growth = RowLineMoves<CGFloat>()

    func body(content: Content) -> some View {
        content
            .environment(\.rowLineChange, change)
            .fixedSize(horizontal: false, vertical: true)
            .coordinateSpace(.named(Self.space))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { old, new in
                guard old.height != new.height, old.width == new.width else { return }
                let delay = new.height < old.height ? change.shrinkDelay : 0
                growth.add(new.height - old.height, animation: RowLineMotion.move(delay: delay, reduceMotion: reduceMotion))
            }
            // A leaving line goes on moving with its row.
            .geometryGroup()
            .easing(growth) { HeldHeight(missing: $0) }
    }
}

/// A line's place in its row, and its top and bottom from there.
nonisolated struct RowLineTravel: Equatable {
    var x: CGFloat = 0
    var y: CGFloat = 0
    var top: CGFloat = 0
    var bottom: CGFloat = 0
}

nonisolated extension RowLineTravel: VectorArithmetic {
    static let zero = RowLineTravel()

    static func + (a: Self, b: Self) -> Self {
        Self(x: a.x + b.x, y: a.y + b.y, top: a.top + b.top, bottom: a.bottom + b.bottom)
    }

    static func - (a: Self, b: Self) -> Self {
        Self(x: a.x - b.x, y: a.y - b.y, top: a.top - b.top, bottom: a.bottom - b.bottom)
    }

    mutating func scale(by factor: Double) {
        self = Self(x: x * factor, y: y * factor, top: top * factor, bottom: bottom * factor)
    }

    var magnitudeSquared: Double { x * x + y * y + top * top + bottom * bottom }
}

struct RowLineSlide<Graph: View>: ViewModifier {
    private nonisolated struct Place: Equatable {
        var travel: RowLineTravel
        var rowWidth: CGFloat?
    }

    /// Extra height the row gives the line, around this view.
    var room: (above: CGFloat, below: CGFloat) = (0, 0)
    /// Drawn over the line, and told how much its own edges have yet to move.
    @ViewBuilder let graph: (Anchor<CGRect>?, RowLineTravel) -> Graph

    @Environment(\.rowLineChange) private var change
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var travel = RowLineMoves<RowLineTravel>()
    @State private var arrival: Date?
    /// False for a line there from the start, which never fades in.
    @State private var fadesIn = false
    @State private var waits = RowLineMoves<CGFloat>()

    func body(content: Content) -> some View {
        content
            // What animates inside doesn't take the slide for its own.
            .geometryGroup()
            .easing(travel) { [graph] in HeldPlace(remaining: $0, graph: graph) }
            .easing(waits) { HeldBack(waits: $0) }
            .onAppear {
                arrival = .now + change.arrivalDelay
                fadesIn = !change.current.isEmpty
            }
            // A line yet to fade in waits again, for what leaves now.
            .onChange(of: change.current) {
                guard fadesIn, !hasArrived else { return }
                arrival = .now + change.arrivalDelay
                waits.add(1, animation: RowLineMotion.fadeIn.delay(change.arrivalDelay))
            }
            .onGeometryChange(for: Place.self) { [room] proxy in
                let space = NamedCoordinateSpace.named(RowLines.space)
                let origin = proxy.frame(in: space).origin
                return Place(
                    travel: RowLineTravel(x: origin.x, y: origin.y, top: -room.above, bottom: proxy.size.height + room.below),
                    rowWidth: proxy.bounds(of: space)?.width
                )
            } action: { old, new in
                guard old.travel != new.travel, old.rowWidth == new.rowWidth, hasArrived else { return }
                travel.add(new.travel - old.travel, animation: RowLineMotion.move(delay: change.moveDelay, reduceMotion: reduceMotion))
            }
    }

    /// A line still waiting to fade in takes its place at once.
    private var hasArrived: Bool {
        arrival.map { $0 <= .now } ?? false
    }
}

private struct HeldPlace<Graph: View>: ViewModifier {
    let remaining: RowLineTravel
    let graph: (Anchor<CGRect>?, RowLineTravel) -> Graph

    func body(content: Content) -> some View {
        HeldPlaceLayout(remaining: remaining) {
            content.overlayPreferenceValue(SidebarStackNodeAnchor.self) { node in
                graph(node, remaining).transaction { $0.animation = nil }
            }
        }
    }
}

private struct HeldBack: ViewModifier {
    let waits: CGFloat

    func body(content: Content) -> some View {
        // `waits` eases already, and hiding is at once.
        content.animation(nil) { $0.opacity(max(0, 1 - waits)) }
    }
}

private struct HeldHeight: ViewModifier {
    let missing: CGFloat

    func body(content: Content) -> some View {
        HeldHeightLayout(missing: missing) { content }
    }
}

/// A layout, so frames read inside it are where it draws.
private struct HeldPlaceLayout: Layout {
    let remaining: RowLineTravel

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(proposal) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX - remaining.x, y: bounds.minY - remaining.y), proposal: proposal)
    }
}

/// Its content, `missing` some of its height.
private struct HeldHeightLayout: Layout {
    let missing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(proposal) else { return .zero }
        return CGSize(width: size.width, height: max(0, size.height - missing))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
