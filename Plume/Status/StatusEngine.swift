import Foundation
import Observation
import os

/// Live status for every agent tab, derived from hook events.
///
/// Status lives here rather than in SwiftData because events arrive far too
/// often to persist each one; only a debounced snapshot is written back.
@MainActor
@Observable
final class StatusEngine {
    static let shared = StatusEngine()

    /// Each tab's own status, before subagent activity is folded in. Read
    /// `status(forTab:)` for what the user should actually see.
    private(set) var tabStatuses: [UUID: TaskStatus] = [:]

    /// Tabs with at least one subagent still working. A main agent can end
    /// its turn while the subagents it spawned keep going, and calling that
    /// "done" invites the user back to a task that is still moving.
    private var tabsWithWorkingSubagents: Set<UUID> = []

    /// Tabs whose CLI lists a running subagent among its live background
    /// tasks. Kept apart from `tabsWithWorkingSubagents` because the
    /// transcript scan lags the stream: a turn's `result` routinely lands
    /// before the scan has seen the background agent it just spawned.
    private var tabsWithLiveSubagents: Set<UUID> = []

    /// Tabs restored from disk with no process behind them. Their transcripts
    /// still describe whatever was in flight when the app last quit, so until
    /// a live session reports, nothing read from those files may claim the tab
    /// is doing anything.
    private var dormantTabs: Set<UUID> = []
    /// Each child session's parent tab, from `ChildSessionIndex`.
    private var parentOfTab: [UUID: UUID] = [:]

    /// Called with a task ID when its aggregated status changes, so the
    /// snapshot can be persisted without this type depending on SwiftData.
    @ObservationIgnored var onTaskStatusChanged: ((UUID, TaskStatus) -> Void)?

    /// `notifiable` is false for a change the user did not ask for, which is
    /// worth showing but not worth interrupting over.
    typealias TabStatusObserver = (_ taskID: UUID, _ tabID: UUID, TaskStatus, _ notifiable: Bool) -> Void

    @ObservationIgnored private var tabStatusObservers: [String: TabStatusObserver] = [:]

    /// Called with the task and tab whenever a tab's effective status changes.
    /// Both transports funnel through here, so this is the one place a
    /// notification layer has to hook. Registering again under the same `key`
    /// replaces that observer.
    func setTabStatusObserver(_ key: String, _ observer: TabStatusObserver?) {
        tabStatusObservers[key] = observer
    }

    /// When each tab's current stretch of work started, for the elapsed time
    /// the sidebar shows. Kept here rather than on the session so it covers
    /// both transports. Read only through `workStarted(forTab:)`, which hides
    /// a resting tab's stale start.
    private var workStartedAt: [UUID: Date] = [:]

    private var tabsByTask: [UUID: Set<UUID>] = [:]

    @ObservationIgnored private let backgroundTasks: BackgroundTaskTracker
    @ObservationIgnored private let drafts: DraftStore
    /// Whether a tab's agent process is still running. A terminal or Codex
    /// tab keeps its inferred background tasks for up to 30 minutes after
    /// its process dies, and those must not read as work in progress.
    @ObservationIgnored private let hasLiveProcess: @MainActor (UUID) -> Bool

    init(
        backgroundTasks: BackgroundTaskTracker = .shared,
        drafts: DraftStore = .shared,
        hasLiveProcess: @escaping @MainActor (UUID) -> Bool = StatusEngine.liveProcessInManagers
    ) {
        self.backgroundTasks = backgroundTasks
        self.drafts = drafts
        self.hasLiveProcess = hasLiveProcess
    }

    private static func liveProcessInManagers(_ tabID: UUID) -> Bool {
        if let session = AgentSessionManager.shared.existingSession(for: tabID) { return !session.hasExited }
        if let terminal = SurfaceManager.shared.existingSession(for: tabID) { return !terminal.hasExited }
        return false
    }

    private func backgroundWork(tabID: UUID) -> (tasks: Bool, monitors: Bool) {
        let running = backgroundTasks.inFlight(tabID: tabID)
        guard !running.isEmpty, hasLiveProcess(tabID) else { return (false, false) }
        return (running.contains { $0.kind != .monitor }, running.contains { $0.kind == .monitor })
    }

    // MARK: - Reading

    /// A tab's status as the user should see it: its own, unless its
    /// subagents are still working or its live process still runs background
    /// tasks and its own status would read as finished, or its composer holds
    /// a draft and its own status is a resting one.
    ///
    /// Reads `DraftStore`, so a view showing it follows the draft. Code that
    /// reacts to what the agent did reads `agentStatus(forTab:)` instead.
    func status(forTab id: UUID) -> TaskStatus {
        status(forTab: id, countingDraft: true)
    }

    private func status(forTab id: UUID, countingDraft: Bool, visiting: Set<UUID> = []) -> TaskStatus {
        let background = backgroundWork(tabID: id)
        return Self.effectiveStatus(
            own: ownStatus(forTab: id),
            subagentsWorking: subagentsWorking(tabID: id),
            childrenWorking: hasChildKeepingItWaiting(id, visiting: visiting),
            dormant: dormantTabs.contains(id),
            hasDraft: countingDraft && drafts.hasDraft(forTab: id),
            backgroundTasksRunning: background.tasks,
            monitorsRunning: background.monitors
        )
    }

    /// `status(forTab:)` without the draft, background tasks or child
    /// sessions. Observers get this, so a turn that ends with a draft waiting
    /// or a child still working reads as `awaitingReply` to the unread mark
    /// and the notifier, and neither typing nor a task or child finishing
    /// reports a status change.
    func agentStatus(forTab id: UUID) -> TaskStatus {
        Self.effectiveStatus(
            own: ownStatus(forTab: id),
            subagentsWorking: subagentsWorking(tabID: id),
            dormant: dormantTabs.contains(id)
        )
    }

    /// Whether a tab was restored from disk with no process behind it. Its
    /// transcripts describe what was in flight when the app quit, so nothing
    /// read from them is happening now.
    func isDormant(tabID: UUID) -> Bool {
        dormantTabs.contains(tabID)
    }

    func hasWorkingSubagents(tabID: UUID) -> Bool {
        subagentsWorking(tabID: tabID) && !dormantTabs.contains(tabID)
    }

    func hasLiveSubagents(tabID: UUID) -> Bool {
        tabsWithLiveSubagents.contains(tabID)
    }

    private func subagentsWorking(tabID: UUID) -> Bool {
        tabsWithWorkingSubagents.contains(tabID) || tabsWithLiveSubagents.contains(tabID)
    }

    /// Only registered children count: a closed one is forgotten.
    private func hasChildKeepingItWaiting(_ tabID: UUID, visiting: Set<UUID>) -> Bool {
        let visiting = visiting.union([tabID])
        return parentOfTab.contains { child, parent in
            parent == tabID && !visiting.contains(child) && tabStatuses[child] != nil
                && status(forTab: child, countingDraft: false, visiting: visiting).keepsParentWaiting
        }
    }

    private func isChild(_ tabID: UUID) -> Bool {
        parentOfTab[tabID] != nil
    }

    /// A child whose parent is in the same task rolls up into that parent
    /// rather than into the task.
    private func topLevelTabs(of tabs: Set<UUID>) -> [UUID] {
        tabs.filter { tab in parentOfTab[tab].map { !tabs.contains($0) } ?? true }
    }

    /// Every tab's status as its agent left it, without any draft.
    var effectiveTabStatuses: [TaskStatus] {
        tabStatuses.keys.map { agentStatus(forTab: $0) }
    }

    /// The tab's own status, ignoring its subagents.
    func ownStatus(forTab id: UUID) -> TaskStatus {
        tabStatuses[id] ?? .notStarted
    }

    /// Working subagents, or child sessions that `keepsParentWaiting`, raise a
    /// settled tab to `waitingOnSubagents`, so the
    /// task never reads as finished while it is still moving. Every state
    /// that wants the user outranks that, along with `error` and
    /// `interrupted`: they need the user either way, and a subagent cannot
    /// answer for them.
    ///
    /// A tab never holds `done` — only a subagent reaches it — so it is left
    /// alone rather than raised.
    ///
    /// Restored tabs are dormant and never raised by their own subagents:
    /// that "working" is the state the transcript was left in, not a live
    /// process. A child session reports live, so it still raises one.
    ///
    /// Running background tasks raise a settled tab to
    /// `waitingOnBackgroundTasks`, and running monitors alone raise it to
    /// `monitoring`. A dormant tab has no process, so its tracker entries are
    /// never raised.
    ///
    /// A draft shows over a resting, monitoring or interrupted status, since
    /// the user's next message is the news there; anything the agent is doing
    /// or wants, background tasks and an error included, outranks it.
    static func effectiveStatus(
        own: TaskStatus,
        subagentsWorking: Bool,
        childrenWorking: Bool = false,
        dormant: Bool = false,
        hasDraft: Bool = false,
        backgroundTasksRunning: Bool = false,
        monitorsRunning: Bool = false
    ) -> TaskStatus {
        var status = raised(own, subagentsWorking: (subagentsWorking && !dormant) || childrenWorking)
        if !dormant, status == .notStarted || status == .awaitingReply || status == .monitoring {
            if backgroundTasksRunning {
                status = .waitingOnBackgroundTasks
            } else if monitorsRunning {
                status = .monitoring
            }
        }
        switch status {
        case .notStarted, .awaitingReply, .monitoring, .interrupted, .interruptedByRestart:
            return hasDraft ? .drafted : status
        default: return status
        }
    }

    private static func raised(_ own: TaskStatus, subagentsWorking: Bool) -> TaskStatus {
        guard subagentsWorking else { return own }
        switch own {
        case .notStarted, .awaitingReply, .monitoring, .waitingOnSubagents:
            return .waitingOnSubagents
        case .working, .planApproval, .questionAsked, .permissionNeeded, .needsTerminalInput,
             .error, .interrupted, .interruptedByRestart, .done, .drafted, .waitingOnBackgroundTasks:
            return own
        }
    }

    func taskID(forTab id: UUID) -> UUID? {
        tabsByTask.first(where: { $0.value.contains(id) })?.key
    }

    /// The highest status among the task's top-level tabs, each with its
    /// child sessions rolled in. Sees a draft only in a registered tab, and
    /// never one in a child session: its draft belongs to the child's own row.
    /// A view showing the task reads `status(forTask:tabIDs:)`, and code that
    /// reacts to what the agents did reads `agentStatus(forTask:)`.
    func status(forTask id: UUID) -> TaskStatus {
        guard let tabs = tabsByTask[id] else { return .notStarted }
        return TaskStatus.aggregate(topLevelTabs(of: tabs).map { status(forTab: $0, countingDraft: !isChild($0)) })
    }

    /// Records the tab a child session belongs to. Its draft never shows on
    /// its task, and while it `keepsParentWaiting`, a settled parent reads
    /// `waitingOnSubagents`.
    /// Outlives `forget`, so an archived child is still one when it returns.
    func setParent(_ parentID: UUID, ofChild tabID: UUID) {
        guard parentID != tabID else { return }
        parentOfTab[tabID] = parentID
    }

    func clearParent(ofChild tabID: UUID) {
        parentOfTab.removeValue(forKey: tabID)
    }

    /// `status(forTask:)` that also counts a draft in any of `tabIDs`, since a
    /// tab registers only when its agent first launches.
    func status(forTask id: UUID, tabIDs: [UUID]) -> TaskStatus {
        let registered = tabsByTask[id] ?? []
        let drafted = tabIDs.contains {
            !registered.contains($0) && !isChild($0) && drafts.hasDraft(forTab: $0)
        }
        guard drafted else { return status(forTask: id) }
        return TaskStatus.aggregate([status(forTask: id), .drafted])
    }

    func agentStatus(forTask id: UUID) -> TaskStatus {
        guard let tabs = tabsByTask[id] else { return .notStarted }
        return TaskStatus.aggregate(topLevelTabs(of: tabs).map { agentStatus(forTab: $0) })
    }

    /// Counts a child session's summons too, which its task row does not show.
    var tasksNeedingInput: Int {
        tabsByTask.values.count { tabs in tabs.contains { agentStatus(forTab: $0).wantsAttention } }
    }

    /// Every tab doing something, with the task it belongs to.
    ///
    /// `KeepAwakeCoordinator` reads this to decide whether the Mac may sleep.
    /// Waiting states are included and filtered there, because whether they
    /// count depends on Remote Control, which this type knows nothing about.
    var activeTabs: [(taskID: UUID, tabID: UUID, status: TaskStatus)] {
        tabsByTask.flatMap { taskID, tabs in
            tabs.compactMap { tabID -> (UUID, UUID, TaskStatus)? in
                // Attention still wins in the sidebar, but a parent waiting
                // for permission does not stop its other children working.
                // Stay Awake must see that independent live activity.
                let childWorking = hasWorkingSubagents(tabID: tabID)
                let status: TaskStatus = childWorking ? .working : agentStatus(forTab: tabID)
                guard status == .working || status.wantsAttention else { return nil }
                return (taskID, tabID, status)
            }
        }
    }

    /// Every tab with a background task still running, with the task it
    /// belongs to. A tab whose task never registered is dropped, the way
    /// `setSubagentActivity` drops one.
    var backgroundTaskTabs: [BackgroundTaskTab] {
        backgroundTasks.tabsWithBackgroundTasks.compactMap { tabID, kind, description, count, monitors in
            guard let taskID = tabsByTask.first(where: { $0.value.contains(tabID) })?.key else { return nil }
            return BackgroundTaskTab(
                taskID: taskID, tabID: tabID, kind: kind, description: description,
                tasks: count - monitors, monitors: monitors
            )
        }
    }

    // MARK: - Writing

    func apply(_ event: HookEvent, taskID: UUID, tabID: UUID) {
        // A `/clear` ends a session while the agent keeps running, so the
        // usual "session ended means the turn is over" reading is wrong here.
        guard !event.endsClearedSession else { return }
        guard let status = Self.status(for: event.kind) else { return }
        setStatus(status, taskID: taskID, tabID: tabID)
    }

    /// The PTY child exiting means no agent is running, whatever the last
    /// hook said.
    func handleSurfaceExit(taskID: UUID, tabID: UUID, processAlive: Bool) {
        setStatus(processAlive ? .error : .awaitingReply, taskID: taskID, tabID: tabID)
    }

    /// Registers a tab restored from disk with the status it last persisted,
    /// read through `afterRelaunch`. It has no process behind it and will not
    /// get one until the user sends a message, so it stays deaf to anything
    /// its old transcript says until a live session reports.
    func restore(tabID: UUID, taskID: UUID, lastStatus: TaskStatus = .notStarted) {
        setStatus(lastStatus.afterRelaunch, taskID: taskID, tabID: tabID, notifiable: false, dormant: true)
    }

    /// `notifiable` is false when the app, not the user, started whatever
    /// produced this status. The status still stands — the sidebar and the
    /// chat both show it — but no system notification goes out for it.
    func setStatus(_ status: TaskStatus, taskID: UUID, tabID: UUID, notifiable: Bool = true) {
        setStatus(status, taskID: taskID, tabID: tabID, notifiable: notifiable, dormant: false)
    }

    /// Observers see a restored tab as already dormant.
    private func setStatus(_ status: TaskStatus, taskID: UUID, tabID: UUID, notifiable: Bool, dormant: Bool) {
        // Terminal hooks carry the task at launch even after a tab moves.
        let taskID = tabsByTask.first(where: { $0.value.contains(tabID) })?.key ?? taskID
        tabsByTask[taskID, default: []].insert(tabID)
        if !dormant { dormantTabs.remove(tabID) }
        guard tabStatuses[tabID] != status else {
            if dormant { dormantTabs.insert(tabID) }
            return
        }

        let previousTabStatus = agentStatus(forTab: tabID)
        let previousTaskStatus = agentStatus(forTask: taskID)
        let wasInStretch = isInStretch(tabID)
        let ancestorStretches = ancestorStretches(of: tabID)
        if dormant { dormantTabs.insert(tabID) }
        Log.status.info("Tab \(tabID, privacy: .public) in task \(taskID, privacy: .public): \(self.tabStatuses[tabID]?.rawValue ?? "unregistered", privacy: .public) → \(status.rawValue, privacy: .public)")
        tabStatuses[tabID] = status
        report(
            taskID: taskID,
            tabID: tabID,
            previousTabStatus: previousTabStatus,
            previousTaskStatus: previousTaskStatus,
            wasInStretch: wasInStretch,
            ancestorStretches: ancestorStretches,
            notifiable: notifiable
        )
    }

    /// Records whether a tab's conversation still has subagents working.
    /// Fed from `TranscriptStore`, which watches each subagent transcript.
    ///
    /// The task is resolved here because the transcript layer only knows tab
    /// IDs. A tab that never registered has no task to aggregate into, so its
    /// activity is dropped rather than inventing one.
    func setSubagentActivity(tabID: UUID, working: Bool) {
        updateSubagents(.transcript, tabID: tabID, working: working)
    }

    /// Records whether a headless tab's CLI lists a subagent among its live
    /// background tasks. Either source keeps the tab from reading as settled.
    func setLiveSubagentActivity(tabID: UUID, working: Bool) {
        updateSubagents(.liveList, tabID: tabID, working: working)
    }

    private enum SubagentSource { case transcript, liveList }

    private func updateSubagents(_ source: SubagentSource, tabID: UUID, working: Bool) {
        guard let taskID = tabsByTask.first(where: { $0.value.contains(tabID) })?.key else { return }
        let current = switch source {
        case .transcript: tabsWithWorkingSubagents.contains(tabID)
        case .liveList: tabsWithLiveSubagents.contains(tabID)
        }
        guard current != working else { return }

        let previousTabStatus = agentStatus(forTab: tabID)
        let previousTaskStatus = agentStatus(forTask: taskID)
        let wasInStretch = isInStretch(tabID)
        let ancestorStretches = ancestorStretches(of: tabID)
        switch (source, working) {
        case (.transcript, true): tabsWithWorkingSubagents.insert(tabID)
        case (.transcript, false): tabsWithWorkingSubagents.remove(tabID)
        case (.liveList, true): tabsWithLiveSubagents.insert(tabID)
        case (.liveList, false): tabsWithLiveSubagents.remove(tabID)
        }
        report(
            taskID: taskID,
            tabID: tabID,
            previousTabStatus: previousTabStatus,
            previousTaskStatus: previousTaskStatus,
            wasInStretch: wasInStretch,
            ancestorStretches: ancestorStretches
        )
    }

    /// When the tab started the stretch of work it is in now, or nil if it is
    /// resting. Reset every time work starts after a rest, so the clock times
    /// this stretch rather than the tab's whole life. A turn ending while its
    /// subagents, child sessions or background tasks carry on is not a rest,
    /// and neither is a turn they wake.
    func workStarted(forTab id: UUID) -> Date? {
        isInStretch(id) ? workStartedAt[id] : nil
    }

    /// The oldest running clock among a task's top-level tabs, so a collapsed
    /// task reports the work that has been going longest.
    func workStarted(forTask id: UUID) -> Date? {
        guard let tabs = tabsByTask[id] else { return nil }
        return topLevelTabs(of: tabs).compactMap { workStarted(forTab: $0) }.min()
    }

    /// Delegated work can end without any event reaching here, so the clock
    /// is never cleared on a rest; reads check this instead.
    private func isInStretch(_ tabID: UUID) -> Bool {
        let status = status(forTab: tabID, countingDraft: false)
        return status.isActive || status.hidesUnread
    }

    /// Announces effective status, so a notifier or snapshot never sees a
    /// finished turn the subagents contradict.
    private func report(
        taskID: UUID,
        tabID: UUID,
        previousTabStatus: TaskStatus,
        previousTaskStatus: TaskStatus,
        wasInStretch: Bool,
        ancestorStretches: [(tabID: UUID, wasInStretch: Bool)],
        notifiable: Bool = true
    ) {
        let newTabStatus = agentStatus(forTab: tabID)
        if newTabStatus != previousTabStatus {
            if newTabStatus.isActive, workStartedAt[tabID] == nil || !(previousTabStatus.isActive || wasInStretch) {
                workStartedAt[tabID] = Date()
            }
            for observer in tabStatusObservers.values {
                observer(taskID, tabID, newTabStatus, notifiable)
            }
        }
        restartClocks(of: ancestorStretches)
        let newTaskStatus = agentStatus(forTask: taskID)
        if newTaskStatus != previousTaskStatus {
            onTaskStatusChanged?(taskID, newTaskStatus)
        }
    }

    /// A child moves its ancestors' stretches without any report for them,
    /// so their clocks are restarted here.
    private func ancestorStretches(of tabID: UUID) -> [(tabID: UUID, wasInStretch: Bool)] {
        var stretches: [(tabID: UUID, wasInStretch: Bool)] = []
        var current = tabID
        while let parent = parentOfTab[current], parent != tabID, !stretches.contains(where: { $0.tabID == parent }) {
            stretches.append((parent, isInStretch(parent)))
            current = parent
        }
        return stretches
    }

    private func restartClocks(of ancestorStretches: [(tabID: UUID, wasInStretch: Bool)]) {
        for (ancestor, wasInStretch) in ancestorStretches {
            switch (wasInStretch, isInStretch(ancestor)) {
            case (false, true): workStartedAt[ancestor] = Date()
            case (true, false): workStartedAt.removeValue(forKey: ancestor)
            default: break
            }
        }
    }

    /// Registers a tab so its task aggregates correctly before any event
    /// arrives.
    func register(tabID: UUID, taskID: UUID, status: TaskStatus = .notStarted) {
        tabsByTask[taskID, default: []].insert(tabID)
        if tabStatuses[tabID] == nil {
            tabStatuses[tabID] = status
        }
    }

    /// Moves only ownership; live status, elapsed time, and background work
    /// stay attached to the same tab and no turn notification is emitted.
    func reparent(tabID: UUID, taskID: UUID) {
        let previousOwners = tabsByTask.keys.filter { tabsByTask[$0]?.contains(tabID) == true && $0 != taskID }
        guard !previousOwners.isEmpty else { return }
        let oldDestinationStatus = agentStatus(forTask: taskID)
        for previous in previousOwners {
            let oldStatus = agentStatus(forTask: previous)
            tabsByTask[previous]?.remove(tabID)
            if tabsByTask[previous]?.isEmpty == true { tabsByTask.removeValue(forKey: previous) }
            let newStatus = agentStatus(forTask: previous)
            if newStatus != oldStatus { onTaskStatusChanged?(previous, newStatus) }
        }
        tabsByTask[taskID, default: []].insert(tabID)
        let newDestinationStatus = agentStatus(forTask: taskID)
        if newDestinationStatus != oldDestinationStatus { onTaskStatusChanged?(taskID, newDestinationStatus) }
    }

    func forget(tabID: UUID, taskID: UUID) {
        Log.status.info("Forgot tab \(tabID, privacy: .public) in task \(taskID, privacy: .public)")
        backgroundTasks.forget(tabID: tabID)
        tabStatuses.removeValue(forKey: tabID)
        tabsWithWorkingSubagents.remove(tabID)
        tabsWithLiveSubagents.remove(tabID)
        dormantTabs.remove(tabID)
        workStartedAt.removeValue(forKey: tabID)
        tabsByTask[taskID]?.remove(tabID)
        if tabsByTask[taskID]?.isEmpty == true {
            tabsByTask.removeValue(forKey: taskID)
        }
    }

    func reset() {
        backgroundTasks.reset()
        tabStatuses.removeAll()
        tabsWithWorkingSubagents.removeAll()
        tabsWithLiveSubagents.removeAll()
        dormantTabs.removeAll()
        parentOfTab.removeAll()
        workStartedAt.removeAll()
        tabsByTask.removeAll()
    }

    /// Nil means the event carries no status meaning and is ignored.
    ///
    /// A notification is the terminal transport's only way to say the agent
    /// wants the user, and it never says why — hence the unnamed status. The
    /// headless transport names its reason instead, in `HeadlessSession`.
    static func status(for kind: HookEvent.Kind) -> TaskStatus? {
        switch kind {
        case .sessionStart, .userPromptSubmit, .preToolUse, .postToolUse:
            .working
        case .notification:
            .needsTerminalInput
        case .stop, .subagentStop, .sessionEnd:
            .awaitingReply
        case .unknown:
            nil
        }
    }
}

/// A tab running background tasks, with the task it belongs to. `kind` and
/// `description` are its oldest task's; `count` is how many it runs.
struct BackgroundTaskTab: Equatable {
    let taskID: UUID
    let tabID: UUID
    let kind: BackgroundTaskTracker.Kind
    let description: String?
    /// Running tasks other than monitors.
    var tasks: Int
    var monitors: Int

    /// Without counts, the tab runs one task of `kind`.
    init(
        taskID: UUID,
        tabID: UUID,
        kind: BackgroundTaskTracker.Kind,
        description: String?,
        tasks: Int? = nil,
        monitors: Int? = nil
    ) {
        self.taskID = taskID
        self.tabID = tabID
        self.kind = kind
        self.description = description
        self.tasks = tasks ?? (kind == .monitor ? 0 : 1)
        self.monitors = monitors ?? (kind == .monitor ? 1 : 0)
    }
}
