import Foundation

/// Which kind of state a chat tab shows, and so whether its list mounts.
/// `ChatTabView.content` picks its view from this, and readiness derives
/// what the list will show from the same answer.
enum ChatContentBranch: Equatable {
    /// A fork that never started, shown in place of its inherited history.
    case forkStartFailure
    case conversation
    /// An empty, waiting, untrusted or failed state, with no list.
    case placeholder

    static func pick(
        forkFailedToStart: Bool,
        hasTranscriptMessages: Bool,
        hasConversationMessages: Bool,
        hasPlan: Bool
    ) -> ChatContentBranch {
        if forkFailedToStart && !hasTranscriptMessages { return .forkStartFailure }
        if hasConversationMessages || hasPlan { return .conversation }
        return .placeholder
    }

    func rowsExpectation(hasConversationMessages: Bool, isTranscriptPending: Bool) -> ChatRowsExpectation {
        switch self {
        case .forkStartFailure: .noRows
        case .conversation where hasConversationMessages: .showsRows
        case .conversation, .placeholder: isTranscriptPending ? .waitingForTranscript : .noRows
        }
    }
}
