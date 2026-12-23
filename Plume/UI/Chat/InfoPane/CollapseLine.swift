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

    /// The Work section's, which every length of a line shares.
    static let space = NamedCoordinateSpace.named("infoPaneWork")
    /// How far from its origin the spread reaches.
    static let fullReach: CGFloat = 600

    func reach(progress: Double) -> CGFloat {
        isPlainFade ? .infinity : CGFloat(progress) * Self.fullReach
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

    func enter(_ key: String, piece: UUID, at y: CGFloat, reduceMotion: Bool) {
        pieces.insert(piece)
        guard hoveredKey != key else { return }
        hoveredKey = key
        if highlight.key == key {
            withAnimation(.easeOut(duration: 0.15)) { highlight.strength = 1 }
            return
        }
        // Ease in, so the spread is seen leaving the pointer before it
        // speeds up to reach the ends of a long line.
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .easeIn(duration: 0.9)) {
            highlight = CollapseLineHighlight(key: key, originY: y, progress: 1, isPlainFade: reduceMotion)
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
            let reach = highlight.reach(progress: progress)
            let top = max(0, highlight.originY - reach - frame.minY)
            let bottom = min(frame.height, highlight.originY + reach - frame.minY)
            if isLit, bottom > top {
                Rectangle()
                    .fill(color)
                    .frame(width: 2, height: bottom - top)
                    .position(x: frame.width / 2, y: (top + bottom) / 2)
            }
        }
        .opacity(strength * (highlight.isPlainFade ? progress : 1))
        .allowsHitTesting(false)
    }
}
