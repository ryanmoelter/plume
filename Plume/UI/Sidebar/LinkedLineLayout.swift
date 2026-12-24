import SwiftUI

/// Which of a linked line's parts fit its width: the title gives way first,
/// down to a floor, then the identifier hides, then the attached chips fold
/// one at a time, last first, into a count.
nonisolated struct LinkedLineFold: Equatable {
    var showsIdentifier = true
    var chipCount: Int

    /// What a truncating title keeps, so it never gives up all its room.
    static let titleFloor: CGFloat = 56

    /// `room` is what the title, identifier, chips and count share, and every
    /// width but the title's includes the gap before it. Without a title the
    /// identifier is the line's only name, so it stays.
    static func fit(
        room: CGFloat,
        title: CGFloat?,
        identifier: CGFloat,
        chips: [CGFloat],
        overflow: (_ hiddenCount: Int) -> CGFloat
    ) -> LinkedLineFold {
        let titleNeed = min(title ?? 0, titleFloor)
        var fold = LinkedLineFold(chipCount: chips.count)
        func fits() -> Bool {
            let hidden = chips.count - fold.chipCount
            let need = titleNeed
                + (fold.showsIdentifier ? identifier : 0)
                + chips.prefix(fold.chipCount).reduce(0, +)
                + (hidden > 0 ? overflow(hidden) : 0)
            return need <= room
        }
        if !fits(), title != nil { fold.showsIdentifier = false }
        while !fits(), fold.chipCount > 0 { fold.chipCount -= 1 }
        return fold
    }
}

/// One linked line: its leading icons, title, identifier, details and
/// attached chips, as many as `LinkedLineFold` finds room for.
struct LinkedLineLayout: Layout {
    enum Part: Equatable {
        /// Never hides.
        case fixed
        case title
        case identifier
        case chip
        /// The count that shows while exactly this many chips are folded.
        case overflow(Int)
    }

    fileprivate struct PartKey: LayoutValueKey {
        static let defaultValue = Part.fixed
    }

    static let spacing: CGFloat = 4

    private struct Placement {
        /// Nil for a hidden part.
        var frames: [CGRect?]
        var size: CGSize
    }

    private func arrange(_ subviews: Subviews, width: CGFloat?) -> Placement {
        let ideals = subviews.map { $0.sizeThatFits(.unspecified) }
        func indices(_ matches: (Part) -> Bool) -> [Int] { subviews.indices.filter { matches(subviews[$0][PartKey.self]) } }
        func gapped(_ index: Int) -> CGFloat { ideals[index].width > 0 ? ideals[index].width + Self.spacing : 0 }

        let title = indices { $0 == .title }.first
        let chips = indices { $0 == .chip }
        let fixed = indices { $0 == .fixed }.reduce(0) { $0 + gapped($1) }
        // The first part has no gap before it.
        let room = width.map { $0 - max(0, fixed - Self.spacing) - (title == nil ? 0 : Self.spacing) } ?? .infinity
        let fold = LinkedLineFold.fit(
            room: room,
            title: title.map { ideals[$0].width },
            identifier: indices { $0 == .identifier }.reduce(0) { $0 + gapped($1) },
            chips: chips.map(gapped),
            overflow: { hidden in indices { $0 == .overflow(hidden) }.reduce(0) { $0 + gapped($1) } }
        )

        let shownChips = Set(chips.prefix(fold.chipCount))
        func isShown(_ index: Int) -> Bool {
            switch subviews[index][PartKey.self] {
            case .fixed, .title: true
            case .identifier: fold.showsIdentifier
            case .chip: shownChips.contains(index)
            case .overflow(let count): count == chips.count - fold.chipCount
            }
        }
        var sizes = ideals
        if let title {
            let others = subviews.indices.filter { $0 != title && isShown($0) }.reduce(0) { $0 + gapped($1) }
            let offered = max(min(ideals[title].width, LinkedLineFold.titleFloor), (width ?? .infinity) - others)
            // Truncated text is narrower than its offer, and what follows
            // sits right after the ellipsis.
            if offered < ideals[title].width {
                sizes[title] = subviews[title].sizeThatFits(ProposedViewSize(width: offered, height: nil))
            }
        }
        let height = subviews.indices.filter(isShown).map { sizes[$0].height }.max() ?? 0
        var x: CGFloat = 0
        let frames = subviews.indices.map { index -> CGRect? in
            guard isShown(index) else { return nil }
            if x > 0, sizes[index].width > 0 { x += Self.spacing }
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
    /// A part `LinkedLineLayout` may hide, which it does by giving it no width.
    func foldablePart(_ part: LinkedLineLayout.Part) -> some View {
        fixedSize()
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
            .layoutValue(key: LinkedLineLayout.PartKey.self, value: part)
    }

    func titlePart() -> some View {
        layoutValue(key: LinkedLineLayout.PartKey.self, value: .title)
    }
}
