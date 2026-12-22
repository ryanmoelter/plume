import Foundation
import Testing
@testable import Plume

/// A tab whose turn ended while a background task still runs reads
/// `waitingOnBackgroundTasks`. It ranks just below subagents, it outranks a
/// draft and the unread dot, and the tracker alone decides when it starts and
/// stops.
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

    private func entry(_ id: String, kind: BackgroundTaskTracker.Kind = .backgroundCommand) -> BackgroundTaskTracker.Entry {
        BackgroundTaskTracker.Entry(id: id, kind: kind, startedAt: Date(), expiresAt: nil)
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

    @Test func backgroundTasksOutrankADraft() {
        let status = StatusEngine.effectiveStatus(
            own: .awaitingReply, subagentsWorking: false, hasDraft: true, backgroundTasksRunning: true
        )
        #expect(status == .waitingOnBackgroundTasks)
    }

    @Test func aDormantTabIgnoresBackgroundTasks() {
        let status = StatusEngine.effectiveStatus(
            own: .notStarted, subagentsWorking: false, dormant: true, backgroundTasksRunning: true
        )
        #expect(status == .notStarted)
    }

    @Test func backgroundTasksRankJustBelowSubagents() {
        let above: [TaskStatus] = [
            .waitingOnSubagents, .working, .permissionNeeded, .questionAsked, .planApproval, .error,
        ]
        for other in TaskStatus.allCases where other != .waitingOnBackgroundTasks {
            let winner: TaskStatus = above.contains(other) ? other : .waitingOnBackgroundTasks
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

    // MARK: - Monitors

    @Test(arguments: [TaskStatus.awaitingReply, .notStarted])
    func monitorsAloneReadAsMonitoring(own: TaskStatus) {
        #expect(StatusEngine.effectiveStatus(own: own, subagentsWorking: false, monitorsRunning: true) == .monitoring)
    }

    @Test func otherBackgroundWorkOutranksMonitors() {
        let status = StatusEngine.effectiveStatus(
            own: .awaitingReply, subagentsWorking: false, backgroundTasksRunning: true, monitorsRunning: true
        )
        #expect(status == .waitingOnBackgroundTasks)
    }

    @Test func nothingRunningLeavesTheTabAsItIs() {
        #expect(StatusEngine.effectiveStatus(own: .awaitingReply, subagentsWorking: false) == .awaitingReply)
    }

    @Test func aDormantTabIgnoresMonitors() {
        let status = StatusEngine.effectiveStatus(
            own: .notStarted, subagentsWorking: false, dormant: true, monitorsRunning: true
        )
        #expect(status == .notStarted)
    }

    @Test func subagentsAndADraftOutrankMonitors() {
        #expect(StatusEngine.effectiveStatus(
            own: .awaitingReply, subagentsWorking: true, monitorsRunning: true
        ) == .waitingOnSubagents)
        #expect(StatusEngine.effectiveStatus(
            own: .awaitingReply, subagentsWorking: false, hasDraft: true, monitorsRunning: true
        ) == .drafted)
    }

    @Test func monitoringRanksAboveOnlyTheRestingStates() {
        let below: [TaskStatus] = [.notStarted, .done, .awaitingReply, .needsTerminalInput]
        for other in TaskStatus.allCases where other != .monitoring {
            let winner: TaskStatus = below.contains(other) ? .monitoring : other
            #expect(TaskStatus.aggregate([.monitoring, other]) == winner, "\(other)")
        }
    }

    @Test func theTrackerTellsMonitorsFromOtherWork() {
        let (engine, tracker, task, tab) = makeEngine()
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)

        tracker.replaceLive(tabID: tab, entries: [entry("m1", kind: .monitor)])
        #expect(engine.status(forTab: tab) == .monitoring)
        #expect(engine.status(forTask: task) == .monitoring)

        tracker.replaceLive(tabID: tab, entries: [entry("m1", kind: .monitor), entry("b1")])
        #expect(engine.status(forTab: tab) == .waitingOnBackgroundTasks)

        tracker.replaceLive(tabID: tab, entries: [])
        #expect(engine.status(forTab: tab) == .awaitingReply)
    }

    @Test func aSubagentsMonitorAloneReadsAsMonitoring() {
        let (engine, tracker, task, tab) = makeEngine()
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        tracker.replaceLive(tabID: tab, entries: [
            BackgroundTaskTracker.Entry(id: "m1", kind: .backgroundCommand, startedAt: Date(), expiresAt: nil, parentAgentID: "a1"),
        ])
        #expect(engine.status(forTab: tab) == .waitingOnBackgroundTasks)

        tracker.replaceSubagentTaskNames(tabID: tab, names: ["a1": ["m1": .init(kind: .monitor, description: nil)]])
        #expect(engine.status(forTab: tab) == .monitoring)
        #expect(engine.status(forTask: task) == .monitoring)
    }

    @Test func theUnreadDotBeatsMonitoring() {
        #expect(UnreadStore.showsUnread(taskStatus: .monitoring, hasUnreadTab: true))
        #expect(StatusBadge.glyph(status: .monitoring, isUnread: true, showsRestingGlyph: false) == .unreadDot)
    }

    @Test func waitingOnBackgroundTasksBeatsTheUnreadDot() {
        #expect(!UnreadStore.showsUnread(taskStatus: .waitingOnBackgroundTasks, hasUnreadTab: true))
    }

    /// Only a turn due to continue is ever stored as monitoring.
    @Test func monitoringReadsAsInterruptedAfterARelaunch() {
        #expect(TaskStatus.monitoring.afterRelaunch == .interruptedByRestart)
        #expect(!TaskStatus.monitoring.wantsAttention)
        #expect(!TaskStatus.monitoring.isActive)
    }
}
