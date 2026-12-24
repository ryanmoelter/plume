import Foundation
import SwiftData
import Testing
@testable import Plume

/// The hidden task behind the sidebar's Reviews entry: one per store, left
/// out of every task list, with a pinned queue tab first that nothing can
/// close, move or get in front of. Queue rows open their pull requests in it,
/// or focus a review tab already open anywhere.
@MainActor
struct ReviewsSurfaceTests {
    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        return ModelContext(container)
    }

    /// A number no other test uses, since `PullRequestTabTitles` is shared.
    private func pull(title: String = "Fix the flaky upload") -> ReviewQueue.PullRequest {
        let number = Int.random(in: 100_000...999_999)
        return ReviewQueue.PullRequest(
            reference: PullRequestReference(owner: "o", repo: "r", number: number),
            nameWithOwner: "o/r",
            entry: .init(
                number: number, title: title, url: "https://github.com/o/r/pull/\(number)",
                state: .open, isDraft: false, updatedAt: nil
            ),
            author: "someone",
            headRefName: "branch-\(number)",
            baseRefName: "main"
        )
    }

    private func surfaces(in context: ModelContext) throws -> [WorkTask] {
        try context.fetch(FetchDescriptor<WorkTask>()).filter(\.isReviewsSurface)
    }

    @Test func theSurfaceIsASingletonWithTheQueueFirst() throws {
        let context = try makeContext()
        let first = TaskStore.reviewsSurface(in: context)
        let second = TaskStore.reviewsSurface(in: context)
        #expect(first.id == second.id)
        #expect(try surfaces(in: context).count == 1)
        #expect(first.title == "Reviews")
        let queue = try #require(first.orderedTabs.first)
        #expect(queue.kind == .reviewQueue)
        #expect(queue.isPinned)
        #expect(first.selectedTabID == queue.id)
    }

    @Test func aLostQueueTabComesBackFirst() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let review = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        surface.tabs.removeAll { $0.id == queue.id }
        context.delete(queue)

        TaskStore.reviewsSurface(in: context)
        let strip = surface.tabs(inPane: 0)
        #expect(strip.map(\.kind) == [.reviewQueue, .review])
        #expect(strip.map(\.orderIndex) == [0, 1])
        #expect(strip.last?.id == review.id)
    }

    @Test func aRepairedQueueTakesASelectionLeftOnADeadTab() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        surface.tabs.removeAll { $0.id == queue.id }
        context.delete(queue)
        #expect(surface.selectedTabID == queue.id)

        TaskStore.reviewsSurface(in: context)
        let repaired = try #require(surface.liveTabs.first)
        #expect(repaired.id != queue.id)
        #expect(surface.selectedTabID == repaired.id)
    }

    @Test func aRepairedQueueLeavesALiveSelectionAlone() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let review = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        surface.tabs.removeAll { $0.id == queue.id }
        context.delete(queue)

        TaskStore.reviewsSurface(in: context)
        #expect(surface.selectedTabID == review.id)
    }

    @Test func theSurfaceTakesOnlyReviewTabs() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let task = TaskStore.createTask(in: context, siblings: [])
        for kind in [TabKind.agent, .terminal, .device, .reviewQueue, .markdown] {
            #expect(!TaskStore.canAddTab(kind, to: surface))
            #expect(TaskStore.canAddTab(kind, to: task))
        }
        #expect(TaskStore.canAddTab(.review, to: surface))
    }

    @Test func selectingTheSurfaceAsATaskSelectsReviews() {
        let surfaceID = UUID()
        let other = UUID()
        #expect(SidebarSelection.task(surfaceID).normalized(reviewsSurfaceID: surfaceID, issuesSurfaceID: nil) == .reviews)
        #expect(SidebarSelection.task(other).normalized(reviewsSurfaceID: surfaceID, issuesSurfaceID: nil) == .task(other))
        #expect(SidebarSelection.task(other).normalized(reviewsSurfaceID: nil, issuesSurfaceID: nil) == .task(other))
        #expect(SidebarSelection.task(surfaceID).normalized(reviewsSurfaceID: surfaceID, issuesSurfaceID: nil).available(reviewsEnabled: false, issuesEnabled: true) == .home)
    }

    @Test func aQueueTabInAnOrdinaryTaskIsNotPinned() throws {
        let context = try makeContext()
        let task = TaskStore.createTask(in: context, siblings: [])
        let queue = TaskStore.addTab(to: task, kind: .reviewQueue, in: context)
        #expect(!queue.isPinned)
        TaskStore.closeTab(queue, in: context)
        #expect(!task.tabs.contains { $0.id == queue.id })
    }

    @Test func taskListsLeaveTheSurfaceOut() throws {
        let context = try makeContext()
        let task = TaskStore.createTask(in: context, siblings: [])
        let surface = TaskStore.reviewsSurface(in: context)
        try context.save()

        let listed = try context.fetch(FetchDescriptor<WorkTask>(predicate: WorkTask.listedPredicate))
        #expect(listed.map(\.id) == [task.id])
        let all = try context.fetch(FetchDescriptor<WorkTask>())
        #expect(TaskStore.listed(all).map(\.id) == [task.id])
        #expect(all.contains { $0.id == surface.id })

        let entries = SidebarKeyboardNavigation.entries(taskIDs: TaskStore.listed(all).map(\.id), showsReviews: true, showsIssues: true)
        #expect(entries == [.home, .reviews, .issues, .task(task.id)])
    }

    @Test func theSurfaceIsNeverArchived() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        TaskStore.archive(surface)
        #expect(!surface.isArchived)
    }

    @Test func thePinnedTabRefusesToClose() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        TaskStore.closeTab(queue, in: context)
        #expect(surface.tabs.contains { $0.id == queue.id })
    }

    @Test func thePinnedTabNeverMoves() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let review = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        let other = TaskStore.createTask(in: context, siblings: [])

        TaskStore.moveTab(queue, toPane: 0, at: 2, in: surface)
        #expect(surface.tabs(inPane: 0).map(\.id) == [queue.id, review.id])
        #expect(!TaskStore.moveTab(queue, to: other))
        #expect(!TaskStore.canMoveToNewTask(queue))
        #expect(!TaskStore.canOpenInSplit(queue, in: surface))
        #expect(TaskStore.landingIndex(of: queue, toPane: 0, at: 2, in: surface) == nil)
        #expect(queue.task?.id == surface.id)
    }

    @Test func nothingLandsBeforeThePinnedTab() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let first = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        let second = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)

        #expect(TaskStore.landingIndex(of: second, toPane: 0, at: 0, in: surface) == 1)
        TaskStore.moveTab(second, toPane: 0, at: 0, in: surface)
        #expect(surface.tabs(inPane: 0).map(\.id) == [queue.id, second.id, first.id])
    }

    @Test func aSplitKeepsThePinnedTabInTheFirstPane() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let review = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        #expect(!TaskStore.canOpenInSplit(review, side: .left, in: surface))
        #expect(TaskStore.canOpenInSplit(review, side: .right, in: surface))
        TaskStore.openInSplit(review, side: .left, in: surface)
        #expect(queue.paneIndex == 0)
        #expect(review.paneIndex == 1)
    }

    @Test func onceSplitTheLeftHalfJoinsThePinnedTabsPane() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let first = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        let second = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        TaskStore.openInSplit(second, side: .right, in: surface)

        #expect(TaskStore.canOpenInSplit(second, side: .left, in: surface))
        TaskStore.openInSplit(second, side: .left, in: surface)
        #expect(surface.tabs(inPane: 0).map(\.id) == [queue.id, first.id, second.id])
    }

    @Test func theSurfaceTakesNoTabFromElsewhere() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let task = TaskStore.createTask(in: context, siblings: [])
        let review = TaskStore.addTab(to: task, kind: .review, in: context)
        #expect(!TaskStore.moveTab(review, to: surface))
        #expect(review.task?.id == task.id)
    }

    @Test func closingTheLastReviewLeavesTheQueue() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let review = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        TaskStore.closeTab(review, in: context)
        #expect(surface.liveTabs.map(\.id) == [queue.id])
        #expect(surface.selectedTabID == queue.id)
    }

    @Test func aRowOpensItsPullRequestInTheSurface() throws {
        let context = try makeContext()
        let pull = pull()
        let opened = ReviewQueueOpening.open(pull, root: nil, in: context)
        #expect(opened.task.isReviewsSurface)
        #expect(opened.tab.kind == .review)
        #expect(opened.tab.reviewTarget == .pullRequest(pull.reference))
        #expect(opened.task.selectedTabID == opened.tab.id)
        #expect(opened.task.orderedTabs.first?.kind == .reviewQueue)
    }

    @Test func aRowOpensBesideTheQueueAtItsNarrowest() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let earlier = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        TaskStore.setSplitFraction(0.5, in: surface)

        let opened = ReviewQueueOpening.open(pull(), root: nil, in: context)
        #expect(surface.tabs(inPane: 0).map(\.id) == [queue.id])
        #expect(surface.tabs(inPane: 1).map(\.id) == [earlier.id, opened.tab.id])
        #expect(surface.selectedTabID == opened.tab.id)
        #expect(surface.focusedPane == 1)
        #expect(surface.splitFraction == TaskStore.splitFractionRange.lowerBound)
    }

    @Test func anOpenSplitKeepsItsWidthAndTakesTheReview() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let first = ReviewQueueOpening.open(pull(), root: nil, in: context).tab
        TaskStore.setSplitFraction(0.4, in: surface)
        TaskStore.selectTab(queue, in: surface)

        let second = ReviewQueueOpening.open(pull(), root: nil, in: context).tab
        #expect(surface.tabs(inPane: 0).map(\.id) == [queue.id])
        #expect(surface.tabs(inPane: 1).map(\.id) == [first.id, second.id])
        #expect(surface.selectedTabID == second.id)
        #expect(surface.splitFraction == 0.4)
    }

    @Test func aRowReusesItsTabInTheReviewPane() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let pull = pull()
        let first = ReviewQueueOpening.open(pull, root: nil, in: context).tab
        let other = ReviewQueueOpening.open(self.pull(), root: nil, in: context).tab

        let again = ReviewQueueOpening.open(pull, root: nil, in: context).tab
        #expect(again.id == first.id)
        #expect(surface.tabs(inPane: 1).map(\.id) == [first.id, other.id])
        #expect(surface.selectedTabID == first.id)
    }

    @Test func aReviewInTheQueuesPaneMovesBesideIt() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let pull = pull()
        let first = ReviewQueueOpening.open(self.pull(), root: nil, in: context).tab
        let stray = TaskStore.addTab(to: surface, kind: .review, pane: 0, in: context)
        stray.reviewTarget = .pullRequest(pull.reference)

        let opened = ReviewQueueOpening.open(pull, root: nil, in: context).tab
        #expect(opened.id == stray.id)
        #expect(surface.tabs(inPane: 0).map(\.id) == [queue.id])
        #expect(surface.tabs(inPane: 1).map(\.id) == [first.id, stray.id])
    }

    @Test func closingTheLastSplitReviewLeavesTheQueueAlone() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let opened = ReviewQueueOpening.open(pull(), root: nil, in: context).tab
        TaskStore.closeTab(opened, in: context)
        #expect(!surface.isSplit)
        #expect(surface.liveTabs.map(\.id) == [queue.id])
    }

    @Test func nothingIsBesideAnUnsplitQueue() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let review = TaskStore.openReviewTab(for: .pullRequest(pull().reference), in: surface, context: context)
        TaskStore.selectTab(review, in: surface)
        #expect(!surface.isSplit)
        #expect(TaskStore.reviewBesideQueue(in: surface) == nil)
    }

    @Test func theSecondPanesReviewIsBesideTheQueueWhicheverPaneIsFocused() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let queue = try #require(surface.tabs.first)
        let pull = pull()
        ReviewQueueOpening.open(pull, root: nil, in: context)
        #expect(TaskStore.reviewBesideQueue(in: surface) == pull.reference)
        TaskStore.selectTab(queue, in: surface)
        #expect(TaskStore.reviewBesideQueue(in: surface) == pull.reference)
    }

    @Test func selectingAnotherReviewInTheSecondPaneMovesWhatIsBesideTheQueue() throws {
        let context = try makeContext()
        let surface = TaskStore.reviewsSurface(in: context)
        let first = pull()
        let second = pull()
        let firstTab = ReviewQueueOpening.open(first, root: nil, in: context).tab
        ReviewQueueOpening.open(second, root: nil, in: context)
        #expect(TaskStore.reviewBesideQueue(in: surface) == second.reference)
        TaskStore.selectTab(firstTab, in: surface)
        #expect(TaskStore.reviewBesideQueue(in: surface) == first.reference)
    }

    @Test func aStackedRowContainsEveryPullRequestInItsStack() {
        let bottom = pull()
        let top = pull()
        let row = ReviewQueue.Row(pullRequest: bottom, stacked: [top])
        #expect(row.contains(bottom.reference))
        #expect(row.contains(top.reference))
        #expect(!row.contains(pull().reference))
        #expect(!row.contains(nil))
    }

    @Test func aRowFocusesAReviewTabDraggedIntoAnotherTask() throws {
        let context = try makeContext()
        let pull = pull()
        let opened = ReviewQueueOpening.open(pull, root: nil, in: context)
        let task = TaskStore.createTask(in: context, siblings: [])
        #expect(TaskStore.moveTab(opened.tab, to: task))
        TaskStore.selectTab(task.tabs.first { $0.kind == .agent }!, in: task)

        let again = ReviewQueueOpening.open(pull, root: nil, in: context)
        #expect(again.task.id == task.id)
        #expect(again.tab.id == opened.tab.id)
        #expect(task.selectedTabID == opened.tab.id)
        #expect(!opened.task.tabs.contains { $0.kind == .review })
    }

    @Test func aRowPrefersTheSurfacesOwnTab() throws {
        let context = try makeContext()
        let pull = pull()
        let task = TaskStore.createTask(in: context, siblings: [])
        let elsewhere = TaskStore.openReviewTab(for: .pullRequest(pull.reference), in: task, context: context)
        let surface = TaskStore.reviewsSurface(in: context)
        let own = TaskStore.openReviewTab(for: .pullRequest(pull.reference), in: surface, context: context)

        for _ in 0..<5 {
            let opened = ReviewQueueOpening.open(pull, root: nil, in: context)
            #expect(opened.tab.id == own.id)
        }
        #expect(own.id != elsewhere.id)
    }

    @Test func aRowsReviewTabIsTitledWithThePullRequestTitle() throws {
        let context = try makeContext()
        let opened = ReviewQueueOpening.open(pull(title: "Fix the flaky upload"), root: nil, in: context)
        #expect(TitleStore.shared.chipTitle(for: opened.tab, hasConversation: false) == "Fix the flaky upload")
    }

    @Test func aSeededTitleNeverReplacesAKnownOne() {
        let reference = pull().reference
        PullRequestTabTitles.shared.seed("From the detail", for: reference)
        PullRequestTabTitles.shared.seed("From the row", for: reference)
        #expect(PullRequestTabTitles.shared.title(for: reference) == "From the detail")
    }
}
