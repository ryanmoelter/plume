import CoreGraphics

/// Where the list scrolls when a turn's row or group opens or closes.
enum ChatToggleScroll {
    /// The index of the last piece of what the row at `rowIndex` covers:
    /// the run of pieces right after it that the toggle brought, and for a
    /// turn's row, every piece of the turn.
    static func itemEnd(after rowIndex: Int, in pieces: [ChatPiece], turnKey: String?, previousIDs: Set<String>) -> Int {
        var end = rowIndex
        while end + 1 < pieces.count, !previousIDs.contains(pieces[end + 1].id) { end += 1 }
        if let turnKey, let last = pieces.lastIndex(where: { $0.turnKey == turnKey }) { end = max(end, last) }
        return end
    }

    /// Whether nothing but the working indicator follows the piece at `end`.
    static func endsAtBottom(_ end: Int, in pieces: [ChatPiece]) -> Bool {
        pieces[(end + 1)...].allSatisfy(\.content.isActivityIndicator)
    }

    /// How far above the viewport's top the row's slot should start, given
    /// where it starts now, so the row and the `itemHeight` below it from
    /// its slot top show between the insets. An item taller than that shows
    /// from its row down. Negative leaves room above the row.
    static func distance(
        current: CGFloat,
        itemHeight: CGFloat,
        viewport: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat
    ) -> CGFloat {
        let rowAtTop = -leadingInset
        let endAtBottom = itemHeight - (viewport - trailingInset)
        return min(rowAtTop, max(current, endAtBottom))
    }
}
