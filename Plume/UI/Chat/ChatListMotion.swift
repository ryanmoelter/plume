import Foundation

/// Which pieces the chat list grows into place rather than drawing at size,
/// and which height changes it eases rather than snaps.
///
/// A piece that has just arrived starts at zero height, and that growth is
/// what pushes the conversation up.
enum ChatListMotion {
    /// The ids in `current` that `previous` did not have.
    ///
    /// Empty on the first build, which has no previous ids: a tab opening
    /// should show its conversation rather than play it.
    static func arrivals(previous: [String], current: [String]) -> Set<String> {
        guard !previous.isEmpty else { return [] }
        return Set(current).subtracting(previous)
    }

    /// The pieces of a transcript row that just replaced an optimistic row,
    /// each keyed to the optimistic piece it takes over from. The list
    /// treats each pair as one row changing hands: no grow-in for the new
    /// piece, and the old one's height and anchors carry over.
    ///
    /// Departed optimistic rows pair in order with user rows new to this
    /// build, and their pieces pair by position within the row.
    static func handoffs(previous: [ChatPiece], current: [ChatPiece]) -> [String: String] {
        let currentIDs = Set(current.map(\.id))
        let departed = orderedMessageIDs(of: previous) {
            OptimisticRow.isOptimistic(messageID: $0.messageID) && !currentIDs.contains($0.id)
        }
        guard !departed.isEmpty else { return [:] }
        let previousMessageIDs = Set(previous.map(\.messageID))
        let arrived = orderedMessageIDs(of: current) {
            $0.role == .user && !OptimisticRow.isOptimistic(messageID: $0.messageID)
                && !previousMessageIDs.contains($0.messageID)
        }
        var handoffs: [String: String] = [:]
        for (old, new) in zip(departed, arrived) {
            let oldPieces = previous.filter { $0.messageID == old }.map(\.id)
            let newPieces = current.filter { $0.messageID == new }.map(\.id)
            for (index, id) in newPieces.enumerated() {
                handoffs[id] = oldPieces[min(index, oldPieces.count - 1)]
            }
        }
        return handoffs
    }

    private static func orderedMessageIDs(of pieces: [ChatPiece], where include: (ChatPiece) -> Bool) -> [String] {
        var seen: Set<String> = []
        return pieces.compactMap { piece in
            guard include(piece), seen.insert(piece.messageID).inserted else { return nil }
            return piece.messageID
        }
    }

    /// A change under a point is invisible, but easing it would re-lay out
    /// the list on every frame of the ease, and realizing a row often
    /// measures it a fraction of a point off its last measurement.
    static func easesHeightChange(from: CGFloat, to: CGFloat) -> Bool {
        abs(to - from) >= 1
    }
}
