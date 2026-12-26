#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Plume

@MainActor
struct IssuesStateTests {
    private func makeState(_ scenario: String = "standard", failure: String? = nil) async -> IssuesState {
        let store = LinearStore(cacheDirectory: nil)
        store.browserFixture = LinearBrowserFixture(scenario: scenario, failure: failure)
        let state = IssuesState(store: store, drafts: DraftStore())
        state.configure(state.accounts)
        await state.request?.value
        return state
    }

    private func open(_ state: IssuesState, _ id: String = "APP-123") async throws -> IssueDetailState {
        let account = try #require(state.account)
        let session = state.open(account, issueID: id)
        await session.request?.value
        return session
    }

    @Test func firstPresentationLoadsIssuesBeforeAnyAccountWasSelected() async throws {
        let store = LinearStore(cacheDirectory: nil)
        let fixture = LinearBrowserFixture(scenario: "standard")
        store.browserFixture = fixture
        let state = IssuesState(store: store, drafts: DraftStore())
        #expect(state.listValue == "loading")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
        }
        let host = NSHostingView(rootView: IssuesView(state: state, selectedIssue: nil, openIssue: { _, _ in }))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let deadline = ContinuousClock.now + .seconds(2)
        while state.request == nil && ContinuousClock.now < deadline { await Task.yield() }
        let request = try #require(state.request)
        await request.value
        #expect(state.account == fixture.account)
        #expect(state.rows.first?.id == "APP-123")
    }

    @Test func closingATabDropsItsContentButNotItsDraft() async throws {
        let state = await makeState()
        let account = try #require(state.account)
        let first = try await open(state)
        let before = try #require(first.detail)
        first.draft = "Keep this"
        let other = try await open(state, "APP-122")
        #expect(other.draft.isEmpty)
        other.draft = "Different comment"
        let reopened = state.open(account, issueID: "APP-123")
        #expect(reopened === first)
        #expect(reopened.detail == before)
        #expect(reopened.draft == "Keep this")
        await reopened.request?.value
        #expect(other.draft == "Different comment")
        state.keepOpen([IssueTabTarget(orgID: account.id, issueID: "APP-123", identifier: "APP-123")])
        #expect(state.session(for: account, issueID: "APP-123") === first)
        #expect(state.session(for: account, issueID: "APP-122") == nil)
        #expect(state.open(account, issueID: "APP-122").draft == "Different comment")
        state.discardDisconnectedAccounts([])
        #expect(state.account == nil)
        #expect(state.rows.isEmpty)
        #expect(first.detail == nil)
        #expect(first.draft.isEmpty)
    }

    @Test func replacingViewerWithSameNameClearsDraftAndCancelsPendingPost() async throws {
        let store = LinearStore(cacheDirectory: nil)
        let original = LinearBrowserFixture(scenario: "standard")
        store.browserFixture = original
        let state = IssuesState(store: store, drafts: DraftStore())
        state.configure(state.accounts)
        await state.request?.value
        let first = try await open(state)
        first.draft = "Private draft"
        first.post()
        let pending = first.request

        store.browserFixture = LinearBrowserFixture(scenario: "standard", viewerID: "another-alex")
        state.configure(state.accounts)
        #expect(first.draft.isEmpty)
        #expect(first.detail == nil)
        #expect(state.rows.isEmpty)
        await pending?.value
        await state.request?.value
        let second = try await open(state)
        #expect(second.detail?.row.id == "APP-123")
        #expect(second.detail?.comments.count == 1)
        #expect(second.draft.isEmpty)
        #expect(!second.saving)

        store.browserFixture = original
        state.configure(state.accounts)
        await state.request?.value
        let restored = try await open(state)
        #expect(restored.draft.isEmpty)
        #expect(restored.detail?.comments.count == 1)
    }

    @Test func filterSwitchSupersedesPendingListAndShowsCachedRowsImmediately() async {
        let state = await makeState()
        let cycle = state.rows
        state.choose(.assignedToMe)
        #expect(state.loadingFirstPage)
        let old = state.request
        state.choose(.currentCycle)
        #expect(!state.loadingFirstPage)
        #expect(state.rows == cycle)
        await state.request?.value
        await old?.value
        #expect(state.rows == cycle)
        state.choose(.assignedToMe)
        await state.request?.value
        #expect(state.rows.map(\.id) == ["APP-123", "APP-120", "APP-119"])
    }

    @Test(arguments: [true, false])
    func remoteReassignmentRemovesRowsButKeepsTabsOpen(legacy: Bool) async throws {
        let store = LinearStore(cacheDirectory: nil)
        let fixture = LinearBrowserFixture(scenario: "standard", viewerID: legacy ? nil : "alex")
        store.browserFixture = fixture
        let state = IssuesState(store: store, drafts: DraftStore())
        state.configure(state.accounts)
        state.choose(.assignedToMe)
        await state.request?.value

        _ = try await fixture.update(issueID: "APP-120", change: .assignee("maya"))
        _ = try await fixture.update(issueID: "APP-123", change: .assignee(nil))
        let tab = try await open(state, "APP-120")
        _ = try await open(state, "APP-123")
        #expect(state.rows.map(\.id) == ["APP-119"])
        #expect(tab.detail?.row.id == "APP-120")

        let last = try await open(state, "APP-119")
        _ = try await fixture.update(issueID: "APP-119", change: .assignee("sam"))
        last.update(.priority(1))
        await last.request?.value
        #expect(state.rows.isEmpty)
        #expect(last.detail?.row.assigneeID == "sam")

        state.reload()
        await state.request?.value
        #expect(state.rows.isEmpty)
        last.update(.assignee("alex"))
        await last.request?.value
        #expect(state.rows.map(\.id) == ["APP-119"])
    }

    @Test func listUpdateSupersedesAnInFlightFirstDetailRead() async throws {
        let state = await makeState()
        let row = try #require(state.rows.first)
        let session = state.open(try #require(state.account), issueID: row.id)
        let first = try #require(session.request)
        session.accept(row)
        #expect(first.isCancelled)
        #expect(session.loading)
        await session.request?.value
        #expect(session.detail?.row.id == row.id)
    }

    @Test func listRefreshUpdatesOpenDetailWithoutClearingDraft() async throws {
        let store = LinearStore(cacheDirectory: nil)
        let fixture = LinearBrowserFixture(scenario: "standard")
        store.browserFixture = fixture
        let state = IssuesState(store: store, drafts: DraftStore())
        state.configure(state.accounts)
        await state.request?.value
        let session = try await open(state)
        let cached = try #require(session.detail)
        session.draft = "Keep this draft"
        _ = try await fixture.update(issueID: cached.row.id, change: .priority(1))
        let comment = try await fixture.comment(issueID: cached.row.id, body: "New remote comment")

        state.reload()
        await state.request?.value
        #expect(session.detail?.row.priority == 1)
        #expect(!session.loading)
        #expect(!session.refreshing)
        await session.request?.value
        #expect(session.detail?.comments.last == comment)
        #expect(session.detail?.activity.last?.action == "set priority to Urgent")
        #expect(session.draft == "Keep this draft")
    }

    @Test func editsReachBothCachedListsAndSurvivePendingRefresh() async throws {
        let state = await makeState()
        let session = try await open(state)
        state.choose(.assignedToMe)
        await state.request?.value
        session.refresh()
        let refresh = session.request
        session.update(.priority(1))
        #expect(refresh?.isCancelled == true)
        #expect(!session.refreshing)
        await session.request?.value
        await refresh?.value
        session.update(.state("done"))
        await session.request?.value
        #expect(session.detail?.row.priority == 1)
        #expect(session.detail?.row.issue.stateType == .completed)
        #expect(state.rows.first == session.detail?.row)
        session.update(.assignee("maya"))
        await session.request?.value
        #expect(state.rows.map(\.id) == ["APP-120", "APP-119"])
        state.choose(.currentCycle)
        #expect(state.rows.first == session.detail?.row)
        await state.request?.value
        #expect(state.rows.first == session.detail?.row)
    }

    @Test func explicitRefreshKeepsCachedDetailAndIgnoresRepeatRequests() async throws {
        let store = LinearStore(cacheDirectory: nil)
        let fixture = LinearBrowserFixture(scenario: "standard")
        store.browserFixture = fixture
        let state = IssuesState(store: store, drafts: DraftStore())
        state.configure(state.accounts)
        await state.request?.value
        let session = try await open(state)
        let cached = try #require(session.detail)
        session.draft = "Keep this draft"
        _ = try await fixture.comment(issueID: cached.row.id, body: "New remote comment")

        session.refresh()
        let refresh = try #require(session.request)
        #expect(session.refreshing)
        #expect(!session.loading)
        #expect(session.detail == cached)
        session.refresh()
        #expect(!refresh.isCancelled)

        await refresh.value
        #expect(!session.refreshing)
        #expect(session.detail?.comments.last?.body == "New remote comment")
        #expect(session.draft == "Keep this draft")
    }

    @Test func passiveReopenOnlyShowsProgressWhenTheUserRefreshes() async throws {
        let state = await makeState()
        let account = try #require(state.account)
        let session = try await open(state)

        state.open(account, issueID: "APP-123")
        let background = try #require(session.request)
        #expect(!session.loading)
        #expect(!session.refreshing)
        session.refresh()
        #expect(session.refreshing)
        #expect(!background.isCancelled)

        await background.value
        #expect(!session.refreshing)
    }

    @Test func secondStartedStateKeepsItsProgressAcrossIssueViews() async throws {
        let state = await makeState()
        let account = try #require(state.account)
        let row = try #require(state.rows.first { $0.id == "APP-122" })
        #expect(state.issue(for: row, in: account).startedProgress == .threeQuarters)
        let target = state.tabTarget(for: row, in: account)
        #expect(target.lastStatus?.progress == .threeQuarters)

        let parent = try await open(state)
        let related = try #require(parent.detail?.related.first { $0.id == row.id })
        #expect(state.issue(for: related, in: account).startedProgress == .threeQuarters)
        #expect(state.tabTarget(for: related, in: account).lastStatus?.progress == .threeQuarters)

        let session = try await open(state, row.id)
        let detail = try #require(session.detail)
        #expect(state.issue(for: detail.row, in: account).startedProgress == .threeQuarters)
        #expect(state.issue(for: row, in: account).startedProgress == .threeQuarters)
        #expect(state.tabStatus(for: target)?.progress == .threeQuarters)
        state.keepOpen([])
        let restored = try JSONDecoder().decode(IssueTabTarget.self, from: JSONEncoder().encode(target))
        #expect(state.tabStatus(for: restored)?.progress == .threeQuarters)
    }

    @Test func tabStatusUsesTheOpeningRowThenTracksWorkflowChanges() async throws {
        let state = await makeState()
        let account = try #require(state.account)
        let row = try #require(state.rows.first)
        let target = state.tabTarget(for: row, in: account)
        #expect(state.tabStatus(for: target)?.type == .started)

        let session = try await open(state, row.id)
        session.update(.state("done"))
        await session.request?.value
        #expect(state.tabStatus(for: target)?.type == .completed)

        let related = try #require(session.detail?.related.first)
        let relatedTarget = state.tabTarget(for: related, in: account)
        #expect(state.tabStatus(for: relatedTarget)?.type == related.issue.stateType)
        let otherWorkspace = IssueTabTarget(orgID: "different", issueID: row.id, identifier: row.issue.identifier)
        #expect(state.tabStatus(for: otherWorkspace) == nil)

        session.update(.state("canceled"))
        await session.request?.value
        #expect(state.tabStatus(for: target)?.type == .canceled)
    }

    @Test func movingBetweenCyclesUpdatesTheCachedListWithoutClosingTheIssue() async throws {
        let state = await makeState()
        let session = try await open(state)
        session.update(.cycle("c25"))
        await session.request?.value
        #expect(session.detail?.row.cycle == "Cycle 25")
        #expect(!state.rows.contains { $0.id == "APP-123" })
        session.update(.cycle("c24"))
        await session.request?.value
        #expect(state.rows.first == session.detail?.row)
        session.update(.cycle(nil))
        await session.request?.value
        #expect(session.detail?.row.cycle == nil)
        #expect(!state.rows.contains { $0.id == "APP-123" })
    }

    @Test func propertiesUseTeamChoicesAndSupportClearing() async throws {
        let state = await makeState()
        let session = try await open(state)
        let estimate = try #require(session.detail?.estimates.first { $0.name == "L" })
        for change in [LinearBrowserChange.estimate(estimate.value), .project("desktop"), .addLabel("design"), .dueDate("2028-02-29")] {
            session.update(change)
            await session.request?.value
            #expect(session.saveError == nil)
        }
        let detail = try #require(session.detail)
        #expect(detail.estimateName == "L")
        #expect(detail.row.project == "Desktop")
        #expect(detail.selectedLabels.contains { $0.id == "design" })
        #expect(detail.row.issue.dueDate == "2028-02-29")
        for change in [LinearBrowserChange.estimate(nil), .project(nil), .removeLabel("design"), .dueDate(nil)] {
            session.update(change)
            await session.request?.value
            #expect(session.saveError == nil)
        }
        let cleared = try #require(session.detail)
        #expect(cleared.estimateName == nil)
        #expect(cleared.row.project == nil)
        #expect(!cleared.selectedLabels.contains { $0.id == "design" })
        #expect(cleared.row.issue.dueDate == nil)
        #expect(state.rows.first == cleared.row)
    }

    @Test func sortUsesWorkflowOrderUrgencyAndReversibleDirection() async throws {
        let state = await makeState()
        state.sort = .priority
        #expect(state.rows.map(\.id) == ["APP-120", "APP-123", "APP-122", "APP-121"])
        state.descending.toggle()
        #expect(state.rows.map(\.id) == ["APP-121", "APP-122", "APP-123", "APP-120"])
        state.sort = .status
        #expect(state.rows.map(\.id) == ["APP-121", "APP-123", "APP-122", "APP-120"])
        state.sort = .identifier
        #expect(state.rows.map(\.id) == ["APP-120", "APP-121", "APP-122", "APP-123"])
        state.sort = .updated
        let session = try await open(state, "APP-121")
        session.update(.priority(1))
        await session.request?.value
        #expect(state.rows.first?.id == "APP-121")
    }

    @Test func postClearsOnlyAfterSuccessAndCannotSubmitTwice() async throws {
        let state = await makeState()
        let session = try await open(state)
        session.draft = "   "
        session.post()
        #expect(!session.saving)
        session.draft = "I can reproduce this."
        session.post()
        session.post()
        await session.request?.value
        #expect(session.draft.isEmpty)
        #expect(session.detail?.comments.count == 2)
        #expect(session.detail?.comments.last?.body == "I can reproduce this.")
        session.reload()
        await session.request?.value
        #expect(session.detail?.comments.count == 2)
    }

    @Test func failedChangesKeepIssueAndDraft() async throws {
        let state = await makeState("read-only")
        let session = try await open(state)
        let before = session.detail
        session.update(.priority(4))
        await session.request?.value
        #expect(session.saveError != nil)
        session.draft = "Retry me"
        session.post()
        await session.request?.value
        #expect(session.saveError != nil)
        #expect(session.draft == "Retry me")
        #expect(session.detail == before)
        #expect(!session.saving)
    }

    @Test func distinguishesEmptyListFromFailedListAndFailedDetail() async throws {
        let empty = await makeState("empty")
        #expect(empty.rows.isEmpty)
        #expect(empty.listError == nil)
        empty.reload()
        #expect(!empty.loadingFirstPage)
        await empty.request?.value
        let failed = await makeState("error")
        #expect(failed.listError != nil)
        let missing = await makeState(failure: "detail")
        let session = try await open(missing)
        #expect(session.detailError != nil)
        #expect(!missing.rows.isEmpty)
        #expect(session.detail == nil)
    }

    // MARK: - Lost replies

    @Test func aCommentWhoseReplyWasLostShowsAsPosted() async throws {
        let (state, fixture) = await makeFixtureState()
        let session = try await open(state)
        await fixture.setFailure("comment-reply")
        session.draft = "Landed anyway"
        session.post()
        await session.request?.value
        #expect(session.detail?.comments.map(\.body).filter { $0 == "Landed anyway" }.count == 1)
        #expect(session.draft.isEmpty)
        #expect(session.saveError == nil)
    }

    @Test func retryingALostCommentNeverPostsItTwice() async throws {
        let (state, fixture) = await makeFixtureState()
        let session = try await open(state)
        await fixture.setFailure("comment-reply,detail")
        session.draft = "Once only"
        session.post()
        await session.request?.value
        #expect(session.saveError == "The request timed out.")
        #expect(session.draft == "Once only")

        await fixture.setFailure("detail")
        session.draft = ""
        session.draft = "Once only\n"
        session.post()
        await session.request?.value
        #expect(session.saveError == nil)
        #expect(session.draft.isEmpty)

        await fixture.setFailure(nil)
        session.reload()
        await session.request?.value
        #expect(session.detail?.comments.filter { $0.body == "Once only" }.count == 1)

        session.draft = "Once only"
        session.post()
        await session.request?.value
        #expect(session.detail?.comments.filter { $0.body == "Once only" }.count == 2)
    }

    @Test func aLostCommentIsRecognizedAfterItsTabReopens() async throws {
        let (state, fixture) = await makeFixtureState()
        let account = try #require(state.account)
        let session = try await open(state)
        await fixture.setFailure("comment-reply,detail")
        session.draft = "Once only"
        session.post()
        await session.request?.value
        session.draft = "Once only\n"
        state.keepOpen([])

        await fixture.setFailure(nil)
        let reopened = state.open(account, issueID: "APP-123")
        #expect(reopened.draft == "Once only\n")
        await reopened.request?.value
        #expect(reopened.draft.isEmpty)
        #expect(reopened.detail?.comments.filter { $0.body == "Once only" }.count == 1)
    }

    @Test func aLostUpdateReplyRefetchesTheIssue() async throws {
        let (state, fixture) = await makeFixtureState()
        let session = try await open(state)
        await fixture.setFailure("update-reply")
        session.update(.priority(1))
        await session.request?.value
        #expect(session.saveError == "The request timed out.")
        #expect(session.detail?.row.priority == 1)
    }

    // MARK: - Drafts

    @Test func aSaveThatFailsAfterItsTabClosedKeepsDraftAndError() async throws {
        let (state, fixture) = await makeFixtureState()
        let account = try #require(state.account)
        let session = try await open(state)
        await fixture.setFailure("comment")
        session.draft = "Half written"
        session.post()
        state.keepOpen([])
        await session.request?.value
        let reopened = state.open(account, issueID: "APP-123")
        #expect(reopened.draft == "Half written")
        #expect(reopened.saveError != nil)
    }

    @Test func aDraftOutlivesItsWindowButNeverReachesAnotherViewer() async throws {
        let drafts = DraftStore()
        let store = LinearStore(cacheDirectory: nil)
        let original = LinearBrowserFixture(scenario: "standard")
        store.browserFixture = original
        let first = IssuesState(store: store, drafts: drafts)
        first.configure(first.accounts)
        await first.request?.value
        try await open(first).draft = "Mine"

        let second = IssuesState(store: store, drafts: drafts)
        second.configure(second.accounts)
        await second.request?.value
        #expect(try await open(second).draft == "Mine")

        store.browserFixture = LinearBrowserFixture(scenario: "standard", viewerID: "another-alex")
        let third = IssuesState(store: store, drafts: drafts)
        let account = try #require(third.accounts.first)
        #expect(third.open(account, issueID: "APP-123").draft.isEmpty)
        third.configure(third.accounts)
        store.browserFixture = original
        #expect(third.open(original.account, issueID: "APP-123").draft.isEmpty)
    }

    // MARK: - List loading

    @Test func readingAnIssueLeavesAPendingListAlone() async throws {
        let (state, gate, _, _) = try await makeGatedState()
        #expect(await gate.calls("list") == 1)
        await gate.allow(0, "list")
        state.reload()
        let refresh = try #require(state.request)
        _ = try await open(state, "APP-122")
        #expect(!refresh.isCancelled)
        #expect(state.loading)

        // The first load of a list, which holds no rows to compare against.
        state.choose(.assignedToMe)
        let first = try #require(state.request)
        _ = try await open(state, "APP-120")
        #expect(!first.isCancelled)
        await gate.open("list")
        await first.value
        #expect(state.rows.map(\.id) == ["APP-123", "APP-120", "APP-119"])
    }

    @Test func aReadThatChangesMembershipRestartsAPendingList() async throws {
        let (state, gate, fixture, _) = try await makeGatedState()
        await gate.allow(0, "list")
        state.reload()
        let stale = try #require(state.request)
        _ = try await fixture.update(issueID: "APP-122", change: .cycle(nil))
        _ = try await open(state, "APP-122")
        #expect(stale.isCancelled)
        await gate.open("list")
        await state.request?.value
        #expect(state.rows.map(\.id) == ["APP-123", "APP-121", "APP-120"])
    }

    @Test func aLongListShowsPagesAsTheyArriveAndStopsAtABound() async throws {
        let (state, gate, fixture, _) = try await makeGatedState("assigned-history")
        await gate.allow(1, "list")
        state.choose(.assignedToMe)
        while state.rows.isEmpty { await Task.yield() }
        #expect(state.rows.count == 100)
        #expect(state.loading)
        #expect(!state.loadingFirstPage)

        // On a page the list has not read, so it says nothing about membership.
        let list = try #require(state.request)
        _ = try await open(state, "APP-1400")
        #expect(!list.isCancelled)

        await gate.open("list")
        await list.value
        #expect(state.rows.count == 301)
        #expect(state.hasMore)
        #expect(state.listValue == "Assigned to Me · 301+")
        #expect(await gate.calls("list") == 1 + IssuesState.pagesPerLoad)

        await fixture.setFailure("list")
        state.loadMore()
        await state.request?.value
        #expect(state.loadMoreError != nil)
        #expect(state.rows.count == 301)

        await fixture.setFailure(nil)
        state.loadMore()
        await state.request?.value
        #expect(state.loadMoreError == nil)
        #expect(state.rows.count == 453)
        #expect(Set(state.rows.map(\.id)).count == 453)
        #expect(!state.hasMore)
        #expect(state.listValue == "Assigned to Me · 453")

        state.reload()
        #expect(state.rows.count == 453)
        await state.request?.value
        #expect(state.rows.count == 300)
    }

    @Test func aRefreshKeepsWhatAnOpenIssueReadMeanwhile() async throws {
        let (state, gate, fixture, _) = try await makeGatedState("assigned-history")
        state.choose(.assignedToMe)
        await state.request?.value
        let session = try await open(state, "APP-1000")

        await gate.allow(1, "list")
        let calls = await gate.calls("list")
        state.reload()
        let refresh = try #require(state.request)
        while await gate.calls("list") < calls + 2 { await Task.yield() }
        _ = try await fixture.update(issueID: "APP-1000", change: .priority(1))
        session.reload()
        await session.request?.value
        #expect(!refresh.isCancelled)

        await gate.open("list")
        await refresh.value
        #expect(state.rows.first { $0.id == "APP-1000" }?.priority == 1)
    }

    // MARK: - Key changes

    @Test func aNewKeyForTheSameUserReloadsWhatTheOldOneFailed() async throws {
        let (state, _, fixture, accounts) = try await makeGatedState()
        await fixture.setFailure("list,detail")
        state.reload()
        await state.request?.value
        let session = try await open(state)
        #expect(state.listError != nil)
        #expect(session.detailError != nil)

        await fixture.setFailure(nil)
        let host = NSHostingView(rootView: Color.clear.modifier(IssuesUpkeep(issues: state, tasks: [])))
        host.layoutSubtreeIfNeeded()
        let failed = state.request
        // Mounting closes every issue no task shows.
        let reopened = try await open(state)
        try await accounts.add(apiKey: "replacement")
        let deadline = ContinuousClock.now + .seconds(2)
        while state.request == failed && ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        await state.request?.value
        await reopened.request?.value
        #expect(state.listError == nil)
        #expect(state.rows.first?.id == "APP-123")
        #expect(reopened.detailError == nil)
        #expect(reopened.detail != nil)
    }

    @Test func aRequestCutOffByAKeyChangeExplainsItself() async throws {
        let (state, gate, _, accounts) = try await makeGatedState()
        let session = try await open(state)
        for operation in ["list", "update"] { await gate.allow(0, operation) }
        state.reload()
        session.update(.priority(1))
        while await gate.waiting < 2 { await Task.yield() }
        try await accounts.add(apiKey: "replacement")
        for operation in ["list", "update"] { await gate.open(operation) }
        await state.request?.value
        await session.request?.value
        #expect(state.listError == "The Linear API key changed. Try again.")
        #expect(session.saveError == "The Linear API key changed. Try again.")
        #expect(session.detail?.row.priority == 1)
    }

    private func makeFixtureState() async -> (IssuesState, LinearBrowserFixture) {
        let store = LinearStore(cacheDirectory: nil)
        let fixture = LinearBrowserFixture(scenario: "standard")
        store.browserFixture = fixture
        let state = IssuesState(store: store, drafts: DraftStore())
        state.configure(state.accounts)
        await state.request?.value
        return (state, fixture)
    }

    /// Goes through `LinearStore`'s account and key handling, which a `browserFixture` skips.
    private func makeGatedState(
        _ scenario: String = "standard"
    ) async throws -> (IssuesState, RequestGate, LinearBrowserFixture, LinearAccounts) {
        let gate = RequestGate()
        let fixture = LinearBrowserFixture(scenario: scenario)
        let workspace = FakeLinearWorkspace(orgID: fixture.account.orgID, teamKeys: ["APP"])
        let accounts = LinearAccounts(
            defaults: LinearTestFixtures.scratchDefaults(), secrets: InMemorySecretStore()
        ) { _, limit in
            GatedBrowserClient(base: FakeLinearClient(workspace: workspace, onRateLimit: limit), fixture: fixture, gate: gate)
        }
        let store = LinearStore(accounts: accounts, cacheDirectory: nil)
        store.browserFixture = nil
        try await accounts.add(apiKey: "original")
        let state = IssuesState(store: store, drafts: DraftStore())
        state.configure(state.accounts)
        await state.request?.value
        return (state, gate, fixture, accounts)
    }
}

/// Holds a fixture's requests by operation, once their allowance runs out.
private actor RequestGate {
    private var allowances: [String: Int] = [:]
    private var counts: [String: Int] = [:]
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    var waiting: Int { waiters.values.map(\.count).reduce(0, +) }

    func calls(_ operation: String) -> Int { counts[operation, default: 0] }
    func allow(_ count: Int, _ operation: String) { allowances[operation] = count }

    func open(_ operation: String) {
        allowances[operation] = nil
        for waiter in waiters.removeValue(forKey: operation) ?? [] { waiter.resume() }
    }

    func pass(_ operation: String) async {
        counts[operation, default: 0] += 1
        guard let allowance = allowances[operation] else { return }
        if allowance > 0 {
            allowances[operation] = allowance - 1
        } else {
            await withCheckedContinuation { waiters[operation, default: []].append($0) }
        }
    }
}

private nonisolated struct GatedBrowserClient: LinearClient, LinearIssueBrowsing {
    let base: FakeLinearClient
    let fixture: LinearBrowserFixture
    let gate: RequestGate

    func fetchViewer() async throws -> LinearAccount { fixture.account }
    func fetchCatalog() async throws -> LinearCatalog { try await base.fetchCatalog() }
    func fetchIssues(_ identifiers: [String]) async throws -> [String: LinearIssueLookup] {
        try await base.fetchIssues(identifiers)
    }
    func fetchIssuesUpdated(since: Date, cursor: String?) async throws -> LinearIssuePage {
        try await base.fetchIssuesUpdated(since: since, cursor: cursor)
    }
    func searchIssues(term: String, teamKeys: [String], first: Int) async throws -> [LinearIssueSnapshot] {
        try await base.searchIssues(term: term, teamKeys: teamKeys, first: first)
    }

    func issues(filter: LinearBrowserFilter, cursor: String?) async throws -> LinearBrowserPage {
        await gate.pass("list")
        return try await fixture.issues(filter: filter, cursor: cursor)
    }
    func detail(issueID: String) async throws -> LinearBrowserDetail {
        await gate.pass("detail")
        return try await fixture.detail(issueID: issueID)
    }
    func update(issueID: String, change: LinearBrowserChange) async throws -> LinearBrowserIssue {
        await gate.pass("update")
        return try await fixture.update(issueID: issueID, change: change)
    }
    func comment(issueID: String, id: String, body: String) async throws -> LinearBrowserComment {
        await gate.pass("comment")
        return try await fixture.comment(issueID: issueID, id: id, body: body)
    }
}
#endif
