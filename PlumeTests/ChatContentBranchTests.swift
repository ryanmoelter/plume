import Testing

@testable import Plume

/// A fork that failed to start shows its failure, never a list, even with
/// inherited history; a conversation with messages expects rows; anything
/// else waits only while a transcript is still coming.
@MainActor
struct ChatContentBranchTests {
    @Test func forkThatFailedToStartShowsNoRowsDespiteInheritedHistory() {
        let branch = ChatContentBranch.pick(
            forkFailedToStart: true, hasTranscriptMessages: false, hasConversationMessages: true, hasPlan: false
        )
        #expect(branch == .forkStartFailure)
        #expect(branch.rowsExpectation(hasConversationMessages: true, isTranscriptPending: true) == .noRows)
    }

    @Test func forkFailureWithItsOwnTranscriptShowsTheConversation() {
        let branch = ChatContentBranch.pick(
            forkFailedToStart: true, hasTranscriptMessages: true, hasConversationMessages: true, hasPlan: false
        )
        #expect(branch == .conversation)
        #expect(branch.rowsExpectation(hasConversationMessages: true, isTranscriptPending: false) == .showsRows)
    }

    @Test func planWithoutMessagesWaitsOnlyForAPendingTranscript() {
        let branch = ChatContentBranch.pick(
            forkFailedToStart: false, hasTranscriptMessages: false, hasConversationMessages: false, hasPlan: true
        )
        #expect(branch == .conversation)
        #expect(branch.rowsExpectation(hasConversationMessages: false, isTranscriptPending: true) == .waitingForTranscript)
        #expect(branch.rowsExpectation(hasConversationMessages: false, isTranscriptPending: false) == .noRows)
    }

    @Test func placeholderWaitsOnlyForAPendingTranscript() {
        let branch = ChatContentBranch.pick(
            forkFailedToStart: false, hasTranscriptMessages: false, hasConversationMessages: false, hasPlan: false
        )
        #expect(branch == .placeholder)
        #expect(branch.rowsExpectation(hasConversationMessages: false, isTranscriptPending: true) == .waitingForTranscript)
        #expect(branch.rowsExpectation(hasConversationMessages: false, isTranscriptPending: false) == .noRows)
    }
}
