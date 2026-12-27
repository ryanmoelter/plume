import SwiftUI

/// The geometry of the palette wheel: a slice per hue, each with its bright
/// variant as a crust outside it, around four wedges for the neutral slots.
///
/// Measured in points at the popover's size, from the wheel's top-left corner.
/// The radii give each piece about the area of an 18 pt circle.
nonisolated struct PaletteWheelLayout: Sendable {
    enum Ring: Int, CaseIterable, Sendable {
        case center, slice, crust
    }

    enum Move: Sendable {
        case clockwise, counterclockwise, outward, inward
    }

    struct Piece: Identifiable, Sendable {
        let tint: SidebarTint
        let ring: Ring
        /// Clockwise from the top.
        let index: Int
        /// Radians clockwise from three o'clock, as SwiftUI's y-down space measures them.
        let angle: Double
        /// The middle of the piece, which it grows from.
        let middle: CGPoint
        /// The side of a square around `middle` that stays inside the piece.
        let innerSquare: CGFloat
        let outline: Path
        /// `outline` drawn in to leave a gap inside `selectionRing`.
        let selectedFill: Path
        let selectionRing: Path
        let focusRing: Path
        let selectedFocusRing: Path
        /// A line around the focus ring, for a focus color that blends into
        /// the backdrop.
        let focusOutline: Path
        let selectedFocusOutline: Path

        var id: SidebarTint { tint }
        var frame: CGRect { outline.boundingRect }
    }

    static let extended = PaletteWheelLayout(hues: PaletteHue.wheel)
    static let sixteenSlots = PaletteWheelLayout(
        hues: PaletteHue.wheel.filter { if case .slot = $0 { true } else { false } }
    )

    static func layout(extended: Bool) -> PaletteWheelLayout {
        extended ? .extended : .sixteenSlots
    }

    static let diameter: CGFloat = 115
    static let hoverScale: CGFloat = 1.2

    private static let gap: CGFloat = 3
    private static let cornerRadius: CGFloat = 1.5
    private static let radii: [Ring: ClosedRange<CGFloat>] = [
        .center: 0...20, .slice: 23...44, .crust: 47...57.5,
    ]

    let pieces: [Piece]

    private init(hues: [PaletteHue]) {
        let step = 2 * Double.pi / Double(hues.count)
        func hueRing(_ ring: Ring, bright: Bool) -> [Piece] {
            hues.enumerated().map { index, hue in
                Self.piece(
                    .wheel(hue, bright: bright), ring: ring, index: index,
                    angle: Double(index) * step - .pi / 2, span: step
                )
            }
        }
        let neutrals = PaletteHue.neutralSlots.enumerated().map { index, slot in
            Self.piece(
                .palette(slot: slot), ring: .center, index: index,
                angle: Double(index) * .pi / 2 - .pi / 4, span: .pi / 2
            )
        }
        pieces = hueRing(.slice, bright: false) + hueRing(.crust, bright: true) + neutrals
    }

    func piece(for tint: SidebarTint?) -> Piece? {
        pieces.first { $0.tint == tint }
    }

    /// The piece under `point`. `hovered` is hit at its grown size, so it
    /// keeps the pointer until the pointer leaves what is drawn.
    func piece(at point: CGPoint, hovered: SidebarTint?) -> Piece? {
        if let hovered = piece(for: hovered) {
            let scale = Self.hoverScale
            let unscaled = CGPoint(
                x: hovered.middle.x + (point.x - hovered.middle.x) / scale,
                y: hovered.middle.y + (point.y - hovered.middle.y) / scale
            )
            if hovered.outline.contains(unscaled) { return hovered }
        }
        return pieces.first { $0.outline.contains(point) }
    }

    /// Where a move from `tint` lands, or `tint` itself when nothing enabled
    /// lies that way. Between a slice and its crust the hue stays the same.
    func tint(_ move: Move, from tint: SidebarTint, isEnabled: (SidebarTint) -> Bool) -> SidebarTint {
        guard let from = piece(for: tint) else { return tint }
        switch move {
        case .clockwise, .counterclockwise:
            let ring = pieces.filter { $0.ring == from.ring }
            let step = move == .clockwise ? 1 : ring.count - 1
            return (1..<ring.count).lazy
                .map { ring[(from.index + $0 * step) % ring.count].tint }
                .first(where: isEnabled) ?? tint
        case .outward, .inward:
            guard let next = Ring(rawValue: from.ring.rawValue + (move == .outward ? 1 : -1)) else { return tint }
            // A center wedge can sit midway between two slices, so break the tie by index.
            let nearest = pieces.filter { $0.ring == next && isEnabled($0.tint) }.min {
                let (a, b) = (Self.turn($0.angle, from.angle), Self.turn($1.angle, from.angle))
                return abs(a - b) < 1e-6 ? $0.index < $1.index : a < b
            }
            return nearest?.tint ?? tint
        }
    }

    /// The angle between two directions, at most half a turn.
    private static func turn(_ a: Double, _ b: Double) -> Double {
        abs(remainder(a - b, 2 * .pi))
    }

    private static func piece(_ tint: SidebarTint, ring: Ring, index: Int, angle: Double, span: Double) -> Piece {
        let radii = radii[ring]!
        let core = core(radii: radii, angle: angle, span: span)
        /// The piece grown by `distance` on every side.
        func grown(_ distance: CGFloat) -> Path {
            core.union(core.strokedPath(StrokeStyle(lineWidth: 2 * (cornerRadius + distance), lineJoin: .round)))
        }
        func band(from inner: CGFloat, to outer: CGFloat) -> Path {
            grown(outer).subtracting(grown(inner))
        }
        let middleRadius = ring == .center ? radii.upperBound * 0.62 : (radii.lowerBound + radii.upperBound) / 2
        return Piece(
            tint: tint, ring: ring, index: index, angle: angle,
            middle: point(middleRadius, angle),
            innerSquare: ring == .crust ? 6 : 8,
            outline: grown(0),
            selectedFill: grown(-1.25),
            selectionRing: band(from: 0, to: 1.5),
            focusRing: band(from: 1, to: 3.5),
            selectedFocusRing: band(from: 2.25, to: 4.75),
            focusOutline: band(from: 3.5, to: 4.25),
            selectedFocusOutline: band(from: 4.75, to: 5.5)
        )
    }

    /// A sector drawn in by half the gap and the corner radius, whose round
    /// stroke gives the finished piece its corners. The gap keeps one width
    /// from the center out.
    private static func core(radii: ClosedRange<CGFloat>, angle: Double, span: Double) -> Path {
        let inset = gap / 2 + cornerRadius
        let outer = radii.upperBound - cornerRadius
        func edge(_ radius: CGFloat) -> Double { span / 2 - asin(min(1, inset / radius)) }
        var path = Path()
        path.addArc(
            center: center, radius: outer,
            startAngle: .radians(angle - edge(outer)), endAngle: .radians(angle + edge(outer)), clockwise: false
        )
        if radii.lowerBound == 0 {
            path.addLine(to: point(inset / sin(span / 2), angle))
        } else {
            let inner = radii.lowerBound + cornerRadius
            path.addArc(
                center: center, radius: inner,
                startAngle: .radians(angle + edge(inner)), endAngle: .radians(angle - edge(inner)), clockwise: true
            )
        }
        path.closeSubpath()
        return path
    }

    private static let center = CGPoint(x: diameter / 2, y: diameter / 2)

    private static func point(_ radius: CGFloat, _ angle: Double) -> CGPoint {
        CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
    }
}
