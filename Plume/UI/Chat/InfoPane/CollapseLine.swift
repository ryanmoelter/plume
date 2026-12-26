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

    /// The gradient down `path` that fades each end of the spread, nil where
    /// it has no soft end. A gradient only varies with y, so its stops sit at
    /// the y of each distance, which follows the fade round a bend.
    func fade(along path: CollapseLinePath) -> (top: CGFloat, bottom: CGFloat, stops: [(location: CGFloat, alpha: Double)])? {
        guard fadeFraction > 0, spreadTop.isFinite else { return nil }
        let length = fadeFraction * (spreadBottom - spreadTop)
        let steps = 0...6
        let fadeIn = steps.map { step in
            let share = Double(step) / Double(steps.upperBound)
            return (y: path.y(atDistance: spreadTop + share * length), alpha: share)
        }
        let fadeOut = steps.map { step in
            let share = Double(step) / Double(steps.upperBound)
            return (y: path.y(atDistance: spreadBottom - length + share * length), alpha: 1 - share)
        }
        let samples = fadeIn + fadeOut
        let (first, last) = (samples[0].y, samples[samples.count - 1].y)
        return (first, last, samples.map { (($0.y - first) / (last - first), $0.alpha) })
    }

    func shading(_ color: Color, along path: CollapseLinePath, height: CGFloat) -> AnyShapeStyle {
        guard let fade = fade(along: path) else { return AnyShapeStyle(color) }
        return AnyShapeStyle(LinearGradient(
            stops: fade.stops.map { Gradient.Stop(color: color.opacity($0.alpha), location: $0.location) },
            startPoint: UnitPoint(x: 0.5, y: fade.top / height),
            endPoint: UnitPoint(x: 0.5, y: fade.bottom / height)
        ))
    }
}

/// The course of one drawn length of a line: straight down from (0, 0), then
/// round `bend` where a fork's line leaves for its parent's lane. Distances
/// along it are what the spread travels.
struct CollapseLinePath {
    let bend: StackGraphLayout.Bend?
    private let straight: CGFloat
    /// The distance round the bend to each of its evenly spaced parameters.
    private let bendDistances: [CGFloat]

    var length: CGFloat { straight + (bendDistances.last ?? 0) }

    /// `height` is the whole course's, so a bend ends at it.
    init(height: CGFloat, bend: StackGraphLayout.Bend? = nil) {
        self.bend = bend
        straight = bend?.start.y ?? height
        guard let bend else {
            bendDistances = []
            return
        }
        var distances: [CGFloat] = [0]
        var previous = bend.start
        for step in 1...64 {
            let point = bend.point(at: CGFloat(step) / 64)
            distances.append(distances[step - 1] + hypot(point.x - previous.x, point.y - previous.y))
            previous = point
        }
        bendDistances = distances
    }

    /// Runs on straight past either end.
    func y(atDistance distance: CGFloat) -> CGFloat {
        guard let bend, distance > straight else { return distance }
        let along = distance - straight
        guard let next = bendDistances.firstIndex(where: { $0 >= along }) else {
            return bend.end.y + distance - length
        }
        let span = bendDistances[next] - bendDistances[next - 1]
        let part = span > 0 ? (along - bendDistances[next - 1]) / span : 0
        return bend.point(at: (CGFloat(next - 1) + part) / CGFloat(bendDistances.count - 1)).y
    }

    /// The part between two distances along the course, `x` across.
    func path(from top: CGFloat, to bottom: CGFloat, x: CGFloat) -> Path {
        let whole = Path { path in
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: straight))
            if let bend {
                path.addCurve(
                    to: CGPoint(x: x + bend.end.x, y: bend.end.y),
                    control1: CGPoint(x: x + bend.control1.x, y: bend.control1.y),
                    control2: CGPoint(x: x + bend.control2.x, y: bend.control2.y)
                )
            }
        }
        return whole.trimmedPath(from: top / length, to: bottom / length)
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
    /// A line whose click is still animating its rows away, which would
    /// otherwise flash their wash as the pointer stops counting as on it.
    private(set) var collapsingKey: String?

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

    /// Whether `key`'s rows hold back their hover wash.
    func suppressesWash(for key: String) -> Bool {
        hoveredKey == key || collapsingKey == key
    }

    /// Drops the highlight and holds back `key`'s row wash until `toggle`'s
    /// animation completes.
    func collapse(_ key: String, animation: Animation, toggle: () -> Void) {
        clear()
        collapsingKey = key
        withAnimation(animation, toggle) { [weak self] in
            guard let self, collapsingKey == key else { return }
            collapsingKey = nil
        }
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
        // A piece unmounted under the pointer gets no hover end.
        .onDisappear { hover?.leave(piece: piece) }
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
    /// Where the lit line turns off its lane, from (0, 0) at its top.
    var bend: StackGraphLayout.Bend?

    @State private var length = UUID()

    var body: some View {
        // A subsection bracket's bar at rest, since this line contains rows the same way.
        Rectangle()
            .fill(colors.divider)
            .frame(width: InfoPaneBracketStub(pointSize: typography.caption.size, centerX: 0).lineWidth)
            .opacity(draws ? 1 : 0)
            .overlay {
                if highlights, let highlight = hover?.highlight {
                    let isLit = highlight.key == key
                    CollapseLineGlow(
                        progress: isLit ? highlight.progress : 0,
                        strength: highlight.strength,
                        highlight: highlight,
                        isLit: isLit,
                        color: colors.selection,
                        bend: bend
                    )
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(CollapseLineHighlight.spaceName)) } action: { frame in
                if highlights {
                    let course = CollapseLinePath(height: frame.height, bend: bend)
                    hover?.place(length, of: key, over: frame.minY...(frame.minY + course.length))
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
    let bend: StackGraphLayout.Bend?

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(progress, strength) }
        set { (progress, strength) = (newValue.first, newValue.second) }
    }

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: CollapseLineHighlight.space)
            let course = CollapseLinePath(height: frame.height, bend: bend)
            let lit = CollapseLineLitStroke(
                originY: highlight.originY,
                reach: highlight.reach(progress: progress),
                frame: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: course.length)
            )
            if isLit, let lit {
                course.path(from: lit.top, to: lit.bottom, x: frame.width / 2)
                    .stroke(lit.shading(color, along: course, height: frame.height), lineWidth: 2)
            }
        }
        .opacity(strength * (highlight.isPlainFade ? progress : 1))
        .allowsHitTesting(false)
    }
}
