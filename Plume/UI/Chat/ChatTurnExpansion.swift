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

    func setExpanded(_ isExpanded: Bool, turn key: String) {
        guard overrides[key] != isExpanded else { return }
        overrides[key] = isExpanded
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
