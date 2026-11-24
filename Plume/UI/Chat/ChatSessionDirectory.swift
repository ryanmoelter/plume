import SwiftUI

/// Finds a Plume session a chat names — its tab's parent, a child it
/// started, or any other open tab — and selects one.
///
/// Nil in the environment where no tab owns the chat, as inside a subagent's
/// own transcript.
struct ChatSessionDirectory {
    struct Session: Equatable {
        let facts: InfoPaneFacts.SessionFacts
        let isParent: Bool
        /// False for a session that is neither the tab's parent nor its child.
        var isRelated = true
    }

    /// Looks up a session id, or `"parent"`. Reads observable state, so a
    /// row calling this from `body` redraws as the session's status changes.
    let session: (String) -> Session?
    let select: (UUID) -> Void
}

extension EnvironmentValues {
    @Entry var chatSessionDirectory: ChatSessionDirectory?
}
