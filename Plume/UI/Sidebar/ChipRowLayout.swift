import SwiftUI

/// A linked line's attached chips on one row, which never wraps: the chips
/// that don't fit fold into a count, last first.
struct ChipRowLayout: Layout {
    enum Part: Equatable {
        case chip
        /// The count that shows while exactly this many chips are folded.
        case overflow(Int)
    }

    fileprivate struct PartKey: LayoutValueKey {
        static let defaultValue = Part.chip
    }

    static let spacing: CGFloat = Spacing.xxs

    /// How many of the leading `chips` fit `room`, their count included.
    nonisolated static func shownCount(room: CGFloat, chips: [CGFloat], overflow: (_ hiddenCount: Int) -> CGFloat) -> Int {
        (0...chips.count).last { shown in
            let hidden = chips.count - shown
            let widths = chips.prefix(shown) + (hidden > 0 ? [overflow(hidden)] : [])
            return widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * spacing <= room
        } ?? 0
    }

    private struct Placement {
        /// Nil for a hidden part.
        var frames: [CGRect?]
        var size: CGSize
    }

    private func arrange(_ subviews: Subviews, width: CGFloat?) -> Placement {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let chips = subviews.indices.filter { subviews[$0][PartKey.self] == .chip }
        let shownCount = Self.shownCount(
            room: width ?? .infinity,
            chips: chips.map { sizes[$0].width },
            overflow: { hidden in
                subviews.indices.first { subviews[$0][PartKey.self] == .overflow(hidden) }.map { sizes[$0].width } ?? 0
            }
        )
        let shownChips = Set(chips.prefix(shownCount))
        // Every part counts, so the row keeps its height as chips fold.
        let height = sizes.map(\.height).max() ?? 0
        var x: CGFloat = 0
        let frames = subviews.indices.map { index -> CGRect? in
            let isShown = switch subviews[index][PartKey.self] {
            case .chip: shownChips.contains(index)
            case .overflow(let count): count == chips.count - shownCount
            }
            guard isShown else { return nil }
            if x > 0 { x += Self.spacing }
            defer { x += sizes[index].width }
            return CGRect(x: x, y: (height - sizes[index].height) / 2, width: sizes[index].width, height: sizes[index].height)
        }
        return Placement(frames: frames, size: CGSize(width: x, height: height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placement = arrange(subviews, width: proposal.width)
        for (index, frame) in placement.frames.enumerated() {
            if let frame {
                subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
            } else {
                subviews[index].place(at: bounds.origin, proposal: .zero)
            }
        }
    }
}

extension View {
    /// A part `ChipRowLayout` may hide, which it does by giving it no width.
    func chipRowPart(_ part: ChipRowLayout.Part) -> some View {
        fixedSize()
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
            .layoutValue(key: ChipRowLayout.PartKey.self, value: part)
    }
}
