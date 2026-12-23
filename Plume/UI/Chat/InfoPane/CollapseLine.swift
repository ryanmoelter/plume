import SwiftUI

/// The highlight of the collapse line under the pointer. It spreads up and
/// down from where the pointer first touched the line, holds, and fades
/// when the pointer leaves. With Reduce Motion it only fades.
struct CollapseLineHighlight: Equatable {
    /// The issue or flipped pull request whose line lights up, kept while
    /// it fades out.
    var key: String?
    /// Where the pointer first touched the line, in `space`.
    var originY: CGFloat = 0
    /// 0 to 1 of the spread, or of the fade in with Reduce Motion.
    var progress: Double = 0
    /// Falls to 0 as the highlight fades out.
    var strength: Double = 1
    var isPlainFade = false
    /// How far from `originY` the spread has to reach to fully light the line.
    var spreadReach: CGFloat = 0
    /// True once the spread has settled, so a line that grows is lit too.
    var isSpread = false

    /// The Work section's, which every length of a line shares.
    static let space = NamedCoordinateSpace.named(spaceName)
    nonisolated static let spaceName = "infoPaneWork"
    /// The length over which each spreading end fades out.
    static let edgeFade: CGFloat = 14
    /// Critically damped, so the initial velocity of 2π / duration is the
    /// most it takes without overshooting: fastest at the start.
    static let spreadDuration = 0.5
    static let spread = Animation.interpolatingSpring(
        duration: spreadDuration, bounce: 0, initialVelocity: 2 * .pi / spreadDuration
    )

    func reach(progress: Double) -> CGFloat {
        isPlainFade || isSpread ? .infinity : CGFloat(min(progress, 1)) * spreadReach
    }

    /// The reach that lights `spans` solid to their ends.
    static func spreadReach(from originY: CGFloat, over spans: [ClosedRange<CGFloat>]) -> CGFloat {
        let farthest = spans.map { max(originY - $0.lowerBound, $0.upperBound - originY) }.max()
        return max(farthest ?? 0, 0) + edgeFade
    }
}

/// The lit part of one length of a line, in that length's own coordinates.
struct CollapseLineLitStroke: Equatable {
    let top: CGFloat
    let bottom: CGFloat
    /// Where the spread's two ends are, which may lie past this length.
    let spreadTop: CGFloat
    let spreadBottom: CGFloat
    /// The share of the spread each end fades over.
    let fadeFraction: CGFloat

    /// Nil when the spread hasn't reached this length. `originY` and
    /// `frame` share a coordinate space.
    init?(originY: CGFloat, reach: CGFloat, frame: CGRect) {
        guard reach > 0 else { return nil }
        spreadTop = originY - reach - frame.minY
        spreadBottom = originY + reach - frame.minY
        top = max(0, spreadTop)
        bottom = min(frame.height, spreadBottom)
        guard bottom > top else { return nil }
        fadeFraction = reach.isFinite ? min(CollapseLineHighlight.edgeFade / (2 * reach), 0.5) : 0
    }

    var stopLocations: [CGFloat] { [0, fadeFraction, 1 - fadeFraction, 1] }

    func shading(_ color: Color) -> AnyShapeStyle {
        guard fadeFraction > 0, spreadTop.isFinite else { return AnyShapeStyle(color) }
        let clear = color.opacity(0)
        let stops = zip([clear, color, color, clear], stopLocations).map { Gradient.Stop(color: $0, location: $1) }
        let height = bottom - top
        return AnyShapeStyle(LinearGradient(
            stops: stops,
            startPoint: UnitPoint(x: 0.5, y: (spreadTop - top) / height),
            endPoint: UnitPoint(x: 0.5, y: (spreadBottom - top) / height)
        ))
    }
}

/// Which collapse line the pointer is on. A line is drawn in pieces, one per
/// row and more in the stack, so the pointer crossing from one piece to the
/// next leaves the highlight alone.
@MainActor @Observable
final class CollapseLineHover {
    private(set) var highlight = CollapseLineHighlight()
    /// The line under the pointer. A fading highlight's line is not.
    private(set) var hoveredKey: String?

    @ObservationIgnored private var pieces: Set<UUID> = []
    @ObservationIgnored private var spans: [UUID: (key: String, span: ClosedRange<CGFloat>)] = [:]

    /// Records where one drawn length of `key`'s line is.
    func place(_ length: UUID, of key: String, over span: ClosedRange<CGFloat>) {
        spans[length] = (key, span)
    }

    func remove(length: UUID) {
        spans[length] = nil
    }

    func enter(_ key: String, piece: UUID, at y: CGFloat, reduceMotion: Bool) {
        pieces.insert(piece)
        guard hoveredKey != key else { return }
        hoveredKey = key
        if highlight.key == key {
            withAnimation(.easeOut(duration: 0.15)) { highlight.strength = 1 }
            return
        }
        let spreadReach = CollapseLineHighlight.spreadReach(
            from: y, over: spans.values.filter { $0.key == key }.map(\.span)
        )
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : CollapseLineHighlight.spread) {
            highlight = CollapseLineHighlight(
                key: key, originY: y, progress: 1, isPlainFade: reduceMotion, spreadReach: spreadReach
            )
        } completion: { [weak self] in
            guard let self, highlight.key == key, highlight.originY == y else { return }
            highlight.isSpread = true
        }
    }

    func leave(piece: UUID) {
        pieces.remove(piece)
        // A move between two pieces leaves one before it enters the other.
        DispatchQueue.main.async { [weak self] in self?.settle() }
    }

    /// Drops the highlight at once, for a line that is going away.
    func clear() {
        pieces.removeAll()
        hoveredKey = nil
        highlight = CollapseLineHighlight()
    }

    private func settle() {
        guard pieces.isEmpty, let key = hoveredKey else { return }
        hoveredKey = nil
        withAnimation(.easeOut(duration: 0.2)) {
            highlight.strength = 0
        } completion: { [weak self] in
            guard let self, hoveredKey == nil, highlight.key == key else { return }
            highlight = CollapseLineHighlight()
        }
    }
}

extension EnvironmentValues {
    @Entry var collapseLineHover: CollapseLineHover?
}

/// Makes a view a piece of `key`'s collapse line for the pointer.
struct CollapseLineHoverTarget: ViewModifier {
    let key: String

    @Environment(\.collapseLineHover) private var hover
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var piece = UUID()

    func body(content: Content) -> some View {
        content.plumeHover(coordinateSpace: CollapseLineHighlight.space) { point in
            if let point {
                hover?.enter(key, piece: piece, at: point.y, reduceMotion: reduceMotion)
            } else {
                hover?.leave(piece: piece)
            }
        }
    }
}

/// One length of a collapse line, with its highlight while it is hovered.
struct CollapseLineStroke: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.collapseLineHover) private var hover

    let key: String
    /// False where the stack's own line already runs here.
    var draws = true
    /// False where the stack's lines draw the highlight.
    var highlights = true

    @State private var length = UUID()

    var body: some View {
        Rectangle()
            .fill(colors.surface(.disabled))
            .frame(width: 1)
            .opacity(draws ? 1 : 0)
            .overlay {
                if highlights, let highlight = hover?.highlight {
                    let isLit = highlight.key == key
                    CollapseLineGlow(
                        progress: isLit ? highlight.progress : 0,
                        strength: highlight.strength,
                        highlight: highlight,
                        isLit: isLit,
                        color: colors.selection
                    )
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(CollapseLineHighlight.spaceName)) } action: { frame in
                if highlights {
                    hover?.place(length, of: key, over: frame.minY...frame.maxY)
                }
            }
            .onDisappear { hover?.remove(length: length) }
    }
}

/// The selection-coloured stroke over one length of a line, lit only as far
/// as the spread has reached. Animating its own `progress` keeps the work to
/// the transition: nothing runs once it settles. It stays mounted while
/// unlit, so lighting it animates from 0 rather than inserting it at 1.
private struct CollapseLineGlow: View, Animatable {
    var progress: Double
    var strength: Double
    let highlight: CollapseLineHighlight
    let isLit: Bool
    let color: Color

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(progress, strength) }
        set { (progress, strength) = (newValue.first, newValue.second) }
    }

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: CollapseLineHighlight.space)
            let lit = CollapseLineLitStroke(
                originY: highlight.originY, reach: highlight.reach(progress: progress), frame: frame
            )
            if isLit, let lit {
                Rectangle()
                    .fill(lit.shading(color))
                    .frame(width: 2, height: lit.bottom - lit.top)
                    .position(x: frame.width / 2, y: (lit.top + lit.bottom) / 2)
            }
        }
        .opacity(strength * (highlight.isPlainFade ? progress : 1))
        .allowsHitTesting(false)
    }
}
