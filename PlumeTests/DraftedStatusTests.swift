import Foundation
import Observation
import Synchronization
import Testing
@testable import Plume

/// A resting tab with an unsent draft reads `drafted`, which only the display
/// sees: anything the agent is doing or wants outranks it, and observers keep
/// the draft-free status so a finished turn still marks the tab unread.
@MainActor
struct DraftedStatusTests {
    private func engineWithTab() -> (StatusEngine, DraftStore, UUID, UUID) {
        let drafts = DraftStore()
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker(), drafts: drafts)
        let (task, tab) = (UUID(), UUID())
        engine.register(tabID: tab, taskID: task)
        return (engine, drafts, task, tab)
    }

    @Test(arguments: [TaskStatus.notStarted, .awaitingReply, .interrupted, .interruptedByRestart])
    func aDraftShowsOverARestingOrInterruptedStatus(own: TaskStatus) {
        #expect(StatusEngine.effectiveStatus(own: own, subagentsWorking: false, hasDraft: true) == .drafted)
        #expect(StatusEngine.effectiveStatus(own: own, subagentsWorking: false, dormant: true, hasDraft: true) == .drafted)
    }

    @Test(arguments: TaskStatus.allCases.filter { ![.notStarted, .awaitingReply, .waitingOnBackgroundTasks, .monitoring, .interrupted, .interruptedByRestart, .drafted].contains($0) })
    func everyOtherStatusOutranksADraft(own: TaskStatus) {
        #expect(StatusEngine.effectiveStatus(own: own, subagentsWorking: false, hasDraft: true) == own)
    }

    @Test func workingSubagentsOutrankADraft() {
        #expect(StatusEngine.effectiveStatus(own: .awaitingReply, subagentsWorking: true, hasDraft: true) == .waitingOnSubagents)
    }

    @Test func draftedRanksAboveTheRestingAndInterruptedStatusesOnly() {
        let resting: [TaskStatus] = [
            .waitingOnBackgroundTasks, .monitoring, .notStarted, .done, .awaitingReply, .interrupted, .interruptedByRestart,
        ]
        #expect(TaskStatus.aggregate(resting + [.drafted]) == .drafted)
        for status in TaskStatus.allCases where !(resting + [.drafted]).contains(status) {
            #expect(TaskStatus.aggregate([.drafted, status]) == status, "\(status)")
        }
    }

    @Test func draftedIsNeitherActiveNorASummons() {
        #expect(!TaskStatus.drafted.isActive)
        #expect(!TaskStatus.drafted.wantsAttention)
        #expect(TaskStatus.drafted.afterRelaunch == .notStarted)
    }

    @Test func blankTextIsNotADraft() {
        let (engine, drafts, task, tab) = engineWithTab()
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)

        drafts.setDraft("  \n", forTab: tab)
        #expect(engine.status(forTab: tab) == .awaitingReply)

        drafts.setDraft("next question", forTab: tab)
        #expect(engine.status(forTab: tab) == .drafted)
        #expect(engine.status(forTask: task) == .drafted)
    }

    @Test func aRestoredImageOnlyDraftIsADraft() async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "DraftedStatusTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "drafts.json")
        let (task, tab) = (UUID(), UUID())
        let earlier = DraftStore(file: file, writeDelay: .zero)
        earlier.attach([ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")], toTab: tab)
        await earlier.waitForWrites()

        let drafts = DraftStore(file: file)
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker(), drafts: drafts)
        engine.register(tabID: tab, taskID: task)
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        await drafts.waitForLoad()

        #expect(engine.status(forTab: tab) == .drafted)
    }

    @Test func aDraftInATabThatNeverLaunchedReachesItsTask() {
        let drafts = DraftStore()
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker(), drafts: drafts)
        let (task, tab) = (UUID(), UUID())
        #expect(engine.status(forTask: task, tabIDs: [tab]) == .notStarted)

        drafts.setDraft("first message", forTab: tab)

        #expect(engine.status(forTask: task) == .notStarted)
        #expect(engine.status(forTask: task, tabIDs: [tab]) == .drafted)
    }

    @Test func aRegisteredTabOutranksAnUnlaunchedDraft() {
        let (engine, drafts, task, tab) = engineWithTab()
        let unlaunched = UUID()
        engine.setStatus(.questionAsked, taskID: task, tabID: tab)
        drafts.setDraft("first message", forTab: unlaunched)

        #expect(engine.status(forTask: task, tabIDs: [tab, unlaunched]) == .questionAsked)
    }

    @Test func anImageAloneIsADraft() {
        let (engine, drafts, _, tab) = engineWithTab()
        drafts.attach([ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")], toTab: tab)

        #expect(engine.status(forTab: tab) == .drafted)
    }

    /// Keep Awake, the quit prompt and the dock badge care only about what the
    /// agents are doing, so typing must neither show in nor re-arm them.
    @Test func agentReadersIgnoreTheDraft() {
        let (engine, drafts, task, tab) = engineWithTab()
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        let changed = Mutex(false)
        withObservationTracking {
            _ = engine.activeTabs
            _ = engine.effectiveTabStatuses
            _ = engine.tasksNeedingInput
        } onChange: {
            changed.withLock { $0 = true }
        }

        drafts.setDraft("next question", forTab: tab)

        #expect(!changed.withLock { $0 })
        #expect(engine.effectiveTabStatuses == [.awaitingReply])
        #expect(engine.agentStatus(forTask: task) == .awaitingReply)
        #expect(engine.status(forTask: task) == .drafted)
    }

    @Test func persistenceNeverStoresDrafted() {
        #expect(StatusPersistence.stored(.drafted) == .notStarted)
        for status in TaskStatus.allCases where status != .drafted {
            #expect(StatusPersistence.stored(status) == status, "\(status)")
        }
    }

    /// The unread mark and the notifier key off `awaitingReply`, so a turn that
    /// ends while the user types the next message must still report it.
    @Test func observersSeeTheTurnEndUnderADraft() {
        let (engine, drafts, task, tab) = engineWithTab()
        var reported: [TaskStatus] = []
        engine.setTabStatusObserver("test") { _, _, status, _ in reported.append(status) }
        engine.setStatus(.working, taskID: task, tabID: tab)
        drafts.setDraft("next question", forTab: tab)

        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)

        #expect(reported == [.working, .awaitingReply])
        #expect(engine.agentStatus(forTab: tab) == .awaitingReply)
        #expect(engine.status(forTab: tab) == .drafted)
    }
}

/// A child session's draft shows on its own row but never on its task.
@MainActor
struct ChildDraftRollUpTests {
    @Test func aChildsDraftDoesNotReachTheTask() {
        let drafts = DraftStore()
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker(), drafts: drafts)
        let (task, parent, child) = (UUID(), UUID(), UUID())
        engine.setStatus(.awaitingReply, taskID: task, tabID: parent)
        engine.setStatus(.awaitingReply, taskID: task, tabID: child)
        engine.setChild(true, tabID: child)

        drafts.setDraft("later", forTab: child)
        #expect(engine.status(forTab: child) == .drafted)
        #expect(engine.status(forTask: task) == .awaitingReply)
        #expect(engine.status(forTask: task, tabIDs: [parent, child]) == .awaitingReply)

        drafts.setDraft("parent draft", forTab: parent)
        #expect(engine.status(forTask: task) == .drafted)
    }

    @Test func aChildsOtherStatusesStillReachTheTask() {
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker(), drafts: DraftStore())
        let (task, parent, child) = (UUID(), UUID(), UUID())
        engine.setStatus(.awaitingReply, taskID: task, tabID: parent)
        engine.setStatus(.questionAsked, taskID: task, tabID: child)
        engine.setChild(true, tabID: child)
        #expect(engine.status(forTask: task) == .questionAsked)
    }
}
