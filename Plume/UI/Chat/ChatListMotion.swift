import Foundation

/// Which pieces the chat list grows into place rather than drawing at size,
/// and which height changes it eases rather than snaps.
///
/// A piece that has just arrived starts at zero height, and that growth is
/// what pushes the conversation up.
enum ChatListMotion {
    /// How long the working indicator waits to grow in under a live group
    /// that just settled: about as long as the group's wipe takes to clear
    /// its live caption (`FadeWipeText.wipe`).
    static let indicatorHandoffDelay: TimeInterval = 0.3

    /// How long a fold takes to close up `height` points of rows: a
    /// quick base plus a term in the square root, capped, so a short fold
    /// stays brisk and a tall one is slower without dragging.
    static func foldDuration(height: CGFloat) -> TimeInterval {
        min(foldBase + foldPerRootPoint * sqrt(max(height, 0)), foldCap)
    }

    static let foldBase: TimeInterval = 0.3
    static let foldCap: TimeInterval = 0.75
    /// Reaches the cap at 900 pt, about a laptop viewport of folded rows.
    static let foldPerRootPoint: TimeInterval = 0.015

    /// A folding row's height at `progress` through its fold: the row
    /// spans `top` to `top + span` of a run `run` high, and the run closes
    /// from its top, so the row shrinks only once the rows above it are gone.
    /// The run's first `hidden` points are gone from the start.
    static func foldingHeight(
        top: CGFloat, span: CGFloat, run: CGFloat, hidden: CGFloat = 0, progress: CGFloat
    ) -> CGFloat {
        min(max(top + span - hidden - (run - hidden) * progress, 0), span)
    }

    /// The arrivals that wait `indicatorHandoffDelay` before growing in:
    /// the working indicator, when the live group above it settled in the
    /// same build because text followed it. The group's caption is still
    /// wiping from the activity to "Worked for", so an indicator growing in
    /// at once would read live beside it.
    static func delayedArrivals(previous: [ChatPiece], current: [ChatPiece], arrivals: Set<String>) -> Set<String> {
        guard arrivals.contains(ChatPieceSplitter.workingID) else { return [] }
        let wasLive = Set(previous.compactMap { piece -> String? in
            guard case .turnGroup(let group) = piece.content, group.activity != nil, !group.isExpanded else { return nil }
            return group.id
        })
        let settled = current.contains { piece in
            guard case .turnGroup(let group) = piece.content else { return false }
            return wasLive.contains(group.id) && group.activity == nil
        }
        return settled ? [ChatPieceSplitter.workingID] : []
    }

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
    /// `rows` looks up the messages behind both builds' user pieces. A
    /// departed optimistic row pairs first with the new row its `sentID`
    /// names, then with the earliest new row carrying its text, and only
    /// ever with a row the user sent: a task notification arriving in the
    /// same build grows in on its own. The pieces of a pair match by
    /// position within the row, and a new piece past the old row's last
    /// grows in like any arrival. The toggle row of the turn the old row
    /// opened hands off to the new row's, since the turn's key is the id of
    /// the message that opened it.
    ///
    /// The working indicator also hands off to the collapsed live turn's
    /// row when the row replaces it, so the line stays put rather than
    /// fading out while the row grows in beside it. And a turn's last group
    /// row hands off to the turn's row when the turn folds at its end: the
    /// group sits where the turn's row lands, right above the reply, so one
    /// row stays while the work above it closes up.
    static func handoffs(
        previous: [ChatPiece],
        current: [ChatPiece],
        rows: (String) -> ChatMessage?
    ) -> [String: String] {
        let currentIDs = Set(current.map(\.id))
        let previousIDs = Set(previous.map(\.id))
        var handoffs = indicatorHandoff(previous: previous, current: current, previousIDs: previousIDs, currentIDs: currentIDs)
            .merging(foldHandoffs(previous: previous, current: current, previousIDs: previousIDs, currentIDs: currentIDs)) { $1 }
        let currentMessageIDs = Set(current.map(\.messageID))
        let departed = orderedMessageIDs(of: previous) {
            $0.role == .user && OptimisticRow.isOptimistic(messageID: $0.messageID)
                && !currentIDs.contains($0.id) && !currentMessageIDs.contains($0.messageID)
        }.compactMap(rows)
        guard !departed.isEmpty else { return handoffs }
        let previousMessageIDs = Set(previous.map(\.messageID))
        let arrived = orderedMessageIDs(of: current) {
            $0.role == .user && !OptimisticRow.isOptimistic(messageID: $0.messageID)
                && !previousMessageIDs.contains($0.messageID)
        }.compactMap(rows)

        for (old, new) in pairs(departed: departed, arrived: arrived) {
            let oldPieces = previous.filter { $0.messageID == old }.map(\.id)
            let newPieces = current.filter { $0.messageID == new }.map(\.id)
            for (id, oldID) in zip(newPieces, oldPieces) {
                handoffs[id] = oldID
            }
            let oldToggle = ChatTurnCollapse.toggleID(old)
            let newToggle = ChatTurnCollapse.toggleID(new)
            if previousIDs.contains(oldToggle), currentIDs.contains(newToggle) {
                handoffs[newToggle] = oldToggle
            }
            let oldSummary = ChatTurnSummaryPiece.id(old)
            let newSummary = ChatTurnSummaryPiece.id(new)
            if previousIDs.contains(oldSummary), currentIDs.contains(newSummary) {
                handoffs[newSummary] = oldSummary
            }
        }
        return handoffs
    }

    private static func indicatorHandoff(
        previous: [ChatPiece],
        current: [ChatPiece],
        previousIDs: Set<String>,
        currentIDs: Set<String>
    ) -> [String: String] {
        guard let indicator = previous.first(where: { $0.content == .working }), !currentIDs.contains(indicator.id) else {
            return [:]
        }
        let row = current.first { piece in
            guard !previousIDs.contains(piece.id), case .turnGroup(let group) = piece.content else { return false }
            return group.activity != nil && !group.isExpanded
        }
        return row.map { [$0.id: indicator.id] } ?? [:]
    }

    private static func foldHandoffs(
        previous: [ChatPiece],
        current: [ChatPiece],
        previousIDs: Set<String>,
        currentIDs: Set<String>
    ) -> [String: String] {
        var lastGroup: [String: String] = [:]
        for piece in previous where !currentIDs.contains(piece.id) {
            guard case .turnGroup(let group) = piece.content else { continue }
            lastGroup[group.turnKey] = piece.id
        }
        guard !lastGroup.isEmpty else { return [:] }
        var handoffs: [String: String] = [:]
        for piece in current where !previousIDs.contains(piece.id) {
            guard case .turnToggle(let toggle) = piece.content, let group = lastGroup[toggle.turnKey] else { continue }
            handoffs[piece.id] = group
        }
        return handoffs
    }

    /// Each departed optimistic row paired with the arrived row that is its
    /// transcript copy: first the row its `sentID` names, then the earliest
    /// carrying its text, and only ever a row the user sent.
    static func pairs(departed: [ChatMessage], arrived: [ChatMessage]) -> [(old: String, new: String)] {
        var arrived = arrived.filter(\.isSentByUser)
        var pairs: [(old: String, new: String)] = []
        var unnamed: [ChatMessage] = []
        for row in departed {
            if let sentID = row.sentID,
               let index = arrived.firstIndex(where: { $0.id == sentID || $0.sentID == sentID }) {
                pairs.append((row.id, arrived.remove(at: index).id))
            } else {
                unnamed.append(row)
            }
        }
        for row in unnamed {
            let text = OptimisticRow.text(of: row)
            guard let index = arrived.firstIndex(where: { OptimisticRow.carries($0, text: text) }) else { continue }
            pairs.append((row.id, arrived.remove(at: index).id))
        }
        return pairs
    }

    /// `new`, plus the pairs of `carried` whose new piece is still in
    /// `current`. A second rebuild before the list updates finds nothing
    /// departing, so it would otherwise drop the first rebuild's pairs. The
    /// list ignores a pair whose old piece it no longer holds.
    ///
    /// The working indicator's pair is never carried: its id comes back
    /// every turn, so a carried pair would hand a later turn's indicator,
    /// and any anchor on it, to an old turn's row. Nor is a group's: the
    /// group comes back when the reader expands the turn, and a pair would
    /// keep it from folding away again.
    static func handoffs(_ new: [String: String], carrying carried: [String: String], current: [String]) -> [String: String] {
        guard !carried.isEmpty else { return new }
        let currentIDs = Set(current)
        let kept = carried.filter { pair in
            currentIDs.contains(pair.key) && pair.value != ChatPieceSplitter.workingID
                && !ChatTurnCollapse.Group.isID(pair.value)
        }
        return new.merging(kept) { new, _ in new }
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
