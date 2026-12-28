import Foundation
import os
import SwiftData

/// Runs child sessions: the sessions an agent in a headless tab starts
/// in tabs beside its own, and the notes that pass between them.
///
/// A session's id, to the model, is its tab's UUID. Only
/// `TaskTab.parentTabIDRaw`, a parent's proposals and a child's replies
/// sent to its parent are persisted; everything else here lives in memory,
/// so after a relaunch a child still reports to its parent but the held
/// notes are gone. `docs/child-sessions.md` is the reference.
@MainActor
final class ChildSessionCoordinator {
    static let shared = ChildSessionCoordinator()

    typealias PrepareWorktree = @MainActor (StartSessionRequest, TaskTab) async -> Result<ChildSessionWorkspace.Worktree?, ChildSessionError>
    /// Runs the check at the date, and returns what cancels it.
    typealias ScheduleCheck = @MainActor (Date, @escaping @MainActor () -> Void) -> @MainActor () -> Void
    private let prepareWorktree: PrepareWorktree
    private let now: @MainActor () -> Date
    private let scheduleCheck: ScheduleCheck
    private let preflight: ClaudePreflight
    private let notesDirectory: (UUID) -> URL
    private let resolveTranscriptPath: (String, String) -> String

    init(
        prepareWorktree: @escaping PrepareWorktree = ChildSessionWorkspace.worktree,
        now: @escaping @MainActor () -> Date = Date.init,
        scheduleCheck: @escaping ScheduleCheck = ChildSessionCoordinator.sleepUntil,
        preflight: ClaudePreflight = .live,
        notesDirectory: @escaping (UUID) -> URL = AppPaths.sideSessionNotesDirectory,
        resolveTranscriptPath: @escaping (String, String) -> String = { SessionJSONLReader.resolvedTranscriptPath(workingDirectory: $0, sessionID: $1) }
    ) {
        self.prepareWorktree = prepareWorktree
        self.now = now
        self.scheduleCheck = scheduleCheck
        self.preflight = preflight
        self.notesDirectory = notesDirectory
        self.resolveTranscriptPath = resolveTranscriptPath
    }

    static func sleepUntil(_ date: Date, _ check: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0.1, date.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            check()
        }
        return { task.cancel() }
    }

    private var policies: [UUID: ChildSessionWakePolicy] = [:] {
        didSet { waitingMessages.update(from: policies) }
    }
    let waitingMessages = WaitingAgentMessages()
    private var childNames: [UUID: String] = [:]
    private var silentChildren: Set<UUID> = []
    /// Turns each tab has finished, so a forced close can tell its
    /// interrupted turn ended even when a queued message starts the next one.
    private var finishedTurns: [UUID: Int] = [:]
    /// The tab whose session hands back messages the user removed.
    private var tabRemovingForUser: UUID?
    /// Quota alerts `deliverQuotaAlert` has yet to place, by tab.
    var quotaAlertsBeingDelivered: [UUID: [QuotaAlertBeingDelivered]] = [:]
    /// Per parent, what cancels the wake check due when a waking message's
    /// debounce ends or a working child reaches
    /// `ChildSessionWakePolicy.workingLimit`.
    private var wakeChecks: [UUID: @MainActor () -> Void] = [:]

    // MARK: - Wiring a session

    // Each provider's tool handler retains its tab while the session lives.
    // SwiftData can release a saved tab between the call and its approval.

    /// Serves Plume's tools to `session` and watches its turns. Called for
    /// every headless Claude launch, before `start`.
    func attach(to session: HeadlessSession, task: WorkTask, tab: TaskTab) {
        let tabID = tab.id
        session.mcpServer = PlumeMCPServer(
            role: { [weak tab] in
                guard let tab else { return .parent }
                return .init(tab: tab, isSubagent: tab.isPlumeSubagent)
            },
            startTerms: { [weak self, weak tab] arguments in
                guard let self, let tab else { return nil }
                return self.terms(startingWith: arguments, from: tab)
            },
            callTool: { [weak self, weak session] call in
                let approved = call.tool == .startSession ? session?.takeUserApproval(ofStart: call.toolUseID) : nil
                guard let self, tab.isSessionOpen else {
                    return .failure("This session's tab is closed.")
                }
                return await self.handle(call, from: tab, forkCut: session?.latestForkCut, approved: approved)
            }
        )
        session.onTurnFinished = { [weak self, weak tab] outcome in
            guard let self, let tab, tab.isSessionOpen else { return }
            self.turnFinished(in: tab, outcome: outcome)
        }
        session.userMessagePreamble = { [weak self] in
            self?.takePreamble(forParent: tabID)
        }
        session.recoveryPreamble = { [weak self, weak tab] in
            guard let self, let tab else { return nil }
            return self.takeRecoveryPreamble(for: tab)
        }
        session.onHostMessagesReturned = { [weak self, weak tab] messages, reason in
            guard let self, let tab, tab.isSessionOpen else { return }
            self.hostMessagesReturned(messages, by: tab, reason)
        }
        session.onHostMessagesDiscarded = { [weak self, weak tab] messages in
            guard let self, let tab, tab.isSessionOpen else { return }
            self.hostMessagesDiscarded(messages, by: tab)
        }
        session.onHostMessagesMissedTurn = { [weak self, weak tab] messages in
            guard let self, let tab, tab.isSessionOpen else { return }
            self.hostMessagesMissedTurn(messages, in: tab)
        }
        session.onHostMessagesWritten = { [weak self, weak tab] messages in
            guard let self, let tab else { return }
            self.recordReplies(in: messages, sent: true, toParent: tab)
        }
        session.onHostMessagesParked = { [weak self, weak tab] messages in
            guard let self, let tab else { return }
            self.recordReplies(in: messages, sent: false, toParent: tab)
        }
    }

    func attach(to session: CodexSession, tab: TaskTab) {
        let tabID = tab.id
        let role = PlumeMCPServer.Role(tab: tab, isSubagent: tab.isPlumeSubagent)
        session.childSessionTools = CodexChildSessionTools(
            role: role,
            run: { [weak self] call, approved in
                guard let self, tab.isSessionOpen else { return .failure("This session's tab is closed.") }
                return await self.handle(call, from: tab, forkCut: nil, approved: approved)
            },
            startTerms: { [weak self, weak tab] arguments in
                guard let self, let tab else { return nil }
                return self.terms(startingWith: arguments, from: tab)
            }
        )
        session.agentTools = CodexAgentTools(tab: tab)
        session.userMessagePreamble = { [weak self] in self?.takePreamble(forParent: tabID) }
        session.onAnsweredWithoutTyping = { [weak self] in self?.policies[tabID]?.parentPutToWork() }
        session.onHostMessagesWritten = { [weak self, weak tab] messages in
            guard let self, let tab else { return }
            self.recordReplies(in: messages, sent: true, toParent: tab)
        }
        session.onTurnFinished = { [weak self, weak tab] outcome in
            guard let self, let tab, tab.isSessionOpen else { return }
            self.turnFinished(in: tab, outcome: outcome)
        }
        session.onHostMessagesMissedTurn = { [weak self, weak tab] messages in
            guard let self, let tab, tab.isSessionOpen else { return }
            self.hostMessagesMissedTurn(messages, in: tab)
        }
        session.onHostMessagesReturned = { [weak self, weak tab] messages, reason in
            guard let self, let tab, tab.isSessionOpen else { return }
            self.hostMessagesReturned(messages, by: tab, reason)
            if messages.contains(where: \.isFromParent), let parent = self.parent(of: tab) {
                self.recheckWake(of: parent)
            }
        }
    }

    func attach(to session: AntigravitySession, tab: TaskTab) {
        let tabID = tab.id
        let role = PlumeMCPServer.Role(tab: tab, isSubagent: tab.isPlumeSubagent)
        session.mcpServer = PlumeMCPServer(
            role: { [weak tab] in
                guard let tab else { return .parent }
                return PlumeMCPServer.Role(tab: tab, isSubagent: tab.isPlumeSubagent)
            },
            parentProvider: .antigravity,
            eagerForAntigravity: true,
            callTool: { [weak self] call in
                guard let self, tab.isSessionOpen else { return .failure("This session's tab is closed.") }
                return await self.handle(call, from: tab, forkCut: nil, approved: nil)
            }
        )
        session.childSessionInstructions = ChildSessionFormats.antigravityInstructions(for: role)
        session.userMessagePreamble = { [weak self] in self?.takePreamble(forParent: tabID) }
        session.onHostMessagesWritten = { [weak self, weak tab] messages in
            guard let self, let tab else { return }
            self.recordReplies(in: messages, sent: true, toParent: tab)
        }
        session.onTurnFinished = { [weak self, weak tab] outcome in
            guard let self, let tab, tab.isSessionOpen else { return }
            self.turnFinished(in: tab, outcome: outcome)
        }
        session.onHostMessagesReturned = { [weak self, weak tab] messages, reason in
            guard let self, let tab, tab.isSessionOpen else { return }
            self.hostMessagesReturned(messages, by: tab, reason)
            if messages.contains(where: \.isFromParent), let parent = self.parent(of: tab) {
                self.recheckWake(of: parent)
            }
        }
    }

    func tabForgotten(_ tabID: UUID) {
        for child in PlumeSubagentStore.shared.children(of: tabID) {
            PlumeSubagentStore.shared.forget(child)
        }
        policies.removeValue(forKey: tabID)
        childNames.removeValue(forKey: tabID)
        silentChildren.remove(tabID)
        finishedTurns.removeValue(forKey: tabID)
        quotaAlertsBeingDelivered.removeValue(forKey: tabID)
        wakeChecks.removeValue(forKey: tabID)?()
        ChildSessionProposalActivity.shared.forget(tabID)
        ChildSessionProposalStoreCache.shared.forget(tabID)
        ChildSessionOfferBoard.shared.forget(tabID)
    }

    /// A parent's message still unread in a closing child goes back to the
    /// parent as a held note, and a closing child stops holding the parent's
    /// wakes. Call before the child's session is discarded.
    func childClosing(_ child: TaskTab) {
        guard let parent = parent(of: child) else { return }
        let session = AgentSessionManager.shared.existingSession(for: child.id)
        let unread = (session as? HeadlessSession)?.unreadHostMessages
            ?? (session as? CodexSession)?.unreadHostMessages
            ?? (session as? AntigravitySession)?.unreadHostMessages
            ?? []
        for case .fromParent(let text)? in unread.map(\.origin) {
            let note = ChildSessionFormats.messageRemovedNote(recipient: participant(child), text: text, .closed)
            hold([.init(childID: child.id, text: note, kind: .message, waitingID: UUID())], for: parent)
        }
        // Stopping it hands the same messages back.
        (session as? AntigravitySession)?.onHostMessagesReturned = nil
        recheckWake(of: parent, excluding: child.id)
    }

    /// A chat starting over keeps its tab, so what its agent never read goes
    /// back as it does after a failed send. Call before the session is discarded.
    func chatStartingOver(_ tab: TaskTab) {
        guard let session = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession else { return }
        hostMessagesReturned(session.hostMessagesLostWithChat, by: tab, .undelivered)
        if let parent = parent(of: tab) { recheckWake(of: parent, excluding: tab.id) }
    }

    /// A restart stops the child's old process without finishing its turn,
    /// so nothing else tells the parent the child stopped working. Call once
    /// the resumed session has replaced it.
    func childRestarted(_ child: TaskTab) {
        guard let parent = parent(of: child) else { return }
        recheckWake(of: parent)
    }

    /// Selects the tab of the session a chat row names, opening its task,
    /// which may not be the row's. False when no open window holds it.
    @discardableResult
    func select(sessionID: String) -> Bool {
        guard let (tab, task) = openTab(sessionID: sessionID) else { return false }
        TaskStore.selectTab(tab, in: task)
        Notifier.shared.pendingRoute = Notifier.Route(taskID: task.id, tabID: tab.id)
        return true
    }

    /// The open tab a session id names, in whichever task holds it.
    func openTab(sessionID: String) -> (tab: TaskTab, task: WorkTask)? {
        guard let id = UUID(uuidString: sessionID),
              let task = CLICommandHandler.shared.currentTask(ofTab: id)?.task,
              let tab = task.liveTabs.first(where: { $0.id == id })
        else { return nil }
        return (tab, task)
    }

    nonisolated static func sessionID(of tab: TaskTab) -> String { tab.id.uuidString }

    /// Folders a launch adds for `tab`'s role: a parent with open children
    /// gets their notes folder. A running parent learns the folder from the
    /// `start_session` result instead of restarting.
    static func launchDirectories(for tab: TaskTab) -> [String] {
        guard !TaskStore.openChildren(of: tab).isEmpty || !PlumeSubagentStore.shared.children(of: tab.id).isEmpty else { return [] }
        return [AppPaths.sideSessionNotesDirectory(parentTabID: tab.id).path]
    }

    // MARK: - Tools

    private static func startRefusal(_ request: StartSessionRequest, parent: TaskTab) -> ChildSessionError? {
        guard !parent.isPlumeSubagent else { return .failed("A subagent cannot start sessions of its own.") }
        guard parent.provider.supportsChildSessions else {
            return .failed("\(parent.provider.displayName) sessions cannot start child sessions.")
        }
        guard request.provider.supportsChildSessions else {
            return .invalid("\(request.provider.displayName) is not supported for child sessions.")
        }
        if request.presentation == .tab, parent.effectiveChildSessionDepth >= TaskTab.maximumChildSessionDepth {
            return .failed("This tab has reached the child session depth limit of \(TaskTab.maximumChildSessionDepth). Use presentation: subagent.")
        }
        guard request.context == .fork, !parent.provider.supportsFork else { return nil }
        return .invalid("A \(parent.provider.displayName) parent can start only fresh sessions. Use context: fresh.")
    }

    /// `approved` is what the permission prompt showed when the user allowed
    /// this call from it.
    private func handle(
        _ call: PlumeMCPServer.ToolCall, from tab: TaskTab, forkCut: String?, approved: ChildSessionPermissions.Terms?
    ) async -> PlumeMCPServer.ToolResult {
        let result: Result<String, ChildSessionError>
        switch call.tool {
        case .startSession:
            switch StartSessionCall.parse(call.arguments) {
            case .success(.start(let request)): result = await startSession(request, from: tab, approved: approved)
            case .success(.propose(let request)):
                result = propose(request, from: tab, forkCut: forkCut).map { proposal in
                    ChildSessionFormats.proposed(title: proposal.title, taskID: proposal.id)
                }
            case .success(.offer(let request)):
                if let toolUseID = call.toolUseID {
                    result = await offer(request, from: tab, toolUseID: toolUseID)
                } else {
                    result = .failure(.failed("The call carried no tool use id, so its offer card has nothing to attach to. Start or propose the session instead."))
                }
            case .success(.startProposal(let id, let wakeWhenDone, let settings)):
                result = await startProposal(
                    id, from: tab, wakeWhenDone: wakeWhenDone, settings: settings, byUser: false, approved: approved
                )
            case .failure(let error): result = .failure(error)
            }
        case .sendMessage:
            switch SendMessageRequest.parse(call.arguments) {
            case .success(let request): result = await sendMessage(request, from: tab)
            case .failure(let error): result = .failure(error)
            }
        case .dismissTask:
            guard let id = call.arguments["task_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                result = .failure(.invalid("task_id is required"))
                break
            }
            let reason = call.arguments["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            result = dismissProposal(id, reason: reason.flatMap { $0.isEmpty ? nil : $0 }, from: tab, byUser: false)
        case .closeSession:
            switch CloseSessionRequest.parse(call.arguments) {
            case .success(let request): result = await closeSession(request, from: tab)
            case .failure(let error): result = .failure(error)
            }
        }
        switch result {
        case .success(let text): return .success(text)
        case .failure(let error): return .failure(error.message)
        }
    }

    /// Opens the child's tab and launches it with its brief.
    func startSession(
        _ request: StartSessionRequest, from parent: TaskTab, approved: ChildSessionPermissions.Terms? = nil
    ) async -> Result<String, ChildSessionError> {
        switch await launchChild(request, from: parent, approval: approved.map { .permissionPrompt($0) } ?? .none) {
        case .success(let child): .success(startedText(for: child, request: request, parent: parent))
        case .failure(let error): .failure(error)
        }
    }

    private func startedText(for child: TaskTab, request: StartSessionRequest, parent: TaskTab) -> String {
        let started = ChildSessionFormats.started(
            title: request.title,
            sessionID: Self.sessionID(of: child),
            name: childNames[child.id] ?? WorkspaceProvisioner.slugify(request.title),
            notesFolder: notesDirectory(parent.id).path,
            presentation: request.presentation
        )
        var notes = [started]
        if request.ignoresWorktreeRequest { notes.append(ChildSessionFormats.forkWorktreeIgnored) }
        return notes.joined(separator: " ")
    }

    /// `proposalID` names the proposal this launch starts. It is recorded as
    /// started in the same step that opens the child's tab, so no later
    /// failure or crash can let it start twice. A fork cuts the parent's
    /// conversation at `forkCut`, or relaunches without it if the CLI
    /// refuses it. Without an `approval` that covers it, the user is asked
    /// before a child that may do more than its parent starts
    /// (`ChildSessionPermissions`).
    private func launchChild(
        _ request: StartSessionRequest,
        from parent: TaskTab,
        approval: ChildSessionPermissions.Approval,
        proposalID: String? = nil,
        forkCut: String? = nil,
        continuesAfterCancellation: Bool = false
    ) async -> Result<TaskTab, ChildSessionError> {
        guard parent.transport == .headless else {
            return .failure(.failed("Only a headless session can start a child session."))
        }
        if let refusal = Self.startRefusal(request, parent: parent) { return .failure(refusal) }
        if !request.provider.supportsFork, request.context == .fork {
            return .failure(.invalid(StartSessionRequest.forkRefusalError(for: request.provider)))
        }
        guard parent.task != nil, let context = parent.modelContext else {
            return .failure(.failed("This session's task is gone."))
        }
        let live = LiveSettings(of: parent)
        guard live.permissionMode != .plan else { return .failure(.parentInPlanMode) }
        let parentSessionID = parent.agentSessionID ?? ""
        if request.context == .fork, parentSessionID.isEmpty {
            return .failure(.failed("This conversation has no session id yet, so it cannot be forked."))
        }

        let parentIsOpen = { parent.isLive && parent.task?.isArchived == false }
        let isCancelled = { Task.isCancelled && !continuesAfterCancellation }
        let cancelled = ChildSessionError.failed("The request to start the session was cancelled.")
        /// What the user approved, or what needs no approval.
        var terms = terms(for: request, from: parent)
        switch approval {
        case .permissionPrompt(let shown) where shown.covers(terms): break
        case .card(let shown):
            guard shown.covers(terms) else { return .failure(.failed(ChildSessionFormats.cardOutdated)) }
        case .none, .permissionPrompt:
            if case .permissionPrompt = approval, terms.reason != nil, !canAskToStart(from: parent) {
                return .failure(.failed(ChildSessionFormats.startApprovalOutdated))
            }
            while let reason = terms.reason {
                if let refusal = await askToStart(request, from: parent, because: reason) { return .failure(refusal) }
                guard LiveSettings(of: parent).permissionMode != .plan else { return .failure(.parentInPlanMode) }
                let current = self.terms(for: request, from: parent)
                if terms.covers(current) { break }
                terms = current
            }
        }
        guard parentIsOpen() else { return .failure(.parentClosed) }
        guard !isCancelled() else { return .failure(cancelled) }
        let worktree: ChildSessionWorkspace.Worktree?
        switch await prepareWorktree(request, parent) {
        case .success(let made): worktree = made
        case .failure(let error): return .failure(error)
        }
        // Cutting the worktree took a while: the parent may have closed, or
        // moved to another task, where the child then opens.
        guard parentIsOpen(), !isCancelled(), let task = parent.task else {
            if let worktree { await ChildSessionWorkspace.remove(worktree) }
            return .failure(isCancelled() ? cancelled : .parentClosed)
        }
        let isPlanning = LiveSettings(of: parent).permissionMode == .plan
        guard !isPlanning, terms.covers(self.terms(for: request, from: parent)) else {
            if let worktree { await ChildSessionWorkspace.remove(worktree) }
            if isPlanning { return .failure(.parentInPlanMode) }
            if case .card = approval { return .failure(.failed(ChildSessionFormats.cardOutdated)) }
            return .failure(.failed(ChildSessionFormats.startApprovalOutdated))
        }
        let mode = Self.launchMode(of: request, from: parent)

        let name = request.name ?? WorkspaceProvisioner.slugify(request.title)
        let child = switch request.presentation {
        case .tab: TaskStore.addChildTab(to: task, parent: parent, provider: request.provider, in: context)
        case .subagent: PlumeSubagentStore.shared.add(to: parent, provider: request.provider)
        }
        child.title = request.title
        child.titleSource = .custom
        TitleStore.shared.setTitle(request.title, forTab: child.id, source: .custom)
        childNames[child.id] = name
        if !request.wakeWhenDone { silentChildren.insert(child.id) }
        if let proposalID {
            let recorded = withProposals(of: parent, prunes: false) {
                $0.markStarted(id: proposalID, sessionID: Self.sessionID(of: child), name: name, now: .now)
            }
            if !recorded {
                Log.agent.error("Proposal \(proposalID, privacy: .public) vanished while it started")
            }
        }
        switch request.provider {
        case .claudeCode:
            if parent.provider == .claudeCode {
                TabLaunchChoices(parent).apply(to: child)
                if let model = live.model { child.model = model }
                if let effort = live.effort {
                    child.effort = effort
                    child.isEffortUserChosen = true
                }
            }
            child.transport = .headless
            child.permissionMode = mode
        case .codex:
            child.codexCollaborationMode = .default
            child.permissionModeRaw = AgentPermissionPreset.codexWorkspace.id
        case .antigravity:
            child.transport = .headless
            child.permissionModeRaw = AgentPermissionPreset.antigravityDefault.id
        }
        if let model = request.model {
            child.model = model
            child.isModelUserChosen = true
        }
        if let effort = request.effort {
            child.effort = effort
            child.isEffortUserChosen = true
        }
        ChildSessionWorkspace.apply(worktree, to: child, parent: parent)

        let notes = notesDirectory(parent.id)
        try? FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let inheritedNotes = parent.parentTabID.map { notesDirectory($0).path }
        var directories = parent.additionalDirectories.filter { $0 != inheritedNotes }
        if request.provider == .claudeCode { directories.append(notes.path) }
        child.additionalDirectories = AdditionalDirectories.list(directories, excluding: nil)

        let isFork = request.context == .fork
        let newSessionID = UUID().uuidString.lowercased()
        if isFork {
            child.inheritMove(from: parent, parentSessionID: parentSessionID, forkSessionID: newSessionID)
            child.modelContext?.saveOrLog("a child session's tab")
        }
        // A fork launches where the parent's transcript is, whatever folder
        // the tab records, and the CLI writes the new transcript beside it.
        let launchDirectory = isFork
            ? AgentLauncher.claudeLaunchDirectory(for: parent, resumeSessionID: parentSessionID)
            : TabDirectoryStore.shared.directory(for: child)
        if request.provider == .claudeCode { child.agentSessionID = newSessionID }
        if request.provider == .claudeCode, let directory = launchDirectory {
            child.sessionJSONLPath = resolveTranscriptPath(directory, newSessionID)
        }

        let brief = ChildSessionFormats.firstMessage(
            prompt: request.prompt, background: request.background,
            notesFolder: notes.path
        )
        if request.presentation == .tab {
            let preview = Self.openingPreview(for: request.provider, prompt: request.prompt, brief: brief)
            PendingFirstMessageStore.shared.set(OptimisticFirstMessage(text: preview), forTab: child.id)
        }

        AgentLauncher.launch(
            blocks: [],
            task: task,
            tab: child,
            resumeSessionID: isFork ? parentSessionID : nil,
            fork: isFork ? HeadlessCommand.Fork(newSessionID: newSessionID, cutAfterMessageUUID: forkCut) : nil,
            sessionID: isFork ? nil : newSessionID,
            preflight: preflight
        )
        let session = AgentSessionManager.shared.existingSession(for: child.id)
        guard let session, !session.hasExited else {
            let reason = session.map(Self.launchFailure) ?? "no session was created"
            close(child)
            if let proposalID { withProposals(of: parent, prunes: false) { $0.reopen(id: proposalID) } }
            if let worktree { await ChildSessionWorkspace.remove(worktree) }
            return .failure(.failed("The session could not start: \(reason)"))
        }
        if let worktree { ChildSessionWorkspace.recordOwnership(of: worktree, in: task) }
        let opening = HostMessage(
            display: [UserContentBlock.text(request.prompt)].normalized,
            wire: [UserContentBlock.text(brief)].normalized,
            origin: .fromParent(text: request.prompt)
        )
        if isFork, forkCut != nil, let session = session as? HeadlessSession {
            session.onCutRefused = { [weak self, weak child] in
                guard let self, let child, child.isSessionOpen, let task = child.task ?? self.parent(of: child)?.task else { return false }
                let relaunched = AgentLauncher.relaunchForkWithoutCut(
                    task: task, tab: child, resumeSessionID: parentSessionID, newSessionID: newSessionID,
                    preflight: self.preflight
                ) as? HeadlessSession
                if relaunched == nil || relaunched?.hasExited == true {
                    let reason = relaunched.map(Self.launchFailure) ?? "no session was created"
                    self.turnFinished(in: child, outcome: AgentTurnOutcome(
                        text: reason,
                        isError: true, wasInterrupted: false, isHostDriven: true, isParentDriven: true,
                        exitedMidTurn: true
                    ))
                }
                return true
            }
        }
        HostMessageDelivery.submit([opening], to: session, opensChat: true)
        if request.presentation == .subagent { PlumeSubagentStore.shared.didLaunch(child) }
        return .success(child)
    }

    // MARK: - Approval

    private static func launchMode(of request: StartSessionRequest, from parent: TaskTab) -> PermissionMode {
        ChildSessionPermissions.mode(
            requested: request.permissionMode,
            parent: LiveSettings(of: parent).permissionMode,
            showsBypassPermissions: AppSettings.shared.showsBypassPermissions
        )
    }

    /// What a card for `request` tells the user now, and what a launch now would do.
    func terms(for request: StartSessionRequest, from parent: TaskTab) -> ChildSessionPermissions.Terms {
        let kind = request.presentation == .subagent ? "subagent" : "session"
        return .init(
            child: ChildSessionPermissions.grant(for: request.provider, mode: Self.launchMode(of: request, from: parent)),
            parent: LiveSettings(of: parent).grant,
            childKind: request.provider == parent.provider ? kind : "\(request.provider.displayName) \(kind)"
        )
    }

    /// The terms of a `start_session` call that starts a session now, or nil
    /// when its arguments name none.
    private func terms(
        startingWith arguments: [String: JSONValue], from parent: TaskTab
    ) -> ChildSessionPermissions.Terms? {
        let request = if let id = StartSessionCall.proposalID(arguments) {
            ChildSessionProposalStore(json: parent.childProposalsJSON).proposal(id: id)?.request()
        } else {
            StartSessionRequest.parse(arguments)
        }
        guard case .success(let request)? = request else { return nil }
        return terms(for: request, from: parent)
    }

    private func canAskToStart(from parent: TaskTab) -> Bool {
        AgentSessionManager.shared.existingSession(for: parent.id) is any StartApprovalAsking
    }

    /// Asks in the parent's chat, and waits as long as the call does. Nil
    /// when the user allows the start.
    private func askToStart(
        _ request: StartSessionRequest, from parent: TaskTab, because reason: String
    ) async -> ChildSessionError? {
        guard let session = AgentSessionManager.shared.existingSession(for: parent.id) as? any StartApprovalAsking,
              !session.hasExited
        else { return .failed(ChildSessionFormats.startCannotAsk) }
        let answer = await session.askToStart(PendingPermission(
            id: StartApprovals.mintID(),
            toolName: PlumeMCPTool.startSession.qualifiedName,
            displayName: ChildSessionFormats.startApprovalTitle,
            input: request.arguments,
            description: nil,
            decisionReason: reason,
            toolUseID: nil,
            agentID: nil,
            interactive: nil
        ))
        return switch answer {
        case .allowed: nil
        case .denied(let denial): .failed(ChildSessionFormats.declined(ChildSessionFormats.startDeclined, denial: denial))
        case .withdrawn: .failed(ChildSessionFormats.startWithdrawn)
        }
    }

    /// What a new child tab draws in `PendingFirstMessageStore` until its
    /// first turn lands. Antigravity records `opening.display` (`prompt`) into
    /// its live item store rather than echoing the full wire brief.
    nonisolated static func openingPreview(
        for provider: AgentProviderKind, prompt: String, brief: String
    ) -> String {
        provider == .antigravity ? prompt : brief
    }

    // MARK: - Offers

    /// An id for an offer no CLI call raised, as the control server's.
    nonisolated static func mintOfferID() -> String { "offer_\(UUID().uuidString.lowercased())" }

    typealias ChildLauncher = (StartSessionRequest, TaskTab) async -> Result<TaskTab, ChildSessionError>

    /// Shows a card asking the user whether to start the session or have the
    /// agent do the work itself, and answers the call only once they choose.
    /// The card's click approves the terms it shows, so a start asks nothing more.
    /// A start that fails leaves the card pending with the reason. The task
    /// cancelling, which the CLI's `notifications/cancelled` and the
    /// session's exit cause, withdraws the offer.
    func offer(
        _ request: StartSessionRequest, from parent: TaskTab, toolUseID: String
    ) async -> Result<String, ChildSessionError> {
        if let refusal = raiseOffer(request, from: parent, toolUseID: toolUseID) { return .failure(refusal) }
        return await awaitOffer(request, from: parent, toolUseID: toolUseID)
    }

    /// Puts the card up, or says why it can't go up.
    func raiseOffer(_ request: StartSessionRequest, from parent: TaskTab, toolUseID: String) -> ChildSessionError? {
        guard LiveSettings(of: parent).permissionMode != .plan else { return .parentInPlanMode }
        if let refusal = Self.startRefusal(request, parent: parent) { return refusal }
        if let existing = ChildSessionOfferBoard.shared.offer(toolUseID), existing.result == nil {
            return .failed("An offer for this call is already waiting.")
        }
        ChildSessionOfferBoard.shared.raise(toolUseID, parentTabID: parent.id, request: request)
        return nil
    }

    /// Answers a raised offer once the user has chosen.
    ///
    /// A withdrawal that arrives while the child is launching lets the
    /// launch finish: the card reads started, and the parent, whose call no
    /// longer waits for the result, gets a note saying so. The note rides the
    /// parent's next turn rather than waking it, since the withdrawal usually
    /// means the user just stopped that turn. `launch` stands in for opening
    /// the child's tab in tests.
    func awaitOffer(
        _ request: StartSessionRequest, from parent: TaskTab, toolUseID: String, launch: ChildLauncher? = nil
    ) async -> Result<String, ChildSessionError> {
        let board = ChildSessionOfferBoard.shared
        let withdrawn = { Task.isCancelled || board.isWithdrawn(toolUseID) }
        let withdraw = { () -> Result<String, ChildSessionError> in
            board.settle(toolUseID, .withdrawn, result: ChildSessionFormats.offerWithdrawn)
            return .failure(.failed(ChildSessionFormats.offerWithdrawn))
        }
        while true {
            let action = await withTaskCancellationHandler {
                await board.nextAction(toolUseID)
            } onCancel: {
                Task { @MainActor in board.answer(toolUseID, .withdraw) }
            }
            switch action {
            case .doItHere:
                if withdrawn() { return withdraw() }
                let text = ChildSessionFormats.offerDeclined(title: request.title)
                board.settle(toolUseID, .declined, result: text)
                return .success(text)
            case .withdraw:
                return withdraw()
            case .newSession:
                if withdrawn() { return withdraw() }
                guard parent.isLive else {
                    board.settle(toolUseID, .withdrawn, result: ChildSessionFormats.offerWithdrawn)
                    return .failure(.parentClosed)
                }
                board.setStarting(toolUseID)
                let launched = if let launch {
                    await launch(request, parent)
                } else {
                    await launchChild(
                        request, from: parent, approval: board.offer(toolUseID)?.approved.map { .card($0) } ?? .none,
                        continuesAfterCancellation: true
                    )
                }
                switch launched {
                case .success(let child):
                    let text = startedText(for: child, request: request, parent: parent)
                    let name = childNames[child.id] ?? WorkspaceProvisioner.slugify(request.title)
                    if withdrawn() {
                        let note = ChildSessionFormats.offerStartedNote(title: request.title, child: participant(child))
                        let started = ChildSessionWakePolicy.Note(
                            childID: child.id, text: note, kind: .message, waitingID: UUID(), isRemovable: false
                        )
                        deliver(started, to: parent, wakes: false)
                    }
                    board.settle(toolUseID, .started(sessionID: Self.sessionID(of: child), name: name), result: text)
                    return .success(text)
                case .failure(let error):
                    if withdrawn() { return withdraw() }
                    board.fail(toolUseID, error.message)
                }
            }
        }
    }

    // MARK: - Proposals

    /// Records a card for the user to start, and starts nothing.
    /// `forkCut` is where a fork proposal's conversation stands now.
    func propose(
        _ request: StartSessionRequest, from parent: TaskTab, forkCut: String? = nil, now: Date = .now
    ) -> Result<ChildSessionProposal, ChildSessionError> {
        if let refusal = Self.startRefusal(request, parent: parent) { return .failure(refusal) }
        guard ChildSessionProposalStore(json: parent.childProposalsJSON).isWritable else {
            return .failure(.failed("This session's stored proposals could not be read, so no new one can be recorded."))
        }
        return .success(withProposals(of: parent, now: now) { store in
            var id = ChildSessionProposalStore.makeID()
            while store.proposal(id: id) != nil { id = ChildSessionProposalStore.makeID() }
            let proposal = ChildSessionProposal(id: id, request: request, createdAt: now, forkCut: forkCut)
            store.add(proposal)
            return proposal
        })
    }

    /// Starts a pending proposal with the brief and settings it was proposed
    /// with, refusing repeated `settings` that differ from them. A start the
    /// user made from the card also tells the parent, as a note that wakes it
    /// unless the proposal asked not to be woken, and a refusal shows on the
    /// card. `byUser` is a start from the card, whose click approves the terms
    /// it was `showing`; `approved` is what the permission prompt showed when the
    /// user allowed a start by `proposal_id` from it.
    func startProposal(
        _ id: String,
        from parent: TaskTab,
        wakeWhenDone: Bool? = nil,
        settings: [String: JSONValue] = [:],
        byUser: Bool,
        showing: ChildSessionPermissions.Terms? = nil,
        approved: ChildSessionPermissions.Terms? = nil,
        now: Date = .now
    ) async -> Result<String, ChildSessionError> {
        let activity = ChildSessionProposalActivity.shared
        guard !activity.isStarting(id, in: parent.id) else { return .failure(.proposal(.starting(id))) }
        func refuse(_ error: ChildSessionError) -> Result<String, ChildSessionError> {
            if byUser { activity.fail(id, in: parent.id, Self.cardFailure(error)) }
            return .failure(error)
        }
        let pending = withProposals(of: parent, now: now) { $0.pending(id: id, now: now) }
        let proposal: ChildSessionProposal
        switch pending {
        case .success(let found): proposal = found
        case .failure(let error): return refuse(.proposal(error))
        }
        if let conflict = proposal.conflict(with: settings) { return refuse(conflict) }
        let request: StartSessionRequest
        switch proposal.request(wakeWhenDone: wakeWhenDone) {
        case .success(let parsed): request = parsed
        case .failure(let error): return refuse(error)
        }

        if request.context == .fork, proposal.forkCut == nil {
            Log.agent.info("Proposal \(id, privacy: .public) recorded no fork point; forking the conversation as it is now")
        }
        activity.begin(id, in: parent.id)
        let child: TaskTab
        switch await launchChild(
            request, from: parent, approval: showing.map { .card($0) } ?? approved.map { .permissionPrompt($0) } ?? .none,
            proposalID: id, forkCut: proposal.forkCut, continuesAfterCancellation: byUser
        ) {
        case .success(let launched):
            activity.end(id, in: parent.id, failure: nil)
            child = launched
        case .failure(let error):
            // A closed parent's activity is already forgotten, and has no card to show it.
            let showsOnCard = byUser && parent.isLive && error != .parentClosed
            activity.end(id, in: parent.id, failure: showsOnCard ? Self.cardFailure(error) : nil)
            return .failure(error)
        }

        if byUser {
            let note = ChildSessionFormats.proposalStartedNote(taskID: id, title: proposal.title, child: participant(child))
            let started = ChildSessionWakePolicy.Note(
                childID: child.id, text: note, kind: .message, waitingID: UUID(), isRemovable: false
            )
            deliver(started, to: parent, wakes: request.wakeWhenDone)
        }
        return .success(startedText(for: child, request: request, parent: parent))
    }

    /// Withdraws a pending proposal. The user's own dismissal from the card
    /// tells the parent nothing, as in Desktop.
    func dismissProposal(
        _ id: String, reason: String?, from parent: TaskTab, byUser: Bool, now: Date = .now
    ) -> Result<String, ChildSessionError> {
        guard !ChildSessionProposalActivity.shared.isStarting(id, in: parent.id) else {
            return .failure(.proposal(.starting(id)))
        }
        let dismissed = withProposals(of: parent, now: now) {
            $0.dismiss(id: id, reason: reason, byUser: byUser, now: now)
        }
        switch dismissed {
        case .success(let proposal):
            ChildSessionProposalActivity.shared.clearFailure(of: id, in: parent.id)
            return .success(ChildSessionFormats.proposalDismissed(title: proposal.title, taskID: id))
        case .failure(let error):
            return .failure(.proposal(error))
        }
    }

    /// What a card says when the user's start is refused: the expiry in the
    /// user's terms, anything else as the agent would read it.
    private static func cardFailure(_ error: ChildSessionError) -> ChildSessionProposalActivity.Failure {
        if case .proposal(.expired) = error { return .init(text: "This proposal expired: proposals last 7 days.", state: .expired) }
        return .init(text: error.message, state: .pending)
    }

    /// Runs `body` on the tab's proposals, then prunes them and saves the
    /// context itself. Otherwise only a status change saves it, and a
    /// dismissal changes none, so it would not survive a relaunch.
    @discardableResult
    func withProposals<T>(
        of tab: TaskTab, now: Date = .now, prunes: Bool = true, _ body: (inout ChildSessionProposalStore) -> T
    ) -> T {
        var store = ChildSessionProposalStore(json: tab.childProposalsJSON)
        let result = body(&store)
        if prunes { store.prune(now: now) }
        let json = store.json
        if tab.childProposalsJSON != json {
            tab.childProposalsJSON = json
            do {
                try tab.modelContext?.save()
            } catch {
                Log.agent.error("Could not save child session proposals: \(error.localizedDescription, privacy: .public)")
            }
        }
        return result
    }

    /// The tab's proposals as they read at `now`, without saving anything.
    func proposals(of tab: TaskTab, now: Date = .now) -> ChildSessionProposalStore {
        var store = ChildSessionProposalStore(json: tab.childProposalsJSON)
        store.prune(now: now)
        return store
    }

    private static func launchFailure(of session: any AgentSession) -> String {
        if let failure = session.startFailure {
            return [failure.title, failure.detail].compactMap { $0 }.joined(separator: ": ")
        }
        return session.lastError ?? "The agent exited at launch."
    }

    /// `send_now` to a working child goes into its running turn as the
    /// user's Send Now does: a Claude Code child sends its whole queue with
    /// it, and a Codex child takes it as a steer.
    private func sendMessage(_ request: SendMessageRequest, from sender: TaskTab) async -> Result<String, ChildSessionError> {
        let (to, message) = (request.to, request.message)
        guard sender.task != nil || sender.isPlumeSubagent else { return .failure(.failed("This session's task is gone.")) }

        if sender.isChildSession, to == "parent" || to.caseInsensitiveCompare(sender.parentTabIDRaw) == .orderedSame {
            guard let parent = parent(of: sender) else {
                return .failure(.failed("The session that started this one is closed, so nothing can reach it."))
            }
            let text = ChildSessionFormats.messageFromChildNote(child: participant(sender), text: message)
            let note = ChildSessionWakePolicy.Note(childID: sender.id, text: text, kind: .message, waitingID: UUID())
            let delivery = deliver(note, to: parent, wakes: true)
            return .success(ChildSessionFormats.delivered(to: TitleStore.shared.chipTitle(for: parent), delivery))
        }
        guard let id = UUID(uuidString: to), let target = PlumeSubagentStore.shared.child(id: id) ?? TaskStore.openTab(id, in: sender.modelContext) else {
            return .failure(.unknownSession(to))
        }
        guard target.parentTabID == sender.id else { return .failure(.notRelated(to)) }
        let note = ChildSessionFormats.messageFromParentNote(parent: participant(sender), text: message)
        let origin = HostMessageOrigin.fromParent(text: message)
        let working = HostMessageDelivery.isWorking(target)
        var sentNow = false
        if working, request.sendNow, let codex = AgentSessionManager.shared.existingSession(for: target.id) as? CodexSession {
            sentNow = await codex.steer(HostMessage(display: [.text(message)], wire: [.text(note)], origin: origin))
            if sentNow { policies[target.id]?.parentPutToWork() }
            guard sentNow || target.isSessionOpen else { return .failure(.unknownSession(to)) }
        }
        if !sentNow {
            guard let targetTask = target.task ?? sender.task,
                  submit(note, display: message, origin: origin, toChild: target, in: targetTask)
            else {
                return .failure(.failed("Session \(to) could not be reached."))
            }
            if working, request.sendNow {
                if let headless = AgentSessionManager.shared.existingSession(for: target.id) as? HeadlessSession {
                    headless.sendNow(appending: [])
                    sentNow = headless.queue.isEmpty
                } else if let antigravity = AgentSessionManager.shared.existingSession(for: target.id) as? AntigravitySession {
                    antigravity.sendNow(appending: [])
                    sentNow = antigravity.queue.isEmpty
                }
            }
        }
        let delivery = SendMessageRequest.delivery(working: working, sendNow: request.sendNow, sentNow: sentNow)
        return .success(ChildSessionFormats.delivered(to: TitleStore.shared.chipTitle(for: target), delivery))
    }

    // MARK: - Closing a child

    /// How long a forced close waits for the interrupted turn to end.
    static let closeInterruptTimeout: Duration = .seconds(15)

    /// Closes a child's tab through `TaskStore.closeTab`, as its close button
    /// does. A child in the middle of a turn is refused, or with `force`
    /// interrupted first. Its worktree and branch are left alone.
    func closeSession(
        _ request: CloseSessionRequest, from sender: TaskTab, timeout: Duration = closeInterruptTimeout
    ) async -> Result<String, ChildSessionError> {
        guard !sender.isPlumeSubagent else { return .failure(.failed("This session cannot close sessions.")) }
        guard let id = UUID(uuidString: request.sessionID), let target = PlumeSubagentStore.shared.child(id: id) ?? TaskStore.openTab(id, in: sender.modelContext) else {
            return .failure(.unknownSession(request.sessionID))
        }
        guard target.parentTabID == sender.id else { return .failure(.notRelated(request.sessionID)) }
        let title = TitleStore.shared.chipTitle(for: target)
        if HostMessageDelivery.isWorking(target) {
            guard request.force else { return .failure(.failed(ChildSessionFormats.closeRefusedWhileWorking(title: title))) }
            guard await interruptTurn(of: target, timeout: timeout) else {
                return .failure(.failed(ChildSessionFormats.closeTimedOut(title: title, after: timeout)))
            }
        }
        guard target.isSessionOpen else { return .failure(.unknownSession(request.sessionID)) }
        let worktree = target.workspace.kind == .worktree ? target.workspace.directory : nil
        close(target)
        return .success(ChildSessionFormats.closed(title: title, worktree: worktree))
    }

    private func close(_ child: TaskTab) {
        if child.isPlumeSubagent {
            childClosing(child)
            PlumeSubagentStore.shared.forget(child)
        } else if let context = child.modelContext {
            TaskStore.closeTab(child, in: context)
        }
    }

    /// Interrupts `tab`'s running turn and waits for it to end. A Codex
    /// child whose brief is still waiting has no turn to interrupt.
    private func interruptTurn(of tab: TaskTab, timeout: Duration) async -> Bool {
        guard let session = AgentSessionManager.shared.existingSession(for: tab.id) else { return true }
        let finishedBefore = finishedTurns[tab.id, default: 0]
        session.interrupt()
        let deadline = ContinuousClock.now + timeout
        while session.isWorking, !session.hasExited, tab.isSessionOpen, finishedTurns[tab.id, default: 0] == finishedBefore {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    // MARK: - Notes

    private func turnFinished(in tab: TaskTab, outcome: AgentTurnOutcome) {
        finishedTurns[tab.id, default: 0] += 1
        // A turn cannot end while a call waits, so the CLI has dropped any
        // offer still pending in it.
        ChildSessionOfferBoard.shared.withdrawAll(inTab: tab.id)
        if let parent = parent(of: tab) {
            // Only a turn the parent started reports back, not one the user
            // or the child's own children drove. Either way this child has
            // stopped working, which may free notes from its siblings.
            if outcome.isParentDriven {
                let note = ChildSessionFormats.turnFinishedNote(
                    child: participant(tab), text: ChildSessionFormats.reportText(of: outcome)
                )
                let wakes = !outcome.wasInterrupted && !silentChildren.contains(tab.id)
                deliver(.init(childID: tab.id, text: note, replyID: outcome.replyID, waitingID: UUID()), to: parent, wakes: wakes)
            } else {
                recheckWake(of: parent)
            }
        }
        // A queued message from the user or the parent already answered the interrupt.
        let interrupted = outcome.wasInterrupted && !outcome.askedTurnFollows
        guard policies[tab.id] != nil || (interrupted && !tab.isPlumeSubagent) else { return }
        var policy = policies[tab.id] ?? ChildSessionWakePolicy()
        let due = policy.parentTurnFinished(interrupted: interrupted, activity(of: tab))
        policies[tab.id] = policy
        settle(tab, due)
    }

    /// Delivers `note` to any headless tab, its parent or not: at once when
    /// the tab is idle, else when `ChildSessionWakePolicy` lets it go.
    @discardableResult
    func deliver(_ note: ChildSessionWakePolicy.Note, to tab: TaskTab, wakes: Bool) -> ChildSessionFormats.Delivery {
        var policy = policies[tab.id] ?? ChildSessionWakePolicy()
        let due = policy.noteArrived(note, wakes: wakes, activity(of: tab))
        policies[tab.id] = policy
        settle(tab, due)
        guard let waiting = policies[tab.id] else { return .sent }
        if waiting.waitsForTurnEnd(note), awaitsPlanAnswer(tab) {
            return .heldForUser
        }
        if waiting.waitsForTurnEnd(note) {
            return HostMessageDelivery.isWorking(tab) ? .queued : .wakingShortly
        }
        return waiting.waitsForUser(note) ? .heldForUser : .sent
    }

    /// Drops the quota alerts the tab hasn't read. See
    /// `ChildSessionWakePolicy.withdrawQuotaAlerts`.
    func withdrawQuotaAlerts(from tabID: UUID, on windows: Set<String>?) {
        policies[tabID]?.withdrawQuotaAlerts(on: windows)
        quotaAlertsBeingDelivered[tabID]?.removeAll { $0.note.isQuotaAlert(on: windows) }
        rewriteUnreadHostMessages(for: tabID) { $0.withoutQuotaAlerts(on: windows) }
    }

    /// Keeps the unread quota alerts on any of `windows` from waking the
    /// tab, whose provider would refuse the turn.
    func holdQuotaAlerts(for tabID: UUID, on windows: Set<String>) {
        policies[tabID]?.holdQuotaAlerts(onAnyOf: windows)
        for index in quotaAlertsBeingDelivered[tabID]?.indices ?? 0..<0
        where quotaAlertsBeingDelivered[tabID]?[index].note.isQuotaAlert(onAnyOf: windows) == true {
            quotaAlertsBeingDelivered[tabID]?[index].isQuiet = true
        }
        rewriteUnreadHostMessages(for: tabID) { $0.holdingQuotaAlerts(onAnyOf: windows) }
    }

    /// Drops messages the user removed, wherever they still wait, and tells
    /// the agents that sent them.
    func removeWaitingMessages(_ ids: Set<UUID>, from tab: TaskTab) {
        guard !ids.isEmpty else { return }
        var removed = policies[tab.id]?.removeWaiting(ids) ?? []
        // The session reports these once the CLI has let them go.
        let withCLI = (AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession)?
            .deliveringMessages.flatMap(\.turn.hosts).flatMap(\.notes).compactMap(\.waitingID) ?? []
        rewriteUnreadHostMessages(for: tab.id) { message in
            message.without { note in
                guard note.isRemoved(by: ids) else { return false }
                if let id = note.waitingID, !withCLI.contains(id) { removed.append(note) }
                return true
            }
        }
        tellSenders(of: removed, removedFrom: tab)
    }

    /// Removes a queued message for the user, with every note in it that can
    /// be removed.
    func removeQueuedMessage(at index: Int, from session: any AgentSession) {
        tabRemovingForUser = session.tabID
        defer { tabRemovingForUser = nil }
        session.removeQueuedMessage(at: index)
    }

    private func rewriteUnreadHostMessages(for tabID: UUID, _ rewrite: (HostMessage) -> HostMessage?) {
        let session = AgentSessionManager.shared.existingSession(for: tabID)
        if let session = session as? HeadlessSession {
            session.rewriteUnreadHostMessages(rewrite)
        } else if let session = session as? CodexSession {
            session.rewriteUnreadHostMessages(rewrite)
        } else if let session = session as? AntigravitySession {
            session.rewriteUnreadHostMessages(rewrite)
        }
    }

    /// Codex ends the turn that proposes a plan. The other providers hold
    /// theirs open until the user answers.
    func awaitsPlanAnswer(_ tab: TaskTab) -> Bool {
        let codex = AgentSessionManager.shared.existingSession(for: tab.id) as? CodexSession
        return codex?.planProposal != nil && !HostMessageDelivery.isWorking(tab)
    }

    /// Whether the user stopped `tab`, and nothing has put it back to work.
    func isInterrupted(_ tab: TaskTab) -> Bool { policies[tab.id]?.isInterrupted == true }

    private func recheckWake(of parent: TaskTab, excluding childID: UUID? = nil) {
        guard var policy = policies[parent.id] else { return }
        let due = policy.childrenChanged(activity(of: parent, excluding: childID))
        policies[parent.id] = policy
        settle(parent, due, excluding: childID)
    }

    /// Delivers `due`, and while notes still wait on a working child,
    /// schedules the check for when a waking message's debounce ends or that
    /// child reaches the limit, whichever comes first.
    private func settle(_ parent: TaskTab, _ due: [ChildSessionWakePolicy.Note]?, excluding childID: UUID? = nil) {
        if let due { wake(parent, with: due, excluding: childID) }
        wakeChecks.removeValue(forKey: parent.id)?()
        let now = self.now()
        guard let policy = policies[parent.id], policy.hasWakingNotes else { return }
        let limit = workingChildren(of: parent).compactMap({ $0.workingSince })
            .filter({ ChildSessionWakePolicy.holdsWakes(workingSince: $0, now: now) }).min()?
            .addingTimeInterval(ChildSessionWakePolicy.workingLimit)
        // A passed debounce that still could not wake waits on the parent's
        // turn end or the user's message, which settle again themselves.
        let debounce = policy.messageWakeDeadline.flatMap { $0 > now ? $0 : nil }
        guard let deadline = [limit, debounce].compactMap({ $0 }).min() else { return }
        let parentID = parent.id
        wakeChecks[parentID] = scheduleCheck(deadline) { [weak self, weak parent] in
            guard let self, let parent, parent.isSessionOpen else { return }
            self.wakeChecks[parentID] = nil
            self.recheckWake(of: parent)
        }
    }

    private func activity(of parent: TaskTab, excluding childID: UUID? = nil) -> ChildSessionWakePolicy.Activity {
        let now = self.now()
        let working = workingChildren(of: parent).filter { session in
            session.tabID != childID && ChildSessionWakePolicy.holdsWakes(workingSince: session.workingSince, now: now)
        }
        return .init(
            parentIsWorking: HostMessageDelivery.isWorking(parent), childIsWorking: !working.isEmpty,
            parentAwaitsPlanAnswer: awaitsPlanAnswer(parent), parentIsLimited: RecipientAccess(of: parent) == .limited, now: now
        )
    }

    /// The running sessions of `parent`'s open children that are mid-turn.
    private func workingChildren(of parent: TaskTab) -> [(tabID: UUID, workingSince: Date?)] {
        let children = TaskStore.openChildren(of: parent) + PlumeSubagentStore.shared.children(of: parent.id)
        return children.compactMap { tab in
            guard let session = AgentSessionManager.shared.existingSession(for: tab.id), !session.hasExited else { return nil }
            if let headless = session as? HeadlessSession, headless.isWorking {
                return (tab.id, headless.workingSince)
            }
            if let codex = session as? CodexSession, codex.isWorking || codex.hasPendingParentBrief {
                return (tab.id, codex.workingSince)
            }
            if let antigravity = session as? AntigravitySession, antigravity.isWorking || antigravity.hasPendingParentBrief {
                return (tab.id, antigravity.workingSince)
            }
            return nil
        }
    }

    /// A wake that cannot reach the parent leaves its notes held, for the
    /// user's next message to carry.
    private func wake(_ parent: TaskTab, with notes: [ChildSessionWakePolicy.Note], excluding childID: UUID? = nil) {
        guard !notes.isEmpty else { return }
        let stillWorking = workingChildren(of: parent).contains { $0.tabID != childID }
        let message = HostMessage(notes: notes, sessionsStillWorking: stillWorking)
        if let task = parent.task ?? self.parent(of: parent)?.task,
           HostMessageDelivery.submit([message], to: parent, in: task) {
            return
        }
        Log.agent.error("Could not deliver notes to tab \(parent.id, privacy: .public)")
        hold(notes, for: parent)
    }

    /// Submits the parent's message with whatever other agents left for the
    /// child's next turn in front, since no message of the user's may follow.
    private func submit(
        _ text: String, display: String, origin: HostMessageOrigin, toChild child: TaskTab, in task: WorkTask
    ) -> Bool {
        let wasInterrupted = policies[child.id]?.isInterrupted == true
        policies[child.id]?.parentPutToWork()
        let waiting = policies[child.id]?.takeHeldFromOutside(parentIsLimited: RecipientAccess(of: child) == .limited) ?? []
        let carried = waiting.isEmpty ? nil : HostMessage(notes: waiting)
        let message = HostMessage(display: [.text(display)], wire: [.text(text)], origin: origin)
        if HostMessageDelivery.submit([carried, message].compactMap(\.self), to: child, in: task) {
            return true
        }
        if !waiting.isEmpty { hold(waiting, for: child) }
        if wasInterrupted { policies[child.id]?.parentCouldNotReach() }
        return false
    }

    private func hold(_ notes: [ChildSessionWakePolicy.Note], for parent: TaskTab) {
        var policy = policies[parent.id] ?? ChildSessionWakePolicy()
        policy.deliveryFailed(notes)
        policies[parent.id] = policy
    }

    /// Notes the user took off the parent's queue are held for its next
    /// turn, whoever starts it. Notes that rode a message the user withdrew
    /// go back as they were, so a waking one still wakes the parent. Those
    /// Claude Code never took are held, since a wake could relaunch a CLI
    /// that is still exiting. A parent's message goes back to the parent as a held note that gives
    /// `reason`.
    private func hostMessagesReturned(_ messages: [HostMessage], by tab: TaskTab, _ reason: HostMessageReturn) {
        guard tabRemovingForUser != tab.id else { return hostMessagesDiscarded(messages, by: tab) }
        recordReplies(in: messages, sent: false, toParent: tab)
        for message in messages {
            switch message.origin {
            case .notes(let notes), .outsideNotes(let notes, _):
                hold(notes, for: tab)
            case .preamble(let taken) where reason == .undelivered && tab.provider == .claudeCode:
                hold(taken.all, for: tab)
            case .preamble(let taken):
                putBack(taken, for: tab)
            case .fromParent(let text):
                guard let parent = parent(of: tab) else { continue }
                let removal: ChildSessionFormats.Removal = switch reason {
                case .withdrawnByUser: .removed
                case .undelivered: .undelivered
                }
                let note = ChildSessionFormats.messageRemovedNote(recipient: participant(tab), text: text, removal)
                hold([.init(childID: tab.id, text: note, kind: .message, waitingID: UUID())], for: parent)
            case nil:
                break
            }
        }
    }

    /// Notes the user removed before `tab`'s agent read them are gone, but for
    /// one that can't be removed, which waits for the next turn. The agents
    /// that sent them are told.
    private func hostMessagesDiscarded(_ messages: [HostMessage], by tab: TaskTab) {
        recordReplies(in: messages, sent: false, toParent: tab)
        for message in messages {
            switch message.origin {
            case .notes(let notes), .outsideNotes(let notes, _):
                let kept = notes.filter { !$0.isRemovable }
                if !kept.isEmpty { hold(kept, for: tab) }
                tellSenders(of: notes.filter(\.isRemovable), removedFrom: tab)
            case .preamble(let taken):
                putBack(taken, for: tab)
            case .fromParent(let text):
                if let parent = parent(of: tab) { tell(parent, of: text, removedFrom: tab, isQuiet: false) }
            case nil:
                break
            }
        }
    }

    /// Tells each agent that sent one of `notes` that `tab`'s agent never read
    /// it. A turn report, an alert or Plume's own text has no one to tell.
    private func tellSenders(of notes: [ChildSessionWakePolicy.Note], removedFrom tab: TaskTab) {
        for note in notes {
            guard let (sender, text) = senderToTell(of: note, in: tab) else { continue }
            tell(sender, of: text, removedFrom: tab, isQuiet: note.isQuiet)
        }
    }

    private func senderToTell(of note: ChildSessionWakePolicy.Note, in tab: TaskTab) -> (sender: TaskTab, text: String)? {
        let context = tab.modelContext ?? parent(of: tab)?.modelContext
        guard note.isRemovable, let senderID = note.childID,
              let event = ChildSessionFormats.events(inNotes: note.text).first, event.kind == .message,
              let sender = PlumeSubagentStore.shared.child(id: senderID) ?? TaskStore.openTab(senderID, in: context),
              AgentMessaging.Obstacle(of: sender) == nil
        else { return nil }
        return (sender, event.text)
    }

    /// Whether removing a message that waits in Plume tells the agent that sent it.
    func removalTellsSender(ofWaiting id: UUID, in tab: TaskTab) -> Bool {
        guard let policy = policies[tab.id],
              let note = (policy.held + policy.waking).first(where: { $0.waitingID == id })
        else { return false }
        return senderToTell(of: note, in: tab) != nil
    }

    /// Whether removing a message from the session's queue tells an agent
    /// that sent part of it.
    func removalTellsSender(ofQueuedAt index: Int, in tab: TaskTab) -> Bool {
        let queue = switch AgentSessionManager.shared.existingSession(for: tab.id) {
        case let session as HeadlessSession: session.queue
        case let session as CodexSession: session.queue
        case let session as AntigravitySession: session.queue
        default: [QueuedMessage]()
        }
        guard queue.indices.contains(index) else { return false }
        return queue[index].parts.hosts.contains { message in
            switch message.origin {
            case .notes(let notes), .outsideNotes(let notes, _): notes.contains { senderToTell(of: $0, in: tab) != nil }
            case .fromParent: parent(of: tab).map { AgentMessaging.Obstacle(of: $0) == nil } ?? false
            case .preamble, nil: false
            }
        }
    }

    private func tell(_ sender: TaskTab, of text: String, removedFrom tab: TaskTab, isQuiet: Bool) {
        guard AgentMessaging.Obstacle(of: sender) == nil else { return }
        let notice = ChildSessionWakePolicy.Note(
            childID: nil, text: ChildSessionFormats.messageRemovedNote(recipient: participant(tab), text: text),
            kind: .fromOutside, waitingID: UUID(), isRemovalNotice: true
        )
        let isInterrupted = StatusEngine.shared.ownStatus(forTab: sender.id) == .interrupted
        deliver(notice, to: sender, wakes: !isQuiet && !isInterrupted)
    }

    /// Notes `tab`'s turn ended without taking wait again as they were, so a
    /// waking one wakes the tab once that turn has reported.
    private func hostMessagesMissedTurn(_ messages: [HostMessage], in tab: TaskTab) {
        for message in messages {
            guard case .outsideNotes(let notes, let wakes) = message.origin else {
                hostMessagesReturned([message], by: tab, .undelivered)
                continue
            }
            putBack(wakes ? .init(waking: notes) : .init(held: notes), for: tab)
        }
    }

    private func putBack(_ taken: ChildSessionWakePolicy.Taken, for tab: TaskTab) {
        var policy = policies[tab.id] ?? ChildSessionWakePolicy()
        let due = policy.notesPutBack(taken, activity(of: tab))
        policies[tab.id] = policy
        settle(tab, due)
    }

    private func takePreamble(forParent tabID: UUID) -> HostMessage? {
        guard let taken = policies[tabID]?.userWillSend(), !taken.all.isEmpty else { return nil }
        return HostMessage(preamble: taken)
    }

    private func takeRecoveryPreamble(for tab: TaskTab) -> HostMessage? {
        guard let taken = policies[tab.id]?.plumeWillSend(parentIsLimited: RecipientAccess(of: tab) == .limited),
              !taken.all.isEmpty
        else { return nil }
        return HostMessage(preamble: taken)
    }

    /// Tags the replies `messages` quote as sent once they are written to the parent's CLI, and untags them
    /// when they go back to waiting. A held report that a newer one replaces is never written, so it stays
    /// untagged.
    private func recordReplies(in messages: [HostMessage], sent: Bool, toParent parent: TaskTab) {
        let notes = messages.flatMap { message -> [ChildSessionWakePolicy.Note] in
            switch message.origin {
            case .notes(let notes): notes
            case .preamble(let taken): taken.all
            case .outsideNotes, .fromParent, nil: []
            }
        }
        var changed = false
        for note in notes {
            // The child's tab may be closed or its task archived by the time
            // the report is written, and it still keeps the tag.
            guard let replyID = note.replyID, let childID = note.childID,
                  let child = try? parent.modelContext?.fetch(
                      FetchDescriptor<TaskTab>(predicate: #Predicate { $0.id == childID })
                  ).first
            else { continue }
            var replies = RepliesSentToParent(raw: child.repliesSentToParentRaw)
            if sent { replies.insert(replyID) } else { replies.remove(replyID) }
            guard child.repliesSentToParentRaw != replies.raw else { continue }
            child.repliesSentToParentRaw = replies.raw
            changed = true
        }
        guard changed else { return }
        do {
            try parent.modelContext?.save()
        } catch {
            Log.agent.error("Could not save a child's replies sent to its parent: \(error.localizedDescription, privacy: .public)")
        }
    }

    nonisolated static func joined(_ notes: [ChildSessionWakePolicy.Note]) -> String {
        notes.map(\.text).joined(separator: "\n\n")
    }

    /// The open tab that started `tab`, in any task.
    func parent(of tab: TaskTab) -> TaskTab? {
        PlumeSubagentStore.shared.parent(of: tab) ?? TaskStore.openParent(of: tab)
    }

    /// What the parent's session runs on now, or what its tab records when
    /// no session is running. The mode is the one the CLI confirmed, as the
    /// permission gate reads it, and a mode Plume does not recognize counts
    /// as manual.
    private struct LiveSettings {
        /// A Codex parent has none of its own, so this is the one its Claude
        /// Code children inherit.
        let permissionMode: PermissionMode
        /// What the session itself does without asking.
        let grant: ChildSessionPermissions.Grant
        let model: AgentModel?
        let effort: AgentEffort?

        init(of tab: TaskTab) {
            switch tab.provider {
            case .claudeCode:
                let session = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession
                let running = session.flatMap { $0.hasExited ? nil : $0 }
                permissionMode = running.map { $0.confirmedPermissionMode.known ?? .manual } ?? AgentLauncher.launchPermissionMode(of: tab)
                grant = .init(permissionMode)
                model = running?.model ?? tab.model
                effort = running?.effort ?? (tab.isEffortUserChosen ? tab.effort : nil)
            case .codex:
                let session = AgentSessionManager.shared.existingSession(for: tab.id) as? CodexSession
                let collaboration = session.flatMap { $0.hasExited ? nil : $0.childSessionCollaborationMode }
                    ?? tab.codexCollaborationMode
                permissionMode = collaboration == .plan ? .plan : .manual
                grant = collaboration == .plan ? .init(.plan) : .init(strictestOf: Self.codexSettings(of: session, tab))
                model = nil
                effort = nil
            case .antigravity:
                let session = AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession
                let running = session.flatMap { $0.hasExited ? nil : $0 }
                let recordedModeID = AgentLauncher.resolvedAntigravityModeID(
                    tabModeRaw: tab.permissionModeRaw,
                    resumeSessionID: tab.agentSessionID,
                    isChildSession: tab.isChildSession,
                    appDefault: AppSettings.shared.defaultAntigravityModePreset
                )
                permissionMode = if let running {
                    // The stricter of the two, since the agent may still work in either.
                    [running.permissionMode, running.confirmedPermissionMode].map { $0 ?? .manual }
                        .min { AgentAccess($0) < AgentAccess($1) } ?? .manual
                } else {
                    recordedModeID.flatMap(AntigravitySession.permissionMode(forModeID:)) ?? .manual
                }
                grant = .init(antigravity: permissionMode)
                model = running?.model ?? tab.model
                effort = running?.effort ?? tab.effort
            }
        }

        private static func codexSettings(of session: CodexSession?, _ tab: TaskTab) -> [CodexAgentTools.CallerSettings?] {
            if let session, !session.hasExited { return session.settingsInUse }
            return [.init(profile: tab.permissionModeRaw ?? AgentLauncher.defaultCodexProfile(of: tab).id)]
        }
    }

    private func participant(_ tab: TaskTab) -> ChildSessionFormats.Participant {
        ChildSessionFormats.Participant(
            sessionID: Self.sessionID(of: tab),
            title: TitleStore.shared.chipTitle(for: tab),
            name: childNames[tab.id]
        )
    }

    #if DEBUG
    /// Reports a turn as if `child` had just finished one, for the control
    /// server.
    func simulateTurnFinished(in child: TaskTab, text: String, wakes: Bool, replyID: String? = nil) {
        turnFinished(in: child, outcome: AgentTurnOutcome(
            text: text, isError: false, wasInterrupted: !wakes, isHostDriven: true, isParentDriven: true, replyID: replyID
        ))
    }

    /// Takes the notes the user's next message in `parent` would carry in
    /// front, as if that message reached its CLI, for the control server.
    /// Returns their text, or nil.
    func simulateUserMessage(in parent: TaskTab) -> String? {
        guard let preamble = takePreamble(forParent: parent.id) else { return nil }
        recordReplies(in: [preamble], sent: true, toParent: parent)
        return preamble.wire.plainText
    }

    /// The note a finished turn of `child` leaves its parent.
    func simulatedReport(_ text: String, from child: TaskTab) -> ChildSessionWakePolicy.Note {
        .init(
            childID: child.id, text: ChildSessionFormats.turnFinishedNote(child: participant(child), text: text),
            waitingID: UUID()
        )
    }

    /// The note that the user started `child` from its parent's proposal.
    func simulatedStart(of child: TaskTab) -> ChildSessionWakePolicy.Note {
        let title = TitleStore.shared.chipTitle(for: child)
        let text = ChildSessionFormats.proposalStartedNote(taskID: "task_00000000", title: title, child: participant(child))
        return .init(childID: child.id, text: text, kind: .message, waitingID: UUID(), isRemovable: false)
    }

    /// Leaves `note` waiting as if `tab` were working, until its next turn
    /// ends or its user sends a message, for the control server.
    func simulateWaiting(_ note: ChildSessionWakePolicy.Note, for tab: TaskTab, isQuiet: Bool) {
        var policy = policies[tab.id] ?? ChildSessionWakePolicy()
        _ = policy.noteArrived(note, wakes: !isQuiet, .init(parentIsWorking: true))
        policies[tab.id] = policy
    }

    /// Sends `request` from `parent` as if its agent had called
    /// `send_message`, for the control server. Returns the call's result.
    func simulateMessage(_ request: SendMessageRequest, from parent: TaskTab) async -> Result<String, ChildSessionError> {
        await sendMessage(request, from: parent)
    }

    /// Sends `text` to `child`'s parent as if the child had called
    /// `send_message`, for the control server. Returns the call's result.
    func simulateMessageToParent(from child: TaskTab, text: String) async -> Result<String, ChildSessionError> {
        await sendMessage(SendMessageRequest(to: "parent", message: text, sendNow: false), from: child)
    }
    #endif
}

/// Where a child session works.
nonisolated enum ChildSessionWorkspace {
    struct Worktree: Equatable {
        let path: String
        let repository: String
        let branch: String
        /// The folder the child works in: the same subfolder of the worktree
        /// that the parent works in, when the worktree has it.
        var workingDirectory: String

        init(path: String, repository: String, branch: String, workingDirectory: String? = nil) {
            self.path = path
            self.repository = repository
            self.branch = branch
            self.workingDirectory = workingDirectory ?? path
        }
    }

    /// An unspecified choice follows the parent: a worktree when it works in one.
    static func usesWorktree(requested: Bool?, parentIsWorktree: Bool) -> Bool {
        requested ?? parentIsWorktree
    }

    /// Puts `child` in its worktree, or in the parent's folder.
    @MainActor
    static func apply(_ worktree: Worktree?, to child: TaskTab, parent: TaskTab) {
        guard let worktree else {
            child.workspace = TabDirectoryStore.shared.currentWorkspace(of: parent)
            return
        }
        child.workspace = TabWorkspace(
            kind: .worktree, directory: worktree.workingDirectory, repoPath: worktree.repository, branchName: worktree.branch
        )
    }

    /// Once the child has launched, so a failed start leaves the task owning
    /// nothing.
    @MainActor
    static func recordOwnership(of worktree: Worktree, in task: WorkTask) {
        task.recordOwnedWorktree(OwnedWorktree(path: worktree.path, repoPath: worktree.repository, branch: worktree.branch))
    }

    /// Removes a worktree this call cut, with its branch, which nothing else
    /// has used yet.
    static func remove(_ worktree: Worktree) async {
        do {
            try await GitService.shared.removeWorktree(
                repository: worktree.repository, path: worktree.path, branch: worktree.branch, deleteBranch: true
            )
        } catch {
            Log.agent.error("Could not remove the child session's worktree \(worktree.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// `directory` relative to `checkoutRoot`, or nil when it is the root or
    /// lies outside it.
    static func subfolder(of directory: String, in checkoutRoot: String) -> String? {
        let root = (checkoutRoot as NSString).standardizingPath
        let path = (directory as NSString).standardizingPath
        guard path.hasPrefix(root + "/") else { return nil }
        return String(path.dropFirst(root.count + 1))
    }

    /// The child's own worktree, cut from the parent's HEAD, or nil when it
    /// shares the parent's folder, as a fork always does.
    @MainActor
    static func worktree(for request: StartSessionRequest, parent: TaskTab) async -> Result<Worktree?, ChildSessionError> {
        guard request.context == .fresh, request.presentation == .tab || request.useWorktree == true else { return .success(nil) }
        guard let directory = TabDirectoryStore.shared.directory(for: parent) else {
            return request.useWorktree == true ? .failure(.failed("This session has no folder to cut a worktree from.")) : .success(nil)
        }
        let facts = await GitService.shared.checkoutFacts(containing: directory)
        guard usesWorktree(requested: request.useWorktree, parentIsWorktree: facts?.isWorktree ?? false) else {
            return .success(nil)
        }
        guard let facts else { return .failure(.failed("\(directory) is not in a git repository, so it has no worktree to cut.")) }
        // One `rev-parse` of the live folder names both the repository and
        // the checkout whose HEAD the worktree starts from.
        let repository = facts.repositoryDirectory
        let prefix = await GitService.shared.configuredBranchPrefix(
            in: repository, configuration: AppSettings.shared.projectsConfiguration
        ) ?? WorkspaceProvisioner.defaultBranchPrefix
        let branch = WorkspaceProvisioner.suggestedBranchName(for: request.name ?? request.title, prefix: prefix)
        let head = await GitService.shared.headCommit(in: facts.checkoutRoot)
        do {
            let path = try await GitService.shared.createWorktree(
                repository: repository,
                branch: branch,
                basePath: AppSettings.shared.worktreeBasePath,
                startPoint: head
            )
            var worktree = Worktree(path: path, repository: repository, branch: branch)
            if let subfolder = subfolder(of: directory, in: facts.checkoutRoot) {
                let nested = (path as NSString).appendingPathComponent(subfolder)
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: nested, isDirectory: &isDirectory), isDirectory.boolValue {
                    worktree.workingDirectory = nested
                }
            }
            return .success(worktree)
        } catch {
            return .failure(.failed("Could not create a worktree: \(error.localizedDescription)"))
        }
    }
}
