import AppKit
import SwiftUI
import SwiftData

struct IssuesUpkeep: ViewModifier {
    let issues: IssuesState
    let tasks: [WorkTask]

    func body(content: Content) -> some View {
        content
            .onChange(of: issues.accounts, initial: true) { _, accounts in
                issues.discardDisconnectedAccounts(accounts)
            }
            .onChange(of: issues.keyRevisions) { issues.reloadAfterKeyChange() }
            .onChange(of: tasks.flatMap { $0.liveTabs.compactMap(\.issueTarget) }, initial: true) { _, targets in
                issues.keepOpen(targets)
            }
    }
}

struct MainWindow: View {
    @Environment(\.modelContext) private var context
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openSettings) private var openSettings
    @State private var selection: SidebarSelection?
    @State private var issues = IssuesState()
    @State private var statusPersistence: StatusPersistence?
    @State private var statusNotifier: StatusNotifier?
    @State private var archiveShown = false
    @State private var importSource: ImportSource?
    @State private var importRequest = ImportRequest.shared
    @State private var hostWindow: NSWindow?
    @State private var cliRegistrationID = UUID()
    @State private var fullDiskAccessShown = false
    @State private var tabPendingStartFresh: TaskTab?
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var pendingWorktreeRemoval: WorktreeRemovalPrompt.PendingRemoval?
    @State private var worktreeRemovalError: WorktreeRemovalPrompt.Failure?
    @State private var pendingLiveAgentRemoval: PendingLiveAgentRemoval?
    /// Read only by the column-width modifiers, so a resize re-runs them
    /// rather than this whole view.
    @State private var columnWidths = WindowColumnWidths()
    @State private var search = ConversationSearchModel()

    @Query(filter: #Predicate<WorkTask> { !$0.isArchived }, sort: \WorkTask.orderIndex)
    private var tasks: [WorkTask]
    @Query(sort: \TaskGroup.orderIndex)
    private var groups: [TaskGroup]

    var body: some View {
        let showsAgentProviders = AgentProviderIcon.hasMixedProviders(in: tasks)
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar(showsAgentProviders: showsAgentProviders)
            // Chrome, not chat: the fixed default rather than the user's chat
            // font size, so enlarging the conversation's type leaves the
            // sidebar's own scale where it is.
            .plumeTheme(
                bodySize: CGFloat(AppSettings.defaultChatFontSize),
                setsAmbientFont: false
            )
        } detail: {
            detail(showsAgentProviders: showsAgentProviders)
                .background { SwitchTransitionDetailAnchor() }
        }
        .modifier(IssuesUpkeep(issues: issues, tasks: tasks))
        .environment(issues)
        .environment(\.startIssueSession, startSession)
        .environment(\.openTaskTab) { open(taskID: $0, tabID: $1) }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            columnWidths.window = newWidth
        }
        .modifier(WindowFloor(
            task: selectedTask,
            sidebarVisible: columnVisibility != .detailOnly,
            widths: columnWidths
        ))
        .sheet(isPresented: $archiveShown) {
            ArchiveView()
        }
        .sheet(item: $importSource) { source in
            ImportSheet(source: source)
        }
        .sheet(isPresented: $fullDiskAccessShown) {
            FullDiskAccessSheet {
                fullDiskAccessShown = false
            }
        }
        .task {
            // The flag is set even when the sheet is skipped, so a user who
            // already has access is never shown it later either.
            guard !AppSettings.shared.hasPromptedForFullDiskAccess else { return }
            AppSettings.shared.hasPromptedForFullDiskAccess = true
            fullDiskAccessShown = !FullDiskAccess.isGranted
        }
        .background {
            WindowProbe { window in
                guard hostWindow !== window else { return }
                hostWindow = window
                if let window { importRequest.register(window) }
            }
            .allowsHitTesting(false)
        }
        .onChange(of: hostWindow) { tintTitlebar() }
        .onChange(of: GhosttyRuntime.shared.resolvedThemeDefinitions) { tintTitlebar() }
        .onChange(of: importRequest.targetWindowNumber) {
            guard let source = importRequest.take(for: hostWindow), importSource == nil else { return }
            hostWindow?.makeKeyAndOrderFront(nil)
            importSource = source
        }
        .modifier(SceneCommands(window: self))
        .modifier(StartFreshDialogModifier(pendingTab: $tabPendingStartFresh))
        .modifier(worktreeRemovalDialog)
        .modifier(liveAgentRemovalDialog)
        .onChange(of: tasks.map(\.id)) { _, ids in
            if let id = selection?.taskID, !ids.contains(id) { selection = .home }
        }
        .onChange(of: AppSettings.shared.labsReviewEnabled) { _, isEnabled in
            if !isEnabled, selection == .reviews { choose(.home) }
        }
        .onChange(of: AppSettings.shared.labsIssuesEnabled) { _, isEnabled in
            if !isEnabled, selection == .issues { choose(.home) }
        }
        .onChange(of: selection) { old, new in
            TaskOpenStamps.shared.record([old?.taskID, new?.taskID].compactMap { $0 }) { [context] id, date in
                let task = try? context.fetch(FetchDescriptor<WorkTask>(predicate: #Predicate { $0.id == id })).first
                task?.lastOpenedAt = date
            }
        }
        .clearsUnreadOnView(of: selectedTask)
        .onChange(of: Notifier.shared.pendingRoute) { _, route in
            guard let route else { return }
            open(taskID: route.taskID, tabID: route.tabID)
            Notifier.shared.pendingRoute = nil
        }
        .task {
            statusPersistence = StatusPersistence(context: context)
            installNotifications()
            // Held by the singleton, not this view: the assertion has to
            // outlive a closed window, or the Mac would sleep mid-turn.
            KeepAwakeCoordinator.shared.start()
            restoreStatusMonitoring()
            openHomeAtLaunch()
            StartupWarmPass.shared.warm(directories: StartupWarmPass.directories(for: tasks))
            #if DEBUG
            await SmokeHarness.runIfRequested(context: context, selection: selectedTaskID)
            #endif
        }
        .onDisappear {
            CLICommandHandler.shared.unregisterWindow(cliRegistrationID)
        }
    }

    /// These closures read live view state, so they are installed here rather
    /// than captured anywhere longer-lived.
    private func tintTitlebar() {
        guard let hostWindow else { return }
        AppDelegate.tintTitlebar(of: hostWindow)
    }

    private func installNotifications() {
        Notifier.shared.audience = {
            NotificationAudience(
                isAppActive: NSApp.isActive,
                selectedTaskID: selection?.taskID,
                onScreenTabIDs: Set(selectedTask.map {
                    TabVisibility.onScreen($0.paneTabIDs, maximizedPane: TaskStore.maximizedPane(in: $0))
                } ?? []),
                focusedTabID: selectedTask?.selectedTabID
            )
        }
        let tabDisplayTitle: (UUID) -> String? = { tabID in
            tasks.lazy.flatMap(\.tabs).first { $0.id == tabID }?.displayTitle
        }
        statusNotifier = StatusNotifier { tabID in
            TitleStore.shared.title(forTab: tabID)
                ?? tabDisplayTitle(tabID)
                ?? AppIdentity.displayName
        }
        UnreadStore.shared.observe(StatusEngine.shared) { Notifier.shared.audience() }
        UnreadPersistence().install { tabID in tasks.lazy.flatMap(\.tabs).first { $0.id == tabID } }
        TerminalAlerts.shared.taskID = { tabID in
            tasks.first { $0.tabs.contains { $0.id == tabID } }?.id
        }
        TerminalAlerts.shared.tabDisplayTitle = tabDisplayTitle
        CLICommandHandler.shared.registerWindow(cliRegistrationID, .init(
            window: { hostWindow },
            task: { taskID in tasks.first { $0.id == taskID } },
            taskIDForTab: { tabID in tasks.first { $0.tabs.contains { $0.id == tabID } }?.id },
            context: context,
            reveal: { taskID in choose(.task(taskID)) },
            selectedTaskID: { selection?.taskID },
            openSettings: { openSettings() }
        ))
    }

    /// Selects a task, then its tab within that task, for a notification or
    /// Home row click. A task or tab deleted since then doesn't match, and
    /// the click does nothing.
    private func open(taskID: UUID, tabID: UUID) {
        guard let task = liveTask(id: taskID) else { return }
        // Selecting the tab would mark it seen while nothing shows it.
        if task.isReviewsSurface, !AppSettings.shared.labsReviewEnabled { return }
        if task.isIssuesSurface, !AppSettings.shared.labsIssuesEnabled { return }
        let tab = task.orderedTabs.first { $0.id == tabID }
        // Selected before the switch begins, so it waits on the tab it reveals.
        if let tab { TaskStore.selectTab(tab, in: task) }
        choose(.task(task.id))
        guard let tab else { return }
        BellStore.shared.markSeen(tabID: tab.id)
        Notifier.shared.dismiss(tabID: tab.id)
    }

    /// A task can take seconds to start, so one that finishes after the user
    /// has moved on leaves their selection alone.
    private func selectStartedFromHome(_ taskID: UUID) {
        guard selection == .home else { return }
        choose(.task(taskID))
    }

    private var selectedTask: WorkTask? {
        switch selection {
        case .task(let taskID): tasks.first { $0.id == taskID }
        case .reviews: tasks.first(where: \.isReviewsSurface) ?? TaskStore.existingReviewsSurface(in: context)
        case .issues: tasks.first(where: \.isIssuesSurface) ?? TaskStore.existingSurface(.issues, in: context)
        case .home, nil: nil
        }
    }

    /// The `@Query` lags a task inserted this turn, such as the Reviews
    /// surface a row's first click creates.
    private func liveTask(id: UUID) -> WorkTask? {
        if let task = tasks.first(where: { $0.id == id }) { return task }
        let descriptor = FetchDescriptor<WorkTask>(predicate: #Predicate { $0.id == id })
        return ((try? context.fetch(descriptor)) ?? []).first { !$0.isArchived }
    }

    private var selectedTaskID: Binding<UUID?> {
        Binding(
            get: { selection?.taskID },
            set: { selection = $0.map(SidebarSelection.task) }
        )
    }

    /// The selected task when it stands for work, which a new task can
    /// start from. The Reviews surface's folders are only its reviews'.
    private var selectedWorkTask: WorkTask? {
        selectedTask.flatMap { $0.isSurface ? nil : $0 }
    }

    fileprivate func searchConversations() {
        if columnVisibility == .detailOnly { columnVisibility = .all }
        search.requestFocus()
    }

    fileprivate func newAgentTask() {
        HomeComposerTab.shared.compose(from: selectedWorkTask)
        choose(.home)
    }

    private func startSession(_ issue: LinearIssue) {
        let source = selection
        let tabID = selectedTask?.selectedTabID
        Task {
            await DraftStore.shared.waitForLoad()
            guard selection == source, selectedTask?.selectedTabID == tabID else { return }
            HomeComposerTab.shared.compose(mentioning: issue)
            choose(.home)
        }
    }

    fileprivate func newTerminalTask() {
        let group = selectedWorkTask?.group
        let siblings = TaskStore.listed(tasks).filter { $0.group?.id == group?.id }
        let task = TaskStore.createTask(
            in: context,
            group: group,
            siblings: siblings,
            defaultsToRecentFolder: true,
            inheritingFrom: selectedWorkTask,
            firstTab: .terminal
        )
        choose(.task(task.id))
    }

    @ViewBuilder
    private func detail(showsAgentProviders: Bool) -> some View {
        if let task = selectedTask {
            TaskDetailView(task: task, showsAgentProviders: showsAgentProviders)
        } else if selection == .home {
            HomeView(tasks: navigableTasks, open: open(taskID:tabID:), select: selectStartedFromHome)
        } else {
            ContentUnavailableView(
                "No Task Selected",
                systemImage: "sidebar.left",
                description: Text(AppSettings.shared.shortcutBindings[.newTask].map { "Select a task, or press \($0.displayName) to start one." }
                    ?? "Select a task, or click + to start one.")
            )
            .themeTint(colorScheme: colorScheme)
        }
    }

    /// Broken out of `body` because the full `SidebarView(...)` initializer
    /// call inline there defeats the type checker's time budget.
    private func sidebar(showsAgentProviders: Bool) -> some View {
        SidebarView(
            selection: Binding(get: { selection }, set: { choose($0) }),
            archiveShown: $archiveShown,
            showsAgentProviders: showsAgentProviders,
            requestArchive: { requestRemoval(of: $0, verb: .archive) },
            requestDelete: { requestRemoval(of: $0, verb: .delete) },
            newAgentTask: newAgentTask,
            newTerminalTask: newTerminalTask,
            search: search
        )
        .modifier(SidebarColumnWidth(task: selectedTask, widths: columnWidths))
        .plumeControlsHidden(columnVisibility == .detailOnly)
    }

    /// Its own `ViewModifier` so `body`'s modifier chain stays within a
    /// Release build's type-checking budget.
    ///
    /// The window's focused scene values are published here, and republished
    /// when the window becomes key or the app becomes active. SwiftUI hands
    /// the menu bar only values published while the scene is active, so values
    /// from a launch that rendered before activation would stay nil until
    /// something else re-rendered this view.
    private struct SceneCommands: ViewModifier {
        let window: MainWindow
        @State private var activations = 0

        private var splitToggle: (() -> Void)? {
            guard let task = window.selectedTask else { return nil }
            if task.isSplit { return { TaskStore.closeSplit(in: task) } }
            return TaskStore.canSplitRight(in: task) ? { TaskStore.splitRight(in: task) } : nil
        }

        func body(content: Content) -> some View {
            let _ = activations
            content
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    activations += 1
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                    if let hostWindow = window.hostWindow, note.object as? NSWindow === hostWindow { activations += 1 }
                }
                .focusedSceneValue(\.showArchiveAction) { window.archiveShown = true }
                .focusedSceneValue(\.showImportAction) { source in
                    if window.importSource == nil { window.importSource = source }
                }
                .plumeMenuItem(
                    AccessibilityID.splitToggle,
                    label: window.selectedTask?.isSplit == true ? "close split" : "split right",
                    isPresent: window.selectedTask != nil,
                    isEnabled: splitToggle != nil
                ) { splitToggle?() }
                .focusedSceneValue(\.showHomeAction) { window.choose(.home) }
                .focusedSceneValue(\.searchConversationsAction, window.searchConversations)
                .plumeMenuItem(AccessibilityID.searchConversationsInvoke, invoke: window.searchConversations)
                .focusedSceneValue(\.selectAdjacentTask) { offset in
                    let destination = SidebarKeyboardNavigation.destination(
                        from: window.selection,
                        in: SidebarKeyboardNavigation.entries(
                            taskIDs: window.navigableTasks.map(\.id),
                            showsReviews: AppSettings.shared.labsReviewEnabled,
                            showsIssues: AppSettings.shared.labsIssuesEnabled
                        ),
                        offset: offset
                    )
                    if let destination { window.choose(destination) }
                }
                .focusedSceneValue(\.newTaskAction, window.newAgentTask)
                .plumeMenuItem(AccessibilityID.newTaskInvoke, label: "new task", invoke: window.newAgentTask)
                .focusedSceneValue(\.newTerminalTaskAction, window.newTerminalTask)
                .plumeMenuItem(AccessibilityID.newTerminalTaskInvoke, label: "new terminal task", invoke: window.newTerminalTask)
                .focusedSceneValue(\.taskCommands, window.selectedTask.map { task in
                    TaskCommands(
                        addTab: task.isSurface ? nil : { kind in
                            TaskStore.addTab(to: task, kind: kind, in: window.context)
                        },
                        selectTab: { index in TaskStore.selectTab(atIndex: index, in: task) },
                        cycleTab: { offset in TaskStore.cycleTab(by: offset, in: task) },
                        closeSelectedTab: {
                            if !task.isSurface, KeyboardRemoval.deletesTaskOnClose(tabCount: task.tabs.count) {
                                window.requestRemoval(of: task, verb: .delete)
                                return true
                            }
                            guard let tab = task.orderedTabs.first(where: { $0.id == task.selectedTabID })
                            else { return false }
                            // Handled, so ⌘W never falls through to closing the window.
                            guard !tab.isPinned else {
                                NSSound.beep()
                                return true
                            }
                            MarkdownUnsavedChanges.confirmClose(tab) { TaskStore.closeTab(tab, in: window.context) }
                            return true
                        },
                        archiveSelectedTask: task.isSurface ? nil : {
                            window.requestRemoval(of: task, verb: .archive)
                        },
                        startFreshSelectedTab: window.tabWithResumableSession(in: task).map { tab in
                            { window.tabPendingStartFresh = tab }
                        },
                        isSplit: task.isSplit,
                        toggleSplit: splitToggle,
                        focusOtherPane: task.isSplit ? { TaskStore.focusOtherPane(in: task) } : nil,
                        isReviewEnabled: AppSettings.shared.labsReviewEnabled && !task.isIssuesSurface,
                        isIssuesEnabled: AppSettings.shared.labsIssuesEnabled && !task.isSurface,
                        isWebTabsEnabled: AppSettings.shared.labsWebTabsEnabled,
                        promptOpenPullRequest: { OpenPullRequestPrompt.shared.taskID = task.id },
                        showPullRequestMode: task.orderedTabs.first(where: { $0.id == task.selectedTabID }).flatMap { tab in
                            guard AppSettings.shared.labsReviewEnabled, tab.kind == .review, case .pullRequest = tab.reviewTarget else { return nil }
                            return { mode in ReviewModeStore.shared.setMode(mode, for: tab.id) }
                        },
                        openFile: task.isSurface ? nil : {
                            MarkdownOpenPrompt.shared.show(for: task)
                        },
                        saveSelectedTab: task.orderedTabs.first(where: { $0.id == task.selectedTabID }).flatMap { tab in
                            guard tab.fileContent == .markdown,
                                  MarkdownDocumentStore.shared.existingDocument(for: tab.id)?.canSave == true
                            else { return nil }
                            return { FileTabActions.save(tab) }
                        }
                    )
                })
        }
    }

    /// Broken out of `body` for the same reason as `sidebar`: another
    /// `confirmationDialog`/`alert` pair inline there tips the whole
    /// expression past the type checker's time budget.
    private var worktreeRemovalDialog: WorktreeRemovalDialogModifier {
        WorktreeRemovalDialogModifier(
            pendingRemoval: $pendingWorktreeRemoval,
            removalError: $worktreeRemovalError,
            onConfirm: confirmRemoval
        )
    }

    private var liveAgentRemovalDialog: LiveAgentRemovalDialogModifier {
        LiveAgentRemovalDialogModifier(
            pendingRemoval: $pendingLiveAgentRemoval,
            onConfirm: requestWorktreeRemoval
        )
    }

    /// Every task in the order the sidebar shows them, matching
    /// `SidebarView.navigableTasks` so ⌘] / ⌘[ walk the same order as the
    /// arrow keys do inside the sidebar, and Home lists them in that order.
    private var navigableTasks: [WorkTask] {
        let listed = TaskStore.listed(tasks)
        return groups.flatMap { group in listed.filter { $0.group?.id == group.id } }
            + listed.filter { $0.group == nil }
    }

    /// Launch opens Home, the overview of every task, rather than the middle
    /// of whichever task was open last. A route that already chose a
    /// selection keeps it.
    private func openHomeAtLaunch() {
        guard selection == nil else { return }
        selection = .home
    }

    /// A selection the user or a route chose, which Home's composer starts
    /// from. Writing `selection` directly leaves the remembered task alone.
    private func choose(_ newSelection: SidebarSelection?) {
        #if DEBUG
        SwitchLatencyProbe.mark("selected")
        #endif
        let task = newSelection?.taskID.flatMap { liveTask(id: $0) }
        let available = newSelection?
            .normalized(
                reviewsSurfaceID: task?.isReviewsSurface == true ? task?.id : nil,
                issuesSurfaceID: task?.isIssuesSurface == true ? task?.id : nil
            )
            .available(reviewsEnabled: AppSettings.shared.labsReviewEnabled, issuesEnabled: AppSettings.shared.labsIssuesEnabled)
        if available == .reviews { TaskStore.reviewsSurface(in: context) }
        if available == .issues { TaskStore.issuesSurface(in: context) }
        if available != selection {
            if let hostWindow { SwitchKeyGuard.begin(in: hostWindow) }
            let incoming: WorkTask? = switch available {
            case .reviews: TaskStore.existingReviewsSurface(in: context)
            case .issues: TaskStore.existingSurface(.issues, in: context)
            case .task: task
            case .home, nil: nil
            }
            SwitchTransitionController.controller(for: hostWindow)?.beginTaskSwitch(
                revealing: SwitchTransitionController.readinessTargets(of: incoming)
            )
        }
        selection = available
        LastOpenTask.shared.record(available)
    }

    /// Entry point for both the sidebar's context menu and ⌘⌃A. A task with an
    /// agent mid-turn asks first, since either action would cut that turn
    /// off; a task that also owns a Plume-created worktree then asks again,
    /// once that risk (if any) is cleared, since removing the worktree is a
    /// second, separate risk.
    private func requestRemoval(of task: WorkTask, verb: WorktreeRemovalVerb) {
        guard !task.isSurface else { return NSSound.beep() }
        MarkdownUnsavedChanges.confirmRemoval(of: task, verb: verb.title) {
            requestRemovalOfSavedTask(task, verb: verb)
        }
    }

    private func requestRemovalOfSavedTask(_ task: WorkTask, verb: WorktreeRemovalVerb) {
        guard !TaskRemovalSafety.hasActiveAgent(task) else {
            pendingLiveAgentRemoval = .init(task: task, verb: verb)
            return
        }
        requestWorktreeRemoval(of: task, verb: verb)
    }

    private func requestWorktreeRemoval(of task: WorkTask, verb: WorktreeRemovalVerb) {
        guard WorktreeRemovalPrompt.needsConfirmation(for: task) else {
            finishRemoval(task, verb: verb, worktrees: [], deleteBranch: false)
            return
        }
        // Checks for uncommitted work before presenting the confirmation, so
        // the dialog's copy is settled before it ever appears rather than
        // mutating under the user once the check resolves. The await also
        // defers presenting past the live-agent dialog's dismissal, which
        // would otherwise drop it.
        let owned = task.ownedWorktrees
        let users = WorktreeRemovalPrompt.users(of: task, among: tasks)
        Task {
            let (plan, dirtySummaries) = await WorktreeRemovalPrompt.resolve(owned, users: users)
            pendingWorktreeRemoval = .init(task: task, verb: verb, plan: plan, dirtySummaries: dirtySummaries)
        }
    }

    private func confirmRemoval(_ removal: WorktreeRemovalPrompt.PendingRemoval, removeWorktree: Bool, deleteBranch: Bool) {
        removal.task.ownedWorktrees.removeAll { removal.plan.gone.contains($0.path) }
        finishRemoval(
            removal.task,
            verb: removal.verb,
            worktrees: removeWorktree ? removal.worktrees : [],
            deleteBranch: deleteBranch,
            inUse: removal.plan.inUse
        )
    }

    private func finishRemoval(
        _ task: WorkTask,
        verb: WorktreeRemovalVerb,
        worktrees: [WorktreeRemovalTarget],
        deleteBranch: Bool,
        inUse: [WorktreeRemovalPrompt.InUse] = []
    ) {
        TaskStore.removeWorktreesThenFinish(
            worktrees,
            of: task,
            deleteBranch: deleteBranch,
            in: context,
            onError: { error in
                worktreeRemovalError = .init(error, verb: verb)
                pendingWorktreeRemoval = nil
            },
            finish: {
                if selection == .task(task.id) { selection = .home }
                switch verb {
                case .delete:
                    WorktreeRemovalPrompt.handOff(inUse, among: tasks)
                    TaskStore.delete(task, in: context)
                case .archive: TaskStore.archive(task)
                }
                pendingWorktreeRemoval = nil
            }
        )
    }

    private func tabWithResumableSession(in task: WorkTask) -> TaskTab? {
        guard let tab = task.orderedTabs.first(where: { $0.id == task.selectedTabID }),
              tab.kind == .agent,
              let sessionID = tab.agentSessionID, !sessionID.isEmpty
        else { return nil }
        return tab
    }

    /// Replays events written while Plume was closed, then settles every tab
    /// to `notStarted` — nothing is running yet this launch, whatever the
    /// last event said, and claiming a turn ended would overstate that.
    private func restoreStatusMonitoring() {
        CodexSharedAppServer.shared.adoptRemoteThread = { thread in
            await CodexRemoteThreadAdopter.adopt(thread: thread, in: context)
        }
        LinearStore.shared.onAgentStarted = { tabID, identifiers in
            TaskStore.recordAgentStartedLinearIssues(identifiers, inTab: tabID, among: tasks)
        }
        AgentEventMonitor.shared.onSessionIDDiscovered = { tabID, sessionID in
            guard let tab = tasks.lazy.flatMap(\.tabs).first(where: { $0.id == tabID }),
                  tab.agentSessionID != sessionID
            else { return }
            tab.agentSessionID = sessionID
        }
        AgentEventMonitor.shared.onPermissionModeReported = { tabID, reported in
            guard let tab = tasks.lazy.flatMap(\.tabs).first(where: { $0.id == tabID }) else { return }
            AgentLauncher.recordReportedPermissionMode(reported, on: tab)
        }
        AgentEventMonitor.shared.onSessionCleared = { tabID, clearedSessionID in
            // Never fires for a launch's backlog replay — `AgentEventMonitor`
            // itself withholds a clear read that way. This guard covers a
            // live clear: the event's own session ID must still match what
            // the tab is carrying, so a clear for a session the tab has
            // already moved past is ignored.
            guard let tab = tasks.lazy.flatMap(\.tabs).first(where: { $0.id == tabID }),
                  let clearedSessionID, tab.agentSessionID == clearedSessionID
            else { return }
            // Dropped rather than replaced, because the new session's ID
            // arrives a moment later in its own event. Losing auto-resume if
            // Plume dies in between costs a message; keeping the stale ID
            // would silently restore the conversation the user discarded.
            tab.agentSessionID = nil
            tab.sessionJSONLPath = nil
            // The chat would otherwise keep rendering the conversation the
            // user just discarded, until the replacement session's first
            // write.
            TranscriptStore.shared.stopWatching(tabID: tabID)
            TitleStore.shared.beginNewConversation(forTab: tabID)
        }
        AgentEventMonitor.shared.onTranscriptPathDiscovered = { tabID, path in
            guard let tab = tasks.lazy.flatMap(\.tabs).first(where: { $0.id == tabID })
            else { return }
            if tab.sessionJSONLPath != path {
                tab.sessionJSONLPath = path
            }
            AgentTitleMonitor.shared.watch(tabID: tabID, transcriptPath: path)
            TranscriptStore.shared.watch(tabID: tabID, transcriptPath: path)
        }
        TranscriptStore.shared.onWorkingDirectoryChanged = { tabID, directory in
            guard let tab = tasks.lazy.flatMap(\.tabs).first(where: { $0.id == tabID }) else { return }
            TabDirectoryStore.shared.setDirectory(directory, forTab: tab)
        }
        AgentTitleMonitor.shared.onTitleDiscovered = { tabID, title, source in
            TitleStore.shared.setTitle(title, forTab: tabID, source: source)
        }
        AgentSessionManager.shared.titleContextProvider = { tabID in
            guard let tab = tasks.lazy.flatMap(\.tabs).first(where: { $0.id == tabID })
            else { return nil }
            return (tab.transport, tab.task?.title)
        }
        TitleStore.shared.onTitleChanged = { tabID, title, source in
            guard let tab = tasks.lazy.flatMap(\.tabs).first(where: { $0.id == tabID }) else { return }
            if tab.titleSource != source { tab.titleSource = source }
            guard tab.title != title else { return }
            tab.title = title
        }
        TaskTitleSummarizer.shared.onSummaryMade = { taskID, summary in
            guard let task = tasks.first(where: { $0.id == taskID }) else { return }
            if task.summarizedChatTitles != summary.chatTitles { task.summarizedChatTitles = summary.chatTitles }
            if task.summarizedTitle != summary.title { task.summarizedTitle = summary.title }
        }
        TitleStore.shared.onConversationReset = { tabID in
            guard let tab = tasks.lazy.flatMap(\.tabs).first(where: { $0.id == tabID }) else { return }
            tab.title = nil
            tab.titleSource = nil
        }

        for task in tasks {
            for tab in task.tabs where tab.kind == .agent {
                // Seeded before any watch below, so a fallback read cannot
                // outrank a title this tab earned in an earlier run.
                if let source = tab.restorableTitleSource { TitleStore.shared.seedSource(source, forTab: tab.id) }
                switch (tab.provider, tab.transport) {
                case (.claudeCode, .terminal):
                    // Every new window runs this, with processes already running.
                    AgentEventMonitor.shared.restoreWatching(taskID: task.id, tabID: tab.id)
                case (.claudeCode, .headless), (.codex, _), (.antigravity, _):
                    // The stream carries status directly once resumed; hook
                    // events are a Claude Code TUI concern, and Codex / Antigravity
                    // have no hook mechanism to watch at all.
                    break
                }
                StatusEngine.shared.restore(tabID: tab.id, taskID: task.id, lastStatus: tab.lastStatus)
                if let path = tab.sessionJSONLPath, !path.isEmpty {
                    AgentTitleMonitor.shared.watch(tabID: tab.id, transcriptPath: path)
                    TranscriptStore.shared.watch(tabID: tab.id, transcriptPath: path)
                }
            }
        }
        UnreadPersistence().restore(tasks.flatMap(\.tabs))
        DraftStore.shared.pruneRestored(keeping: Set(tasks.flatMap(\.tabs).map(\.id) + [HomeComposerTab.tabID]))
    }
}
