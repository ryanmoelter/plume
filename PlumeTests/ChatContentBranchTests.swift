import Testing

@testable import Plume

/// A fork that failed to start shows its failure, never a list, even with
/// inherited history; a conversation with messages expects rows; anything
/// else waits only while a transcript is still coming.
@MainActor
struct ChatContentBranchTests {
    @Test func forkThatFailedToStartShowsNoRowsDespiteInheritedHistory() {
        let branch = ChatContentBranch.pick(
            failureReplacesConversation: true, hasTranscriptMessages: false, hasConversationMessages: true, hasPlan: false
        )
        #expect(branch == .failedStart)
        #expect(branch.rowsExpectation(hasConversationMessages: true, isTranscriptPending: true) == .noRows)
    }

    @Test func forkFailureWithItsOwnTranscriptShowsTheConversation() {
        let branch = ChatContentBranch.pick(
            failureReplacesConversation: true, hasTranscriptMessages: true, hasConversationMessages: true, hasPlan: false
        )
        #expect(branch == .conversation)
        #expect(branch.rowsExpectation(hasConversationMessages: true, isTranscriptPending: false) == .showsRows)
    }

    @Test func planWithoutMessagesWaitsOnlyForAPendingTranscript() {
        let branch = ChatContentBranch.pick(
            failureReplacesConversation: false, hasTranscriptMessages: false, hasConversationMessages: false, hasPlan: true
        )
        #expect(branch == .conversation)
        #expect(branch.rowsExpectation(hasConversationMessages: false, isTranscriptPending: true) == .waitingForTranscript)
        #expect(branch.rowsExpectation(hasConversationMessages: false, isTranscriptPending: false) == .noRows)
    }

    @Test func placeholderWaitsOnlyForAPendingTranscript() {
        let branch = ChatContentBranch.pick(
            failureReplacesConversation: false, hasTranscriptMessages: false, hasConversationMessages: false, hasPlan: false
        )
        #expect(branch == .placeholder)
        #expect(branch.rowsExpectation(hasConversationMessages: false, isTranscriptPending: true) == .waitingForTranscript)
        #expect(branch.rowsExpectation(hasConversationMessages: false, isTranscriptPending: false) == .noRows)
    }
}

/// A Codex tab waits for its transcript only while the history cache or a
/// session's handshake is still loading it.
@MainActor
struct CodexTranscriptArrivalTests {
    @Test func sessionThatFinishedLoadingHasNothingComing() {
        #expect(!CodexTranscriptArrival.isComing(
            hasThreadID: true, isRestoring: false, restoreFoundNoHistory: false, sessionLoadingHistory: false
        ))
    }

    @Test func sessionStillLoadingHistoryIsComing() {
        #expect(CodexTranscriptArrival.isComing(
            hasThreadID: true, isRestoring: false, restoreFoundNoHistory: true, sessionLoadingHistory: true
        ))
    }

    @Test func cacheLoadInFlightIsComing() {
        #expect(CodexTranscriptArrival.isComing(
            hasThreadID: true, isRestoring: true, restoreFoundNoHistory: false, sessionLoadingHistory: false
        ))
    }

    @Test func withoutSessionWaitsUntilTheCacheFindsNothing() {
        #expect(CodexTranscriptArrival.isComing(
            hasThreadID: true, isRestoring: false, restoreFoundNoHistory: false, sessionLoadingHistory: nil
        ))
        #expect(!CodexTranscriptArrival.isComing(
            hasThreadID: true, isRestoring: false, restoreFoundNoHistory: true, sessionLoadingHistory: nil
        ))
    }

    @Test func noThreadMeansNothingComing() {
        #expect(!CodexTranscriptArrival.isComing(
            hasThreadID: false, isRestoring: true, restoreFoundNoHistory: false, sessionLoadingHistory: true
        ))
    }
}
