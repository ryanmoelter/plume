#if DEBUG
import Foundation
import Testing
@testable import Plume

@MainActor
struct IssuesStateTests {
    private func makeState(_ scenario: String = "standard", failure: String? = nil) async -> IssuesState {
        let store = LinearStore(cacheDirectory: nil)
        store.browserFixture = LinearBrowserFixture(scenario: scenario, failure: failure)
        let state = IssuesState(store: store)
        state.configure(state.accounts)
        await state.request?.value
        return state
    }

    @Test func keepsDraftsByIssueAcrossNavigationAndRefresh() async {
        let state = await makeState()
        #expect(state.detail?.row.id == "APP-123")
        state.draft = "Keep this"
        state.select("APP-122")
        await state.request?.value
        #expect(state.draft.isEmpty)
        state.draft = "Different comment"
        state.select("APP-123")
        await state.request?.value
        state.configure(state.accounts)
        await state.request?.value
        #expect(state.draft == "Keep this")
        state.discardDisconnectedAccounts([])
        #expect(state.account == nil)
        #expect(state.rows.isEmpty)
        #expect(state.detail == nil)
        state.configure(state.accounts)
        await state.request?.value
        #expect(state.draft.isEmpty)
    }

    @Test func replacingViewerWithSameNameClearsDraftAndCancelsPendingPost() async {
        let store = LinearStore(cacheDirectory: nil)
        let original = LinearBrowserFixture(scenario: "standard")
        store.browserFixture = original
        let state = IssuesState(store: store)
        state.configure(state.accounts)
        await state.request?.value
        state.draft = "Private draft"
        state.post()
        let pending = state.request

        store.browserFixture = LinearBrowserFixture(scenario: "standard", viewerID: "another-alex")
        #expect(state.draft.isEmpty)
        state.configure(state.accounts)
        #expect(state.detail == nil)
        #expect(state.rows.isEmpty)
        await pending?.value
        await state.request?.value
        #expect(state.detail?.row.id == "APP-123")
        #expect(state.detail?.comments.count == 1)
        #expect(state.draft.isEmpty)
        #expect(!state.saving)

        store.browserFixture = original
        state.configure(state.accounts)
        await state.request?.value
        #expect(state.draft.isEmpty)
        #expect(state.detail?.comments.count == 1)
    }

    @Test func changingFilterSupersedesPendingDetail() async {
        let state = await makeState()
        state.select("APP-122")
        let old = state.request
        state.choose(.assignedToMe)
        await state.request?.value
        await old?.value
        #expect(state.rows.map(\.id) == ["APP-123", "APP-120", "APP-119"])
        #expect(state.detail?.row.id == "APP-123")
        #expect(state.detailError == nil)
    }

    @Test(arguments: [true, false])
    func remoteReassignmentRemovesStaleRowsOnDetailAndUpdate(legacy: Bool) async throws {
        let store = LinearStore(cacheDirectory: nil)
        let fixture = LinearBrowserFixture(scenario: "standard", viewerID: legacy ? nil : "alex")
        store.browserFixture = fixture
        let state = IssuesState(store: store)
        state.configure(state.accounts)
        state.choose(.assignedToMe)
        await state.request?.value

        _ = try await fixture.update(issueID: "APP-120", change: .assignee("maya"))
        _ = try await fixture.update(issueID: "APP-123", change: .assignee(nil))
        state.select("APP-120")
        await state.request?.value
        #expect(state.rows.map(\.id) == ["APP-119"])
        #expect(state.selectedID == "APP-119")
        #expect(state.detail?.row.id == "APP-119")

        _ = try await fixture.update(issueID: "APP-119", change: .assignee("sam"))
        state.update(.priority(1))
        await state.request?.value
        #expect(state.rows.isEmpty)
        #expect(state.selectedID == nil)
        #expect(state.detail == nil)
        #expect(!state.showDetail)
    }

    @Test func editsReachBothPanesAndReassignmentRemovesMyIssue() async {
        let state = await makeState()
        state.update(.priority(1))
        await state.request?.value
        state.update(.state("done"))
        await state.request?.value
        #expect(state.detail?.row.priority == 1)
        #expect(state.detail?.row.issue.stateType == .completed)
        #expect(state.rows.first == state.detail?.row)
        state.choose(.assignedToMe)
        await state.request?.value
        state.update(.assignee("maya"))
        await state.request?.value
        #expect(state.rows.map(\.id) == ["APP-120", "APP-119"])
        #expect(state.detail?.row.id == "APP-120")
    }

    @Test func postClearsOnlyAfterSuccessAndCannotSubmitTwice() async {
        let state = await makeState()
        state.draft = "   "
        state.post()
        #expect(!state.saving)
        state.draft = "I can reproduce this."
        state.post()
        state.post()
        await state.request?.value
        #expect(state.draft.isEmpty)
        #expect(state.detail?.comments.count == 2)
        #expect(state.detail?.comments.last?.body == "I can reproduce this.")
        state.reload()
        await state.request?.value
        #expect(state.detail?.comments.count == 2)
    }

    @Test func failedChangesKeepIssueAndDraft() async {
        let state = await makeState("read-only")
        let before = state.detail
        state.update(.priority(4))
        await state.request?.value
        #expect(state.saveError != nil)
        state.draft = "Retry me"
        state.post()
        await state.request?.value
        #expect(state.saveError != nil)
        #expect(state.draft == "Retry me")
        #expect(state.detail == before)
        #expect(!state.saving)
    }

    @Test func distinguishesEmptyListFromFailedListAndFailedDetail() async {
        let empty = await makeState("empty")
        #expect(empty.rows.isEmpty)
        #expect(empty.listError == nil)
        let failed = await makeState("error")
        #expect(failed.listError != nil)
        let missing = await makeState(failure: "detail")
        #expect(missing.detailError != nil)
        #expect(!missing.rows.isEmpty)
        #expect(missing.detail == nil)
    }
}
#endif
