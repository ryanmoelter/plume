import SwiftUI

/// How wide a `FadeWipeText` is while it wipes.
enum FadeWipeWidth {
    /// The wider of the two texts, easing to the new one's once the wipe
    /// ends. Whatever follows waits where the wider text ends.
    case widest
    /// Moves from the old text's width to the new one's with the wipe,
    /// staying just past whatever text shows, so whatever follows rides
    /// along. The old text clears right behind the new one's edge, and
    /// both finish together.
    case follows
}

/// Text that changes with one wipe from left to right: the new text shows
/// behind a trailing soft edge while the old text clears ahead of a leading
/// one, a fixed gap apart, so the two never overlap. With Reduce Motion on,
/// it crossfades instead. The first value shows without any animation, and
/// an idle text draws only `content`: no mask, no task, no geometry reader.
struct FadeWipeText<Value: Equatable, Content: View>: View {
    typealias Width = FadeWipeWidth

    private let text: Value
    /// What the text belongs to. A new key with the text means a different
    /// line took this one's place, so the text changes without a wipe.
    private let key: AnyHashable?
    private let width: Width
    private let content: (Value) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var state: FadeWipeState<Value>
    /// Wipes run so far. It only ever grows, so no animation runs backward
    /// through a reset; a wipe's progress is its distance past `wipeStart`.
    @State private var sweeps: Double = 0
    @State private var wipeStart: Double = 0
    @State private var outgoingWidth: CGFloat = 0
    @State private var incomingWidth: CGFloat = 0

    static var wipe: Animation { .spring(duration: 0.45, bounce: 0) }
    /// In `.widest`, eases the frame to the new text's width, and so any
    /// icons after it, once the last wipe ends.
    static var settleWidth: Animation { .easeOut(duration: 0.2) }
    /// Far longer than a wipe, so it only fires when a completion was lost.
    static var watchdog: Duration { .seconds(1) }

    /// `from` is text a row this one replaced showed, which the first
    /// appearance wipes from.
    init(
        _ text: Value,
        from: Value? = nil,
        key: AnyHashable? = nil,
        width: Width = .widest,
        @ViewBuilder content: @escaping (Value) -> Content
    ) {
        self.text = text
        self.key = key
        self.width = width
        self.content = content
        _state = State(initialValue: FadeWipeState(from ?? text))
    }

    var body: some View {
        Group {
            if reduceMotion {
                content(text)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: text)
            } else if let outgoing = state.outgoing {
                FadeWipe(
                    sweeps: sweeps,
                    start: wipeStart,
                    mode: width,
                    outgoingWidth: outgoingWidth,
                    incomingWidth: incomingWidth,
                    outgoing: content(outgoing)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { outgoingWidth = $0 },
                    incoming: content(state.shown)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { incomingWidth = $0 }
                )
                // A completion that never arrives would leave both texts drawn.
                .task(id: state.step) {
                    let step = state.step
                    try? await Task.sleep(for: Self.watchdog)
                    if state.step == step, state.phase != .idle { settle(on: state.target) }
                }
                .transition(.identity)
            } else {
                content(state.shown)
                    .transition(.identity)
            }
        }
        .onChange(of: Keyed(key: key, text: text)) { old, new in
            if reduceMotion || old.key != new.key {
                settle(on: new.text)
            } else {
                withAnimation(Self.wipe) { perform(state.retarget(new.text)) }
            }
        }
        // Unmounting mid-wipe drops its completion.
        .onAppear {
            if state.phase != .idle || reduceMotion {
                settle(on: text)
            } else if state.shown != text {
                withAnimation(Self.wipe) { perform(state.retarget(text)) }
            }
        }
    }

    private struct Keyed: Equatable {
        let key: AnyHashable?
        let text: Value
    }

    private func settle(on text: Value) {
        state.settle(on: text)
        sweeps = sweeps.rounded(.up)
    }

    /// Called inside an animation, so the frame changing width to fit both
    /// texts moves with it.
    private func perform(_ step: FadeWipeState<Value>.Step) {
        guard step == .wipe else { return }
        wipeStart = sweeps.rounded(.up)
        let token = state.step
        withAnimation(Self.wipe, completionCriteria: .logicallyComplete) {
            sweeps = wipeStart + 1
        } completion: {
            withAnimation(Self.settleWidth) { perform(state.stepFinished(token)) }
        }
    }
}

/// The text a wipe shows. A change mid-wipe only retargets it: the wipe in
/// flight finishes, then one more runs from what it showed to the latest text.
struct FadeWipeState<Value: Equatable>: Equatable {
    enum Phase: Equatable {
        case idle, wiping
    }

    /// What the view starts next.
    enum Step: Equatable {
        case none, wipe
    }

    /// The text wiping in, or the only text while idle.
    private(set) var shown: Value
    /// The text wiping out; nil while idle.
    private(set) var outgoing: Value?
    private(set) var target: Value
    private(set) var phase = Phase.idle
    /// Counts the wipes started and the settles, so a completion can say
    /// which wipe it finishes.
    private(set) var step = 0

    init(_ text: Value) {
        shown = text
        target = text
    }

    mutating func retarget(_ text: Value) -> Step {
        target = text
        guard phase == .idle, text != shown else { return .none }
        return startWipe()
    }

    /// Call when the wipe that `step` named has finished. A completion from
    /// any earlier wipe changes nothing.
    mutating func stepFinished(_ finished: Int) -> Step {
        guard finished == step, phase == .wiping else { return .none }
        outgoing = nil
        guard target != shown else {
            phase = .idle
            return .none
        }
        return startWipe()
    }

    /// Jumps straight to `text` and retires the wipe in flight, so its
    /// completion changes nothing.
    mutating func settle(on text: Value) {
        shown = text
        outgoing = nil
        target = text
        phase = .idle
        step += 1
    }

    private mutating func startWipe() -> Step {
        outgoing = shown
        shown = target
        phase = .wiping
        step += 1
        return .wipe
    }
}

/// Both texts, leading-aligned, each masked by its own soft edge. One
/// progress value drives both edges, the old text's always at least a fixed
/// gap ahead of the new text's.
private struct FadeWipe<Outgoing: View, Incoming: View>: View, Animatable {
    var sweeps: Double
    let start: Double
    let mode: FadeWipeWidth
    let outgoingWidth: CGFloat
    let incomingWidth: CGFloat
    let outgoing: Outgoing
    let incoming: Incoming

    var animatableData: Double {
        get { sweeps }
        set { sweeps = newValue }
    }

    var body: some View {
        let progress = CGFloat(min(max(sweeps - start, 0), 1))
        let edges = FadeWipeEdges(
            progress: progress, mode: mode, outgoingWidth: outgoingWidth, incomingWidth: incomingWidth
        )
        Group {
            switch mode {
            case .widest:
                ZStack(alignment: .leading) { texts(edges) }
            case .follows:
                FadeWipeLayout(progress: progress) { texts(edges) }
                    .clipped()
            }
        }
        // Only `sweeps` animates. The next wipe swaps both texts and moves
        // both edges back to the start in an animated transaction, and
        // animating that would draw both texts over each other.
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private func texts(_ edges: FadeWipeEdges) -> some View {
        outgoing
            .accessibilityHidden(true)
            .mask { edge(from: edges.lead, to: edges.lead + FadeWipeEdges.softness, colors: [.clear, .black]) }
            .mask {
                if let end = edges.end {
                    edge(from: end - FadeWipeEdges.softness, to: end, colors: [.black, .clear])
                } else {
                    Color.black
                }
            }
        incoming.mask { edge(from: edges.trail - FadeWipeEdges.softness, to: edges.trail, colors: [.black, .clear]) }
    }

    /// A gradient between two points measured from the leading edge.
    private func edge(from: CGFloat, to: CGFloat, colors: [Color]) -> some View {
        GeometryReader { proxy in
            let span = max(proxy.size.width, 1)
            LinearGradient(
                colors: colors,
                startPoint: UnitPoint(x: from / span, y: 0.5),
                endPoint: UnitPoint(x: to / span, y: 0.5)
            )
        }
    }
}

/// Where a wipe's soft edges sit, in points from the leading edge: the old
/// text shows right of `lead` and left of `end`, the new one left of `trail`.
nonisolated struct FadeWipeEdges: Equatable {
    var lead: CGFloat
    var trail: CGFloat
    /// Nil when the old text keeps its whole width.
    var end: CGFloat?
    /// In `.follows`, how wide the wipe is, so whatever follows it sits
    /// right after the text on screen. Nil in `.widest`.
    var width: CGFloat?

    /// Sized for the sidebar's title and caption lines: the gap reads as a
    /// clean break, and the edges stay soft without smearing a short word.
    static var softness: CGFloat { 14 }
    static var gap: CGFloat { 4 }

    init(progress: CGFloat, mode: FadeWipeWidth, outgoingWidth: CGFloat, incomingWidth: CGFloat) {
        let softness = Self.softness, gap = Self.gap
        switch mode {
        case .widest:
            let travel = max(outgoingWidth, incomingWidth) + 2 * softness + gap
            lead = -softness + progress * travel
            trail = lead - gap
            end = nil
            width = nil
        case .follows:
            // The new text is whole, and the old one gone, at the same moment.
            trail = -softness - gap + progress * (incomingWidth + 2 * softness + gap)
            lead = trail + gap
            // The width reaches the new text's once `trail` does, so it is
            // never wider than what shows: a longer new text pushes it out
            // as it reveals, and a shorter one's width closes in on the
            // old text's tail, which it clips.
            let arrival = (incomingWidth + softness + gap) / (incomingWidth + 2 * softness + gap)
            let closed = min(progress / arrival, 1)
            let revealed = min(max(trail, 0), incomingWidth)
            let width = max(revealed, outgoingWidth + min(incomingWidth - outgoingWidth, 0) * closed)
            self.width = width
            end = width + softness * (1 - closed)
        }
    }
}

/// Lays both texts out at their own widths, leading-aligned, and reports
/// `FadeWipeEdges.width` for `progress`.
private struct FadeWipeLayout: Layout {
    var progress: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(proposal) }
        guard let first = sizes.first, let last = sizes.last else { return .zero }
        let edges = FadeWipeEdges(progress: progress, mode: .follows, outgoingWidth: first.width, incomingWidth: last.width)
        return CGSize(width: edges.width ?? last.width, height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: proposal)
        }
    }
}
