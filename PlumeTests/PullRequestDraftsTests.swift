import Testing
@testable import Plume

@MainActor
struct PullRequestDraftsTests {
    @Test func oneRecordPerPullRequestOutlivesItsViews() {
        let reference = PullRequestReference(owner: "o", repo: "drafts-\(#line)", number: 1)
        let drafts = PullRequestDrafts.forPullRequest(reference)
        drafts.setReply("half typed", toThread: "T1")
        drafts.setExpanded(true, thread: "T1")
        drafts.comment = "a comment"

        let again = PullRequestDrafts.forPullRequest(reference)
        #expect(again === drafts)
        #expect(again.reply(toThread: "T1") == "half typed")
        #expect(again.isExpanded("T1") == true)
        #expect(again.isExpanded("T2") == nil)
        #expect(PullRequestDrafts.forPullRequest(PullRequestReference(owner: "o", repo: "drafts-\(#line)", number: 2)) !== drafts)
    }

    @Test func anEmptyReplyLeavesNothingBehind() {
        let drafts = PullRequestDrafts()
        drafts.setReply("x", toThread: "T1")
        drafts.setReply("", toThread: "T1")
        #expect(drafts.replies.isEmpty)
    }
}
