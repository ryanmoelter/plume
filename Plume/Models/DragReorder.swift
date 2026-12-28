import CoreGraphics
import Foundation

/// Where a dragged item lands among its neighbors along one axis.
///
/// The list draws the item's blank space while the drag moves, so its live
/// layout depends on the last answer. These functions first take the blank
/// back out, which makes the answer depend on the pointer alone: a still
/// pointer never flips between two gaps.
nonisolated enum DragReorder {
    struct Item<ID: Hashable>: Equatable {
        let id: ID
        let span: ClosedRange<CGFloat>

        var length: CGFloat { span.upperBound - span.lowerBound }
    }

    /// `items` as they are drawn. For a moment after a move their spans are
    /// still the last layout's, which the new order doesn't match.
    static func inLayoutOrder<ID>(_ items: [Item<ID>]) -> [Item<ID>] {
        items.sorted { $0.span.lowerBound < $1.span.lowerBound }
    }

    /// `items`, in layout order, as they sit once `held` are gone and the
    /// rest close up over them.
    static func closedUp<ID>(_ items: [Item<ID>], without held: Set<ID>, spacing: CGFloat) -> [Item<ID>] {
        var shift: CGFloat = 0
        return items.compactMap { item in
            guard !held.contains(item.id) else {
                shift += item.length + spacing
                return nil
            }
            return Item(id: item.id, span: (item.span.lowerBound - shift)...(item.span.upperBound - shift))
        }
    }

    /// The gap whose blank would sit closest under a held item centered at
    /// `center`. Gap `i` sits before item `i` of `rest`, and gap `rest.count`
    /// after the last one. `start` is where the list's first item begins.
    static func gap<ID>(
        center: CGFloat,
        length: CGFloat,
        among rest: [Item<ID>],
        start: CGFloat,
        spacing: CGFloat
    ) -> Int {
        let blankStarts = [start] + rest.map { $0.span.upperBound + spacing }
        let distances = blankStarts.map { abs($0 + length / 2 - center) }
        return distances.indices.min { distances[$0] < distances[$1] } ?? 0
    }

    /// The position in `all` of gap `gap` among the shown items `rest`, or nil
    /// for the end. `held`'s own gap is where it already is, which hidden
    /// items may separate from the next shown one.
    static func position<ID: Hashable>(ofGap gap: Int, among rest: [ID], held: Set<ID>, in all: [ID]) -> Int? {
        let next = rest.indices.contains(gap) ? rest[gap] : nil
        if let own = all.firstIndex(where: held.contains),
           all[own...].first(where: { !held.contains($0) && rest.contains($0) }) == next {
            return own
        }
        return next.flatMap(all.firstIndex)
    }

    /// The answer for `center`, or `current` while that is still the answer
    /// within `slack` of it, so an unsteady hand on the line between two gaps
    /// doesn't flip them.
    static func steady<Answer: Equatable>(
        _ center: CGFloat,
        keeping current: Answer?,
        slack: CGFloat = 6,
        answer: (CGFloat) -> Answer?
    ) -> Answer? {
        if let current, answer(center - slack) == current || answer(center + slack) == current { return current }
        return answer(center)
    }
}
