import Foundation
import Testing
@testable import Plume

/// A tab whose turn ended while a background task still runs reads
/// `waitingOnBackgroundTasks`. Every other status outranks it, it outranks the
/// unread dot, and the tracker alone decides when it starts and stops.
@MainActor
struct StatusEngineBackgroundTaskTests {
    private final class LiveProcesses {
        var tabs: Set<UUID> = []
    }

    private func makeEngine() -> (StatusEngine, BackgroundTaskTracker, task: UUID, tab: UUID) {
        let (engine, tracker, task, tab, _) = makeEngineWithProcesses()
        return (engine, tracker, task, tab)
    }

    private func makeEngineWithProcesses() -> (StatusEngine, BackgroundTaskTracker, task: UUID, tab: UUID, LiveProcesses) {
        let tracker = BackgroundTaskTracker()
        let live = LiveProcesses()
        let engine = StatusEngine(
            backgroundTasks: tracker, drafts: DraftStore(file: nil), hasLiveProcess: { live.tabs.contains($0) }
        )
        let (task, tab) = (UUID(), UUID())
        engine.register(tabID: tab, taskID: task)
        live.tabs.insert(tab)
        return (engine, tracker, task, tab, live)
    }

    private func entry(_ id: String) -> BackgroundTaskTracker.Entry {
        BackgroundTaskTracker.Entry(id: id, kind: .backgroundCommand, startedAt: Date(), expiresAt: nil)
    }

    @Test(arguments: [
        (TaskStatus.awaitingReply, TaskStatus.waitingOnBackgroundTasks),
        (.notStarted, .waitingOnBackgroundTasks),
        (.working, .working),
        (.waitingOnSubagents, .waitingOnSubagents),
        (.planApproval, .planApproval),
        (.questionAsked, .questionAsked),
        (.permissionNeeded, .permissionNeeded),
        (.needsTerminalInput, .needsTerminalInput),
        (.error, .error),
        (.interrupted, .interrupted),
        (.interruptedByRestart, .interruptedByRestart),
    ])
    func runningTasksRaiseOnlyASettledTab(own: TaskStatus, expected: TaskStatus) {
        #expect(StatusEngine.effectiveStatus(own: own, subagentsWorking: false, backgroundTasksRunning: true) == expected)
    }

    @Test func subagentsOutrankBackgroundTasks() {
        let status = StatusEngine.effectiveStatus(
            own: .awaitingReply, subagentsWorking: true, backgroundTasksRunning: true
        )
        #expect(status == .waitingOnSubagents)
    }

    @Test func aDraftOutranksBackgroundTasks() {
        let status = StatusEngine.effectiveStatus(
            own: .awaitingReply, subagentsWorking: false, hasDraft: true, backgroundTasksRunning: true
        )
        #expect(status == .drafted)
    }

    @Test func aDormantTabIgnoresBackgroundTasks() {
        let status = StatusEngine.effectiveStatus(
            own: .notStarted, subagentsWorking: false, dormant: true, backgroundTasksRunning: true
        )
        #expect(status == .notStarted)
    }

    @Test func backgroundTasksRankAboveOnlyNotStartedAndDone() {
        let below: [TaskStatus] = [.notStarted, .done]
        for other in TaskStatus.allCases where other != .waitingOnBackgroundTasks {
            let winner: TaskStatus = below.contains(other) ? .waitingOnBackgroundTasks : other
            #expect(TaskStatus.aggregate([.waitingOnBackgroundTasks, other]) == winner, "\(other)")
        }
    }

    @Test func aTaskWithAFreshTabAndABackgroundTabShowsTheBackgroundTasks() {
        let (engine, tracker, task, tab) = makeEngine()
        let fresh = UUID()
        engine.register(tabID: fresh, taskID: task)
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        tracker.replaceLive(tabID: tab, entries: [entry("b1")])

        #expect(engine.status(forTab: fresh) == .notStarted)
        #expect(engine.status(forTask: task) == .waitingOnBackgroundTasks)
    }

    @Test func aTabWhoseProcessDiedIgnoresInferredTasks() {
        let (engine, tracker, task, tab, live) = makeEngineWithProcesses()
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        tracker.replace(tabID: tab, entries: [entry("b1")])
        #expect(engine.status(forTab: tab) == .waitingOnBackgroundTasks)

        live.tabs.removeAll()
        #expect(engine.status(forTab: tab) == .awaitingReply)
        #expect(engine.status(forTask: task) == .awaitingReply)
    }

    @Test func backgroundTasksBeatTheUnreadDot() {
        #expect(!UnreadStore.showsUnread(taskStatus: .waitingOnBackgroundTasks, hasUnreadTab: true))
        #expect(UnreadStore.showsUnread(taskStatus: .awaitingReply, hasUnreadTab: true))
        let glyph = StatusBadge.glyph(status: .waitingOnBackgroundTasks, isUnread: true, showsRestingGlyph: false)
        #expect(glyph == .symbol(StatusSymbol.backgroundTasks.filled, .activity))
    }

    @Test func theTrackerDrivesTabAndTaskStatus() {
        let (engine, tracker, task, tab) = makeEngine()
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        #expect(engine.status(forTab: tab) == .awaitingReply)

        tracker.replaceLive(tabID: tab, entries: [entry("b1")])
        #expect(engine.status(forTab: tab) == .waitingOnBackgroundTasks)
        #expect(engine.status(forTask: task) == .waitingOnBackgroundTasks)

        tracker.replaceLive(tabID: tab, entries: [])
        #expect(engine.status(forTab: tab) == .awaitingReply)
        #expect(engine.status(forTask: task) == .awaitingReply)
    }

    @Test func aRunningTurnStillReadsWorking() {
        let (engine, tracker, task, tab) = makeEngine()
        tracker.replaceLive(tabID: tab, entries: [entry("b1")])
        engine.setStatus(.working, taskID: task, tabID: tab)
        #expect(engine.status(forTab: tab) == .working)
    }

    @Test func observersAndTheAgentStatusNeverSeeTheDerivedState() {
        let (engine, tracker, task, tab) = makeEngine()
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        tracker.replaceLive(tabID: tab, entries: [entry("b1")])

        #expect(engine.agentStatus(forTab: tab) == .awaitingReply)
        #expect(engine.agentStatus(forTask: task) == .awaitingReply)
    }

    @Test func aRestoredTabIgnoresTheTracker() {
        let (engine, tracker, task, tab) = makeEngine()
        engine.restore(tabID: tab, taskID: task, lastStatus: .awaitingReply)
        tracker.replace(tabID: tab, entries: [entry("b1")])
        #expect(engine.status(forTab: tab) == .notStarted)
    }

    @Test func aTaskKeepsTheStrongerTabStatus() {
        let (engine, tracker, task, tab) = makeEngine()
        let other = UUID()
        engine.register(tabID: other, taskID: task)
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        engine.setStatus(.working, taskID: task, tabID: other)
        tracker.replaceLive(tabID: tab, entries: [entry("b1")])

        #expect(engine.status(forTab: tab) == .waitingOnBackgroundTasks)
        #expect(engine.status(forTask: task) == .working)
    }
}
