import Foundation

/// Which kind of state a chat tab shows, and so whether its list mounts.
/// `ChatTabView.content` picks its view from this, and readiness derives
/// what the list will show from the same answer.
enum ChatContentBranch: Equatable {
    /// A start failure shown in place of messages that would hide it.
    case failedStart
    case conversation
    /// An empty, waiting, untrusted or failed state, with no list.
    case placeholder

    static func pick(
        failureReplacesConversation: Bool,
        hasTranscriptMessages: Bool,
        hasConversationMessages: Bool,
        hasPlan: Bool
    ) -> ChatContentBranch {
        if failureReplacesConversation && !hasTranscriptMessages { return .failedStart }
        if hasConversationMessages || hasPlan { return .conversation }
        return .placeholder
    }

    func rowsExpectation(hasConversationMessages: Bool, isTranscriptPending: Bool) -> ChatRowsExpectation {
        switch self {
        case .failedStart: .noRows
        case .conversation where hasConversationMessages: .showsRows
        case .conversation, .placeholder: isTranscriptPending ? .waitingForTranscript : .noRows
        }
    }
}

/// Whether a Codex tab with no transcript yet should wait for one.
enum CodexTranscriptArrival {
    /// `sessionLoadingHistory` is nil without a session. A session that has
    /// finished its handshake and still left no transcript has none to give.
    static func isComing(
        hasThreadID: Bool,
        isRestoring: Bool,
        restoreFoundNoHistory: Bool,
        sessionLoadingHistory: Bool?
    ) -> Bool {
        guard hasThreadID else { return false }
        if isRestoring { return true }
        guard let sessionLoadingHistory else { return !restoreFoundNoHistory }
        return sessionLoadingHistory
    }
}
