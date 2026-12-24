import SwiftUI

/// How a sidebar row's lines arrive and leave.
///
/// A line that arrives opens its slot first and fades in once most of the
/// slot is there, so its text is never cut or drawn over the line below. A
/// line that leaves goes at once, and the gap closes behind it. With Reduce
/// Motion an arriving line only fades.
enum RowLineMotion {
    static let animation: Animation = .easeOut(duration: 0.25)
    /// How open a slot is before its line starts to show.
    static let fadeStart: CGFloat = 0.75

    static func opacity(at progress: CGFloat, reduceMotion: Bool) -> CGFloat {
        guard !reduceMotion else { return progress }
        return max(0, (progress - fadeStart) / (1 - fadeStart))
    }
}

extension AnyTransition {
    /// Runs on its own animation, so a container can change without one.
    static var rowLine: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: RowLineArrival(progress: 0), identity: RowLineArrival(progress: 1))
                .animation(RowLineMotion.animation),
            removal: .identity
        )
    }
}

extension View {
    /// Slides a line into its new place when others leave, and keeps what
    /// changes inside it from moving along with that.
    func rowLineSlide(_ lineIDs: [String]) -> some View {
        modifier(RowLineSlide(lineIDs: lineIDs))
    }

    /// Eases the height down when lines leave. Arriving ones grow it themselves.
    func easesShrinking() -> some View {
        modifier(ShrinkEasing())
    }
}

private struct RowLineArrival: ViewModifier, Animatable {
    var progress: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let opacity = RowLineMotion.opacity(at: progress, reduceMotion: reduceMotion)
        let isArriving = progress < 1
        SlotLayout(openness: reduceMotion ? 1 : progress) { content }
            .opacity(opacity)
            // What is drawn around the lines covers the slot, not the whole line in it.
            .transformAnchorPreference(key: AgentGroupBarFrames.self, value: .bounds) { groups, slot in
                guard isArriving else { return }
                for key in groups.keys { groups[key]?.lines = [slot] }
            }
            .transformAnchorPreference(key: SidebarWashPreference.self, value: .bounds) { source, slot in
                if isArriving, !source.lines.isEmpty { source.lines = [slot] }
            }
            .transformPreference(SidebarStackAnchors.self) { anchors in
                guard isArriving else { return }
                for key in anchors.keys { anchors[key]?.visibility *= opacity }
            }
    }
}

private struct RowLineSlide: ViewModifier {
    let lineIDs: [String]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .transaction(value: lineIDs) { $0.animation = nil }
            .geometryGroup()
            .animation(reduceMotion ? nil : RowLineMotion.animation, value: lineIDs)
    }
}

private struct ShrinkEasing: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The height lost since mounting.
    @State private var lost: CGFloat = 0

    func body(content: Content) -> some View {
        ShrinkLayout(lost: lost, easedLost: lost) {
            content
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
                    guard new < old else { return }
                    withAnimation(reduceMotion ? nil : RowLineMotion.animation) { lost += old - new }
                }
        }
    }
}

/// Its content at full height, in a slot `openness` of the way open.
private struct SlotLayout: Layout {
    let openness: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) else { return .zero }
        return CGSize(width: size.width, height: size.height * openness)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// Its content, and below it the height it lost that `easedLost` has yet to
/// catch up with. Only the loss eases, so growth inside shows as it comes.
private struct ShrinkLayout: Layout {
    let lost: CGFloat
    var easedLost: CGFloat

    var animatableData: CGFloat {
        get { easedLost }
        set { easedLost = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(proposal) else { return .zero }
        return CGSize(width: size.width, height: size.height + max(0, lost - easedLost))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
