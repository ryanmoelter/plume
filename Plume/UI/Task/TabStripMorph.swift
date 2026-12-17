import SwiftUI

/// The tab strip's morph on a task switch, behind `PLUME_SWITCH_STRIP=morph`.
///
/// The outgoing chips fade away on the render server, over the switch's
/// snapshot, while the main thread builds the incoming task. The incoming
/// strip commits holding the outgoing chips' width with its own chips
/// hidden, so it matches the faded snapshot. Once both are done the
/// snapshot goes, and the held width springs to the incoming chips' own
/// while each chip fades in as the width reaches it, as an expand does in
/// `TabStripReveal`. Only an unsplit strip morphs.
@Observable
final class TabStripMorph {
    static let shared = TabStripMorph()

    struct Hold: Equatable {
        let taskID: UUID
        /// The outgoing chips' width, measured from the first chip's leading
        /// edge.
        let chipsWidth: CGFloat
    }

    /// The strip on screen, as it last laid out, in SwiftUI's global space.
    struct Geometry {
        var taskID: UUID?
        var strip: CGRect = .zero
        var chips: CGRect = .zero
        var chipCount = 0
    }

    private(set) var hold: Hold?
    /// The hold a reveal released, which times the incoming chips' fades.
    private(set) var released: Hold?
    @ObservationIgnored var geometry = Geometry()

    func begin(_ hold: Hold) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            self.hold = hold
            released = nil
        }
    }

    func reveal() {
        guard let hold else { return }
        let count = geometry.taskID == hold.taskID ? geometry.chipCount : 1
        withAnimation(TabStripReveal.expandWidth(count: count)) {
            released = hold
            self.hold = nil
        }
    }

    func cancel() {
        guard hold != nil || released != nil else { return }
        hold = nil
        released = nil
    }

    /// When a chip whose middle sits `chipMidX` from the chips' leading edge
    /// starts to fade in, as the width springs from `oldWidth` to `newWidth`
    /// over `duration`. A chip inside the width already open fades in at
    /// once.
    nonisolated static func chipDelay(chipMidX: CGFloat, from oldWidth: CGFloat, to newWidth: CGFloat, duration: Double) -> Double {
        guard newWidth > oldWidth, chipMidX > oldWidth else { return 0 }
        let progress = Double((chipMidX - oldWidth) / (newWidth - oldWidth))
        return HomeSectionReveal.time(reaching: min(progress, 1), duration: duration)
    }
}

/// Lays its one subview out at its own size but reports `width` when one is
/// given, so the views after it sit where a held width puts them.
struct HeldWidthLayout: Layout {
    var width: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(childProposal(proposal))
        return CGSize(width: width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(childProposal(proposal))
        child.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(size))
    }

    /// Held, the subview gets the room an uncrowded strip gives it, so its
    /// chips keep the sizes they take once the hold ends.
    private func childProposal(_ proposal: ProposedViewSize) -> ProposedViewSize {
        width == nil ? proposal : ProposedViewSize(width: .infinity, height: proposal.height)
    }
}
