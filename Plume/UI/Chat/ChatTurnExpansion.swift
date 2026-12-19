import Foundation

/// The turns the reader expanded or collapsed by hand, overriding
/// `ChatTurnCollapse`'s default. Kept per tab in memory, like the reading
/// position, so a turn opened before a task switch is still open after it;
/// never persisted. Observable, so a change made from outside the list
/// rebuilds it. `ChatListCommands.reveal(pieceID:turnKey:)` makes one: it
/// expands the turn holding a piece and scrolls to the piece once the
/// rebuild brings it.
///
/// A turn find opens (`expandForFind`) remembers the override it replaced,
/// and folding puts exactly that back. Any other change to the turn hands it
/// to the reader, so find never folds a turn the reader has touched.
@MainActor
@Observable
final class ChatTurnExpansion {
    private(set) var overrides: [String: Bool] = [:]
    /// `ChatTurnCollapse.Policy.expandedGroups`: the live turns' groups the
    /// reader opened.
    private(set) var expandedGroups: [String: Set<String>] = [:]
    /// `ChatTurnCollapse.Policy.sentAt`: when the user sent each turn whose
    /// optimistic row a transcript copy replaced, keyed by the copy.
    @ObservationIgnored private(set) var sentAt: [String: Date] = [:]
    /// The turns find opened, each with the override it replaced.
    @ObservationIgnored private var openedByFind: [String: ReplacedOverride] = [:]
    /// The live turns' groups find opened, by turn.
    @ObservationIgnored private var groupsOpenedByFind: [String: Set<String>] = [:]

    private struct ReplacedOverride {
        var value: Bool?
    }

    func setExpanded(_ isExpanded: Bool, turn key: String) {
        openedByFind[key] = nil
        guard overrides[key] != isExpanded else { return }
        overrides[key] = isExpanded
    }

    func setExpanded(_ isExpanded: Bool, group id: String, turn key: String) {
        groupsOpenedByFind[key]?.remove(id)
        var groups = expandedGroups[key] ?? []
        if isExpanded { groups.insert(id) } else { groups.remove(id) }
        expandedGroups[key] = groups.isEmpty ? nil : groups
    }

    /// Moves the turn an optimistic row opened to the key of the transcript
    /// copy replacing it, since a turn is keyed by the message that opened
    /// it: its override, find's record of opening it, and when the row was
    /// sent. Call it before planning the build the copy arrives in, so the
    /// turn never folds shut in between.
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
            if let groups = expandedGroups.removeValue(forKey: old) { expandedGroups[new] = groups }
            if let replaced = openedByFind.removeValue(forKey: old) { openedByFind[new] = replaced }
            if let groups = groupsOpenedByFind.removeValue(forKey: old) { groupsOpenedByFind[new] = groups }
            if let sent = sentTimes[old] ?? nil { sentAt[new] = sent }
            moved[old] = new
        }
        if !moved.isEmpty { sentAt = sentAt.filter { present.contains($0.key) } }
        return moved
    }

    /// Opens a turn for find. Returns false when an override already holds
    /// it open, which stays the reader's.
    func expandForFind(turn key: String) -> Bool {
        guard overrides[key] != true else { return false }
        openedByFind[key] = ReplacedOverride(value: overrides[key])
        overrides[key] = true
        return true
    }

    /// Opens one group of a live turn for find, which folds it again with
    /// the turn. Returns false when the group is already open.
    func expandForFind(group id: String, turn key: String) -> Bool {
        guard expandedGroups[key]?.contains(id) != true else { return false }
        expandedGroups[key, default: []].insert(id)
        groupsOpenedByFind[key, default: []].insert(id)
        return true
    }

    /// Puts back the override find replaced, and folds the groups it
    /// opened. Returns false, changing nothing, once the turn has passed to
    /// the reader.
    func foldForFind(turn key: String) -> Bool {
        let groups = groupsOpenedByFind.removeValue(forKey: key) ?? []
        if !groups.isEmpty {
            let remaining = (expandedGroups[key] ?? []).subtracting(groups)
            expandedGroups[key] = remaining.isEmpty ? nil : remaining
        }
        guard let replaced = openedByFind.removeValue(forKey: key) else { return !groups.isEmpty }
        if overrides[key] != replaced.value { overrides[key] = replaced.value }
        return true
    }

    /// Hands a turn find opened to the reader, as it stands.
    func releaseFromFind(turn key: String) {
        openedByFind[key] = nil
        groupsOpenedByFind[key] = nil
    }

    func isOpenedByFind(turn key: String) -> Bool {
        openedByFind[key] != nil || groupsOpenedByFind[key]?.isEmpty == false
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
