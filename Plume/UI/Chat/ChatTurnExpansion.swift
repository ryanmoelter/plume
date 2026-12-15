import Foundation

/// The turns the reader expanded or collapsed by hand, overriding
/// `ChatTurnCollapse`'s default. Kept per tab in memory, like the reading
/// position, so a turn opened before a task switch is still open after it;
/// never persisted. Observable, so a change made from outside the list
/// rebuilds it. `ChatListCommands.reveal(pieceID:turnKey:)` makes one: it
/// expands the turn holding a piece and scrolls to the piece once the
/// rebuild brings it.
@MainActor
@Observable
final class ChatTurnExpansion {
    private(set) var overrides: [String: Bool] = [:]
    /// `ChatTurnCollapse.Policy.sentAt`: when the user sent each turn whose
    /// optimistic row a transcript copy replaced, keyed by the copy.
    @ObservationIgnored private(set) var sentAt: [String: Date] = [:]

    func setExpanded(_ isExpanded: Bool, turn key: String) {
        guard overrides[key] != isExpanded else { return }
        overrides[key] = isExpanded
    }

    /// Moves the turn an optimistic row opened to the key of the transcript
    /// copy replacing it, since a turn is keyed by the message that opened
    /// it: its override, and when the row was sent. Call it before planning
    /// the build the copy arrives in, so the turn never folds shut in
    /// between.
    ///
    /// `departing` are the optimistic rows the last build showed, and
    /// `shown` its pieces, so a row already on screen with the same text is
    /// never taken for the copy. Returns each moved key's new key.
    func handOver(departing rows: [ChatMessage], shown: [ChatPiece], to messages: [ChatMessage]) -> [String: String] {
        guard !rows.isEmpty else { return [:] }
        let present = Set(messages.lazy.filter { $0.role == .user }.map(\.id))
        let departed = rows.filter { !present.contains($0.id) }
        guard !departed.isEmpty else { return [:] }
        let shownIDs = Set(shown.map(\.messageID))
        let order = Dictionary(shown.enumerated().map { ($1.messageID, $0) }) { first, _ in first }
        let arrived = messages.filter {
            $0.role == .user && !OptimisticRow.isOptimistic(messageID: $0.id) && !shownIDs.contains($0.id)
        }
        var moved: [String: String] = [:]
        let ordered = departed.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
        let sentTimes = Dictionary(departed.map { ($0.id, $0.timestamp) }) { first, _ in first }
        for (old, new) in ChatListMotion.pairs(departed: ordered, arrived: arrived) {
            if let value = overrides.removeValue(forKey: old) { overrides[new] = value }
            if let sent = sentTimes[old] ?? nil { sentAt[new] = sent }
            moved[old] = new
        }
        if !moved.isEmpty { sentAt = sentAt.filter { present.contains($0.key) } }
        return moved
    }

    /// Back to `ChatTurnCollapse`'s default, which may be open.
    func clearOverride(turn key: String) {
        guard overrides[key] != nil else { return }
        overrides[key] = nil
    }

    private static var byTab: [UUID: ChatTurnExpansion] = [:]

    static func forTab(_ tabID: UUID) -> ChatTurnExpansion {
        if let existing = byTab[tabID] { return existing }
        let expansion = ChatTurnExpansion()
        byTab[tabID] = expansion
        return expansion
    }

    static func forget(tabID: UUID) {
        byTab.removeValue(forKey: tabID)
    }
}
