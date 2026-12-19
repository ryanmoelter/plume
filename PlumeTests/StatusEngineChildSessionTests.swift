import Foundation
import Testing
@testable import Plume

/// A child session rolls up into its parent tab, not its task: while the child
/// works or wants something, a settled parent reads `waitingOnSubagents`, and
/// nothing else about the child reaches the parent or the task row. Observers
/// still see the parent's own turn end, so its unread mark and notification
/// come at once and the dot shows when the child finishes.
@MainActor
struct StatusEngineChildSessionTests {
    private struct Fixture {
        let engine: StatusEngine
        let tracker: BackgroundTaskTracker
        let drafts: DraftStore
        let task = UUID()
        let parent = UUID()
        let child = UUID()
    }

    private func makeFixture(childInOtherTask: Bool = false) -> (Fixture, childTask: UUID) {
        let tracker = BackgroundTaskTracker()
        let drafts = DraftStore(file: nil)
        let fixture = Fixture(
            engine: StatusEngine(backgroundTasks: tracker, drafts: drafts, hasLiveProcess: { _ in true }),
            tracker: tracker,
            drafts: drafts
        )
        let childTask = childInOtherTask ? UUID() : fixture.task
        fixture.engine.register(tabID: fixture.parent, taskID: fixture.task)
        fixture.engine.register(tabID: fixture.child, taskID: childTask)
        fixture.engine.setParent(fixture.parent, ofChild: fixture.child)
        return (fixture, childTask)
    }

    @Test(arguments: TaskStatus.allCases)
    func aChildRaisesASettledParentOnlyWhileItKeepsItWaiting(child: TaskStatus) {
        let (f, _) = makeFixture()
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)
        f.engine.setStatus(child, taskID: f.task, tabID: f.child)

        let expected: TaskStatus = child.keepsParentWaiting ? .waitingOnSubagents : .awaitingReply
        #expect(f.engine.status(forTab: f.parent) == expected)
        #expect(f.engine.status(forTask: f.task) == expected)
    }

    @Test func aChildRunningBackgroundTasksKeepsItsParentWaiting() {
        let (f, _) = makeFixture()
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.child)
        f.tracker.replaceLive(
            tabID: f.child,
            entries: [.init(id: "b1", kind: .backgroundCommand, startedAt: Date(), expiresAt: nil)]
        )

        #expect(f.engine.status(forTab: f.parent) == .waitingOnSubagents)
    }

    @Test func aGrandchildKeepsTheWholeChainWaiting() {
        let (f, _) = makeFixture()
        let grandchild = UUID()
        f.engine.register(tabID: grandchild, taskID: f.task)
        f.engine.setParent(f.child, ofChild: grandchild)
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.child)
        f.engine.setStatus(.working, taskID: f.task, tabID: grandchild)

        #expect(f.engine.status(forTab: f.child) == .waitingOnSubagents)
        #expect(f.engine.status(forTab: f.parent) == .waitingOnSubagents)
    }

    @Test func aParentsOwnWorkOutranksItsChild() {
        let (f, _) = makeFixture()
        f.engine.setStatus(.working, taskID: f.task, tabID: f.child)
        f.engine.setStatus(.permissionNeeded, taskID: f.task, tabID: f.parent)

        #expect(f.engine.status(forTab: f.parent) == .permissionNeeded)
    }

    @Test func observersSeeTheParentsTurnEndWhileItsChildWorks() {
        let (f, _) = makeFixture()
        f.engine.setStatus(.working, taskID: f.task, tabID: f.child)
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)

        #expect(f.engine.agentStatus(forTab: f.parent) == .awaitingReply)
        #expect(f.engine.status(forTab: f.parent) == .waitingOnSubagents)
    }

    @Test func aChildsSummonsCountsTowardTheTasksNeedingInput() {
        let (f, _) = makeFixture()
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)
        f.engine.setStatus(.questionAsked, taskID: f.task, tabID: f.child)

        #expect(f.engine.status(forTask: f.task) == .waitingOnSubagents)
        #expect(f.engine.tasksNeedingInput == 1)
    }

    @Test func aChildInAnotherTaskIsThatTasksTopLevelTab() {
        let (f, childTask) = makeFixture(childInOtherTask: true)
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)
        f.engine.setStatus(.error, taskID: childTask, tabID: f.child)

        #expect(f.engine.status(forTask: childTask) == .error)
        #expect(f.engine.status(forTask: f.task) == .awaitingReply)
    }

    @Test func aChildsDraftStaysOffEveryRow() {
        let (f, childTask) = makeFixture(childInOtherTask: true)
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)
        f.engine.setStatus(.awaitingReply, taskID: childTask, tabID: f.child)
        f.drafts.setDraft("next", forTab: f.child)

        #expect(f.engine.status(forTask: childTask) == .awaitingReply)
        #expect(f.engine.status(forTab: f.parent) == .awaitingReply)
    }

    @Test func siblingTopLevelTabsTakeTheHighest() {
        let (f, _) = makeFixture()
        let sibling = UUID()
        f.engine.register(tabID: sibling, taskID: f.task)
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)
        f.engine.setStatus(.interrupted, taskID: f.task, tabID: f.child)
        f.engine.setStatus(.working, taskID: f.task, tabID: sibling)

        #expect(f.engine.status(forTask: f.task) == .working)
    }

    @Test func anArchivedChildIsStillAChildWhenItReturns() {
        let (f, _) = makeFixture()
        f.engine.forget(tabID: f.child, taskID: f.task)
        f.engine.restore(tabID: f.child, taskID: f.task, lastStatus: .error)
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)

        #expect(f.engine.status(forTask: f.task) == .awaitingReply)
    }

    @Test func aChildWorkingAfterARelaunchRaisesItsDormantParent() {
        let (f, _) = makeFixture()
        f.engine.restore(tabID: f.parent, taskID: f.task)
        f.engine.restore(tabID: f.child, taskID: f.task)

        f.engine.setStatus(.working, taskID: f.task, tabID: f.child)

        #expect(f.engine.isDormant(tabID: f.parent))
        #expect(f.engine.status(forTab: f.parent) == .waitingOnSubagents)
        #expect(f.engine.workStarted(forTab: f.parent) != nil)
    }

    @Test func aClearedChildIsATopLevelTab() {
        let (f, _) = makeFixture()
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)
        f.engine.setStatus(.error, taskID: f.task, tabID: f.child)
        f.engine.clearParent(ofChild: f.child)

        #expect(f.engine.status(forTask: f.task) == .error)
    }

    @Test func aForgottenChildNoLongerHoldsItsParent() {
        let (f, _) = makeFixture()
        f.engine.setStatus(.awaitingReply, taskID: f.task, tabID: f.parent)
        f.engine.setStatus(.working, taskID: f.task, tabID: f.child)
        f.engine.forget(tabID: f.child, taskID: f.task)

        #expect(f.engine.status(forTab: f.parent) == .awaitingReply)
    }
}
