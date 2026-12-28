import SwiftData
import SwiftUI

/// The chat rendering of an agent tab: the messages, with a floating panel
/// over them carrying the composer above the statusline strip, and the plan
/// dock tucked behind it when a plan is waiting on a decision. The
/// conversation scrolls behind the glass rather than stopping at its top edge.
struct ChatTabView: View, ThemedView {
    @Bindable var task: WorkTask
    let tab: TaskTab
    let isVisible: Bool
    var isFocused = true

    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.splitOpeningStep) private var splitOpeningStep
    @Environment(\.modelContext) private var modelContext
    @Environment(\.contentReadinessOwner) private var readinessOwner
    @State private var settings = AppSettings.shared
    @State private var paneFocus = PaneFocusState()
    private var planPresentation: PlanPresentation {
        get { PlanPresentationStore.shared.presentation(for: tab.id) }
        nonmutating set { PlanPresentationStore.shared.set(newValue, for: tab.id) }
    }
    /// The last plan proposal the user answered here, so the footer can say
    /// where it landed once the live request is gone. Nil until they answer
    /// one in this tab — a plan approved before the app launched reads as
    /// "not approved yet" rather than claiming an approval we never saw.
    @State private var settledPlan: PlanApprovalState.Proposal?
    @State private var planRejectionReason = ""
    /// The plan file, read once for both the overlay that renders it and the
    /// dock bar that names it. Followed whenever a plan exists, not only while
    /// the overlay is up: the dock bar is what shows when it is not.
    @State private var planFile = MarkdownFileStore()
    @State private var planFeedbackFocused = false
    @State private var resumeSheetShown = false
    @State private var isConfirmingNewChat = false
    /// The subagent whose transcript is open over the chat, by id — held as an
    /// id rather than the value so the overlay follows the subagent's live
    /// re-reads instead of freezing at the moment it was opened.
    @State private var openSubagentID: String?
    @State private var openBackgroundTask: BackgroundTaskOutputTarget?
    /// Whether the `/btw` side-questions panel is open. Independent of
    /// `openSubagentID`: unlike a subagent, there's no per-question row in the
    /// chat to open one from, so this is a single on/off toggle for the tab.
    @State private var isSideChatShown = false
    @State private var untrustedDirectoryStore = UntrustedDirectoryStore.shared
    @State private var pendingFirstMessages = PendingFirstMessageStore.shared
    /// The measured height of the floating bottom chrome — the queued-message
    /// chips plus the panel beneath them — so the list can inset its content
    /// past it. Nothing in that subtree is sized from it, so measuring
    /// cannot feed back into the measurement. Nil until this mount measures
    /// it; `floatingPanelHeight` falls back to the tab's last measurement.
    @State private var panelHeight: CGFloat?
    @State private var chatHeight: CGFloat = 0
    /// The composer panel's alone, without the chips above it.
    @State private var composerHeight: CGFloat = 0
    /// Set to pull a queued message back into the composer for editing, from
    /// the chip's own edit button. `ChatComposer` owns the actual draft/state
    /// sync (`editQueuedMessage(at:)`) since it also serves the Up-arrow
    /// recall path; this only carries the request across.
    @State private var editQueuedMessageIndex: Int?
    @State private var withdrawnMessageToEdit: [UserContentBlock]?
    /// Held here so the composer can page the list above it.
    @State private var listCommands = ChatListCommands()
    @State private var sendNowRequested = false
    @State private var surfaceStage = ChatSurfaceStage.rows
    /// The conversation's width and the collapsed side pane's size, which
    /// decide whether the pane pins beside the chat, how far the first
    /// message starts below it, and how much room the find bar leaves it.
    /// Both start from the last chat measured, so a task opens with its pane
    /// already in place rather than animating there.
    @State private var conversationWidth = ChatConversationWidth(Self.lastConversationWidth)
    @State private var collapsedInfoPaneSize = Self.lastCollapsedInfoPaneSize
    @State private var infoPaneShowsProgressSteps = false
    /// What `InfoPaneLayout.showsBeside` last answered. Seeded across mounts,
    /// so switching tasks inside the dead band keeps the pane as it was.
    @State private var showsInfoPaneBeside = Self.lastShowsInfoPaneBeside
    private static var lastShowsInfoPaneBeside = true
    private static var lastConversationWidth: CGFloat = 0
    private static var lastCollapsedInfoPaneSize: CGSize = .zero
    /// The dock bar and the expanded overlay are separate view trees, so the
    /// namespace the zoom between them matches on lives here, above both.
    @Namespace private var planZoom

    /// The first message, from the moment it is sent until the transcript
    /// contains it. Held outside the session because it has to outlive a
    /// launch that never produces one.
    private var pendingFirstMessage: OptimisticFirstMessage? {
        pendingFirstMessages.message(forTab: tab.id)
    }

    private var pendingFirstMessageBinding: Binding<OptimisticFirstMessage?> {
        Binding(
            get: { [pendingFirstMessages, tabID = tab.id] in pendingFirstMessages.message(forTab: tabID) },
            set: { [pendingFirstMessages, tabID = tab.id] in pendingFirstMessages.set($0, forTab: tabID) }
        )
    }

    private var untrustedPath: String? {
        untrustedDirectoryStore.path(forTab: tab.id)
    }

    private var transcript: Transcript? {
        switch tab.provider {
        case .claudeCode:
            let stored = TranscriptStore.shared.transcript(forTab: tab.id)
            if let cut = claudeSession?.rewoundBeforeMessageID { return stored?.rolledBack(before: cut) }
            return stored
        case .codex: return CodexItemStore.shared.transcript(forTab: tab.id)
        case .antigravity: return AntigravityItemStore.shared.transcript(forTab: tab.id)
        }
    }

    /// What the chat's list is expected to show, once every stage of the
    /// surface has mounted; nil before that.
    private var readinessExpectation: ChatRowsExpectation? {
        guard surfaceStage.isReadyToReveal else { return nil }
        return contentBranch.rowsExpectation(
            hasConversationMessages: !conversationMessages.isEmpty,
            isTranscriptPending: transcript == nil && isTranscriptComing
        )
    }

    private var isTranscriptComing: Bool {
        switch tab.provider {
        case .claudeCode:
            return tab.sessionJSONLPath?.isEmpty == false && !TranscriptStore.shared.missingTranscripts.contains(tab.id)
        case .codex:
            return CodexTranscriptArrival.isComing(
                hasThreadID: tab.agentSessionID?.isEmpty == false,
                isRestoring: CodexItemStore.shared.isRestoring(forTab: tab.id),
                restoreFoundNoHistory: CodexItemStore.shared.restoreFoundNoHistory(forTab: tab.id),
                sessionLoadingHistory: AgentSessionManager.shared.existingSession(for: tab.id)
                    .map { ($0 as? CodexSession)?.isLoadingHistory ?? false }
            )
        case .antigravity:
            return CodexTranscriptArrival.isComing(
                hasThreadID: tab.agentSessionID?.isEmpty == false,
                isRestoring: AntigravityItemStore.shared.isRestoring(forTab: tab.id),
                restoreFoundNoHistory: AntigravityItemStore.shared.restoreFoundNoHistory(forTab: tab.id),
                sessionLoadingHistory: AgentSessionManager.shared.existingSession(for: tab.id)
                    .map { ($0 as? AntigravitySession)?.isLoadingHistory ?? false }
            )
        }
    }

    private var contentBranch: ChatContentBranch {
        .pick(
            failureReplacesConversation: failureReplacesConversation,
            hasTranscriptMessages: !transcriptMessages.isEmpty,
            hasConversationMessages: !conversationMessages.isEmpty,
            hasPlan: hasPlan
        )
    }

    /// A failed fork that was given something to do keeps its chat, which has
    /// the retry and the composer that the full-pane failure has no room for.
    private var failureReplacesConversation: Bool {
        guard let failure = headlessSession?.startFailure, failure.replacesConversation else { return false }
        guard failure.replacesInheritedHistory else { return true }
        return claudeSession?.keepsFailedFork != true
    }

    private func advanceSurface(to stage: ChatSurfaceStage) {
        guard stage.mountsMinimap else { return surfaceStage = stage }
        // An opacity fade isn't motion, so it ignores animateChatMotion.
        withAnimation(.easeIn(duration: 0.15)) { surfaceStage = stage }
    }

    private var transcriptMessages: [ChatMessage] {
        transcript?.messages ?? []
    }

    /// What the chat renders: the transcript, plus every sent message it
    /// does not carry yet. `OptimisticChatReconciler` decides which — a
    /// pending copy disappears the moment the transcript carries the line, so
    /// the two are never both on screen.
    private var conversationMessages: [ChatMessage] {
        OptimisticChatReconciler.messages(
            transcript: inheritedForkMessages + transcriptMessages,
            pending: pendingFirstMessage?.heldBack(by: headlessSession),
            sent: headlessSession?.sentMessages ?? []
        )
    }

    /// The conversation a forked tab was cut from, shown until the fork's own
    /// transcript carries it.
    private var inheritedForkMessages: [ChatMessage] {
        InheritedForkHistory.shared.messages(forTab: tab.id)
    }

    /// The transcript's plan path is a stale snapshot from when the line was
    /// written, so the file may be gone. The existence check is cached rather
    /// than run inline: this is read from `body`, and touching the filesystem
    /// on every render pass is not free.
    private var planFilePath: String? {
        if let path = antigravityPlanFilePath, PlanFileExistence.exists(path) {
            return path
        }
        if let path = transcript?.planFilePath, PlanFileExistence.exists(path) {
            return path
        }
        return nil
    }

    private var antigravityPlanFilePath: String? {
        (headlessSession as? AntigravitySession)?.latestPlanFilePath
    }

    private var antigravityPlanMarkdown: String? {
        if let markdown = (headlessSession as? AntigravitySession)?.latestPlanMarkdown,
           !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return markdown
        }
        if tab.provider == .antigravity,
           planFilePath == nil,
           case .plan(let markdown, _)? = pendingPlan?.interactive,
           !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return markdown
        }
        return nil
    }

    private var codexPlan: CodexItemStore.PlanProposal? {
        (headlessSession as? CodexSession)?.planProposal
    }

    private var displayedPlanMarkdown: String? { codexPlan?.markdown ?? antigravityPlanMarkdown ?? planFile.content }
    private var hasPlan: Bool { planFilePath != nil || codexPlan != nil || antigravityPlanMarkdown != nil }

    /// The live `ExitPlanMode` request, when the agent is waiting on one.
    private var pendingPlan: PendingPermission? {
        headlessSession?.pendingPermissions.first { permission in
            if case .plan = permission.interactive { return true }
            return false
        }
    }

    /// Where the plan stands, for the overlay's footer. A live request
    /// outranks a remembered answer: a fresh proposal after an approval puts
    /// the footer back to awaiting a decision.
    private var planApproval: PlanApprovalState {
        if codexPlan != nil { return .awaitingDecision }
        if let pendingPlan {
            return .derive(latestProposal: .init(toolUseID: pendingPlan.id))
        }
        return .derive(latestProposal: settledPlan)
    }

    /// Only reached from the empty state, which renders while the tab has no
    /// transcript at all — so unlike the plan path, this is not on the
    /// streaming render path and can check the filesystem directly.
    private var canResume: Bool {
        guard let directory = TabDirectoryStore.shared.directory(for: tab) else { return false }
        return FileManager.default.fileExists(atPath: directory)
    }

    private var subagents: [SubagentTranscript] {
        switch tab.provider {
        case .claudeCode: TranscriptStore.shared.subagents(forTab: tab.id)
        case .codex: CodexSubagentStore.shared.subagents(forTab: tab.id)
        case .antigravity: AntigravitySubagentStore.shared.subagents(forTab: tab.id)
        }
    }

    private var subagentOpener: ChatSubagentOpener {
        let tab = tab
        return ChatSubagentOpener(
            tabID: tab.id,
            subagents: {
                switch tab.provider {
                case .claudeCode: TranscriptStore.shared.subagents(forTab: tab.id)
                case .codex: CodexSubagentStore.shared.subagents(forTab: tab.id)
                case .antigravity: AntigravitySubagentStore.shared.subagents(forTab: tab.id)
                }
            },
            open: { openSubagentID = $0.id },
            workflowRuns: {
                switch tab.provider {
                case .claudeCode: TranscriptStore.shared.workflowRuns(forTab: tab.id)
                case .antigravity: AntigravitySubagentStore.shared.workflowRuns(forTab: tab.id)
                case .codex: [:]
                }
            }
        )
    }

    private var sessionDirectory: ChatSessionDirectory {
        let tab = tab
        let task = task
        return ChatSessionDirectory(
            session: { [weak tab] reference in
                guard let tab else { return nil }
                let parent = TaskStore.openParent(of: tab)
                if let parent, reference == AgentPeerLink.parentAlias
                    || reference.caseInsensitiveCompare(parent.id.uuidString) == .orderedSame {
                    return .init(facts: Self.sessionFacts(for: parent, ownBranch: nil), isParent: true)
                }
                guard let id = UUID(uuidString: reference) else { return nil }
                if let child = TaskStore.openChildren(of: tab).first(where: { $0.id == id }) {
                    return .init(facts: Self.sessionFacts(for: child, ownBranch: nil), isParent: false)
                }
                guard let other = ChildSessionCoordinator.shared.openTab(sessionID: reference)?.tab else { return nil }
                return .init(facts: Self.sessionFacts(for: other, ownBranch: nil), isParent: false, isRelated: false)
            },
            select: { [weak task] id in
                guard let task else { return }
                Self.selectTab(id: id, from: task)
            }
        )
    }

    /// A forked child's transcript carries copies of its parent's cards, but
    /// a proposal belongs to the chat it was made in, so they read as made in
    /// another session.
    private var proposalBoard: ChatProposalBoard {
        let owner = tab
        return ChatProposalBoard(
            tabID: owner.id,
            store: { [weak owner] in
                guard let owner, owner.isLive else { return ChildSessionProposalStore() }
                return ChildSessionProposalStoreCache.shared.store(for: owner)
            },
            start: { [weak owner] id in
                guard let owner, owner.isLive else { return }
                Task { _ = await ChildSessionCoordinator.shared.startProposal(id, from: owner, byUser: true) }
            },
            dismiss: { [weak owner] id in
                guard let owner, owner.isLive else { return }
                _ = ChildSessionCoordinator.shared.dismissProposal(id, reason: nil, from: owner, byUser: true)
            }
        )
    }

    private var openSubagent: SubagentTranscript? {
        guard let openSubagentID else { return nil }
        if let subagent = subagents.first(where: { $0.id == openSubagentID }) { return subagent }
        let runs: [String: WorkflowRun] = switch tab.provider {
        case .claudeCode: TranscriptStore.shared.workflowRuns(forTab: tab.id)
        case .antigravity: AntigravitySubagentStore.shared.workflowRuns(forTab: tab.id)
        case .codex: [:]
        }
        return runs.values.lazy.flatMap(\.agents).first { $0.id == openSubagentID }
    }

    /// The transcript's own `cwd` follows the agent, including through
    /// `EnterWorktree`; the task's path only covers the window before any
    /// transcript exists.
    private var gitDirectory: String? {
        transcript?.cwd ?? TabDirectoryStore.shared.directory(for: tab)
    }

    private var showsLinear: Bool {
        settings.showsLinearIssues && LinearStore.shared.isConfigured
    }

    private var linkedLinearIssues: [LinkedLinearIssue] {
        guard showsLinear else { return [] }
        return LinearPullRequestMatcher.adding(
            shownRequests.linearRequests,
            to: LinearStore.shared.links(for: tab, in: task),
            teamKeys: LinearStore.shared.teamKeys(forRepositories: LinearStore.scopeRepositories(of: tab))
        )
    }

    /// Every pull request the info pane shows.
    private var shownRequests: InfoPaneFacts.ShownRequests {
        let pullRequest = settings.showsPullRequestStatus ? InfoPaneFacts.branchPullRequest(directory: gitDirectory) : nil
        let stack = InfoPaneFacts.stack(
            directory: gitDirectory, branch: pullRequest, showsPullRequests: settings.showsPullRequestStatus
        )
        let linked = settings.showsPullRequestStatus
            ? InfoPaneFacts.linkedPullRequests(
                pinned: TaskStore.pinnedPullRequests(of: tab),
                mentioned: LinkedPullRequestStore.shared.references(for: tab),
                branchPullRequestURL: InfoPaneFacts.editedPullRequestURL(pullRequest, stack: stack),
                detail: { LinkedPullRequestStore.shared.detail(for: $0) }
            )
            : []
        return InfoPaneFacts.ShownRequests(branch: pullRequest, stack: stack, linked: linked)
    }

    private var linearActions: InfoPaneLinearActions {
        let tab = tab
        return InfoPaneLinearActions(
            promote: { TaskStore.promoteLinearIssue($0, in: tab) },
            unlink: { TaskStore.unlinkLinearIssue($0, from: tab) },
            moveToMentioned: { LinearMentionTracker.shared.settle($0, tabID: tab.id) },
            link: { input in
                guard TaskStore.linkLinearIssue(input, to: tab) else { return false }
                if let identifier = LinearIdentifier.normalize(input) {
                    LinearStore.shared.refreshCatalogIfUnknown(teamKey: LinearIdentifier.teamKey(of: identifier))
                }
                return true
            }
        )
    }

    private var pullRequestActions: InfoPanePullRequestActions {
        let tab = tab
        return InfoPanePullRequestActions(
            pin: { TaskStore.pinPullRequest($0, to: tab) },
            unpin: { TaskStore.unpinPullRequest($0, from: tab) },
            pinInput: { TaskStore.pinPullRequest($0, to: tab) }
        )
    }

    private var folderActions: InfoPaneFolderActions {
        let tab = tab
        return InfoPaneFolderActions(
            add: { paths in Task { AddFolderPanel.report(await AdditionalDirectoryStore.add(paths, to: tab)) } },
            remove: { AdditionalDirectoryStore.remove($0, from: tab) },
            choose: { AddFolderPanel.present(for: tab) },
            restartNow: { AdditionalDirectoryStore.restartNow(tab) }
        )
    }

    private var liveClaudeSession: HeadlessSession? {
        claudeSession.flatMap { $0.hasExited ? nil : $0 }
    }

    private var liveAntigravitySession: AntigravitySession? {
        (headlessSession as? AntigravitySession).flatMap { $0.hasExited ? nil : $0 }
    }

    static func antigravityFolderRowsInput(
        session: AntigravitySession,
        workingDirectory: String?,
        added: [String]
    ) -> FolderRowsInput {
        let usesApplied = session.isRestartPending
            || session.isRestarting
            || !session.isReady
            || AdditionalDirectories.needsRestart(
                launched: session.appliedAdditionalDirectories,
                stored: added,
                launchDirectory: session.launchDirectory
            )
        return FolderRowsInput(
            workingDirectory: workingDirectory,
            launchDirectory: session.launchDirectory,
            added: added,
            launched: usesApplied ? session.appliedAdditionalDirectories : nil
        )
    }

    private var folderRowsInput: FolderRowsInput {
        if let codex = headlessSession as? CodexSession, !codex.hasExited {
            return FolderRowsInput(
                workingDirectory: gitDirectory,
                launchDirectory: codex.launchDirectory,
                added: tab.additionalDirectories,
                launched: codex.hasPendingAdditionalDirectories ? codex.appliedAdditionalDirectories : nil
            )
        }
        if let antigravity = headlessSession as? AntigravitySession {
            return Self.antigravityFolderRowsInput(
                session: antigravity,
                workingDirectory: gitDirectory,
                added: tab.additionalDirectories
            )
        }
        let live = liveClaudeSession
        return FolderRowsInput(
            workingDirectory: gitDirectory,
            launchDirectory: live?.launchDirectory,
            added: tab.additionalDirectories,
            launched: live?.isRestartPending == true ? live?.launchAdditionalDirectories : nil
        )
    }

    private var folderRestart: FolderRestartFacts? {
        if let codex = headlessSession as? CodexSession,
           !codex.hasExited, codex.hasPendingAdditionalDirectories {
            return FolderRestartFacts(blockers: [], canRestartNow: false, appliesOnNextTurn: true)
        }
        if let antigravity = liveAntigravitySession, antigravity.isRestartPending {
            return FolderRestartFacts(
                blockers: antigravity.restartBlockers,
                canRestartNow: AdditionalDirectoryStore.canRestartNow(antigravity),
                hasFailed: antigravity.hasFailedRestart
            )
        }
        guard let live = liveClaudeSession, live.isRestartPending else { return nil }
        return FolderRestartFacts(
            blockers: live.restartBlockers,
            canRestartNow: AdditionalDirectoryStore.canRestartNow(live),
            hasFailed: live.hasFailedRestart
        )
    }

    private func infoPaneFacts(linearLinks: [LinkedLinearIssue]) -> InfoPaneFacts {
        let split = InfoPaneFacts.splitSubagents(
            subagents,
            hasSettled: { SubagentCompletionTracker.shared.hasSettled($0, tabID: tab.id) }
        )
        let gitState = GitStateStore.shared.state(for: gitDirectory)
        let checkout = CheckoutFactsStore.shared.facts(for: gitDirectory)
        let branch = GitState.displayedBranch(
            state: gitState,
            storedBranchName: tab.branchName,
            lastKnownBranch: GitStateStore.shared.lastKnownBranch(for: gitDirectory)
        ).map {
            InfoPaneFacts.Branch(
                name: $0,
                isWorktree: checkout?.isWorktree ?? false,
                ahead: gitState?.ahead,
                behind: gitState?.behind,
                isDirty: gitState?.isDirty ?? false
            )
        }
        let requests = shownRequests
        let (pullRequest, stack) = (requests.branch, requests.stack)
        let family = [tab] + [TaskStore.openParent(of: tab)].compactMap(\.self) + TaskStore.openChildren(of: tab)
        let relations = InfoPaneFacts.directRelations(of: tab.id, in: family, id: \.id, parentID: \.parentTabID)
        let workflowRuns: [WorkflowRun] = switch tab.provider {
        case .claudeCode: InfoPaneFacts.workflows(TranscriptStore.shared.workflowRuns(forTab: tab.id))
        case .antigravity: InfoPaneFacts.workflows(AntigravitySubagentStore.shared.workflowRuns(forTab: tab.id))
        case .codex: []
        }
        let workflowTaskIDs = Set(workflowRuns.compactMap(\.taskID))
        let nesting = InfoPaneFacts.nest(
            live: split.live,
            completed: split.completed,
            // A run with a matching entry gets its own section instead of a
            // background-task row, though it still keeps the Mac awake
            // through this same tracker. An entry with no matching run (not
            // parsed yet, say) still shows as a background task.
            backgroundTasks: BackgroundTaskTracker.shared.inFlight(tabID: tab.id)
                .filter { !($0.kind == .workflow && workflowTaskIDs.contains($0.id)) }
        )
        return InfoPaneFacts(
            tabID: tab.id,
            parentSession: relations.parent.map { Self.sessionFacts(for: $0, ownBranch: branch?.name) },
            childSessions: relations.children.map { Self.sessionFacts(for: $0, ownBranch: branch?.name) },
            liveSubagents: nesting.live,
            completedSubagents: nesting.completed,
            workflows: workflowRuns,
            backgroundTasks: nesting.backgroundTasks,
            subagentChildren: nesting.children,
            planTitle: hasPlan ? planTitle : nil,
            turnProgress: settings.showsCodexProgressInInfoPane
                ? headlessSession?.turnProgress : nil,
            folder: checkout?.projectName ?? gitDirectory.map { ($0 as NSString).lastPathComponent },
            folderRows: FolderRowsCache.shared.rows(for: tab.id),
            canEditFolders: FolderEditingPolicy.canEdit(provider: tab.provider, transport: tab.transport),
            folderRestart: folderRestart,
            branch: branch,
            pullRequest: pullRequest,
            linkedPullRequests: requests.linked,
            canPinPullRequests: settings.showsPullRequestStatus,
            stack: stack,
            linear: InfoPaneFacts.linear(
                isEnabled: settings.showsLinearIssues,
                isConfigured: LinearStore.shared.isConfigured,
                links: linearLinks,
                state: { LinearStore.shared.state(for: $0) },
                hasSettled: { [tabID = tab.id] in LinearMentionTracker.shared.hasSettled($0, tabID: tabID) }
            ),
            sideChatCount: sideQuestionSession?.sideQuestions.count ?? 0,
            artifacts: ConversationArtifact.artifacts(in: conversationMessages),
            remoteControl: headlessSession.flatMap(RemoteControlStatus.init(session:))
        )
    }

    private static func sessionFacts(for related: TaskTab, ownBranch: String?) -> InfoPaneFacts.SessionFacts {
        let status = TaskRowView.status(of: related)
        let directory = TabDirectoryStore.shared.directory(for: related)
        let branch = GitState.displayedBranch(
            state: directory.flatMap { GitStateStore.shared.state(for: $0) },
            storedBranchName: related.branchName
        )
        return InfoPaneFacts.SessionFacts(
            id: related.id,
            title: TitleStore.shared.chipTitle(for: related, hasConversation: related.hasConversation),
            status: status,
            isUnread: UnreadStore.showsUnread(
                taskStatus: status,
                hasUnreadTab: UnreadStore.shared.isUnread(tabID: related.id)
            ),
            branch: branch == ownBranch ? nil : branch
        )
    }

    /// A related session may sit in another task, which then opens.
    private static func selectTab(id: UUID, from task: WorkTask) {
        if let target = task.liveTabs.first(where: { $0.id == id }) {
            TaskStore.selectTab(target, in: task)
        } else {
            ChildSessionCoordinator.shared.select(sessionID: id.uuidString)
        }
    }

    private var planTitle: String {
        displayedPlanMarkdown.flatMap(PlanSummary.title(of:))
            ?? planFilePath.map { ($0 as NSString).lastPathComponent }
            ?? "Proposed plan"
    }

    /// Subagents working alone read as `waitingOnSubagents`, never as
    /// `working`: the conversation must not claim the main agent is still
    /// speaking.
    private var status: TaskStatus {
        StatusEngine.shared.agentStatus(forTab: tab.id)
    }

    private var displayedContextUsedTokens: Int? {
        headlessSession?.contextUsedTokens ?? transcript?.latestUsage?.contextUsedTokens
    }

    private var displayedContextWindow: Int? {
        headlessSession?.contextWindow
            ?? tab.contextWindowTokens
            ?? headlessSession?.nominalContextWindow
            ?? tab.model?.nominalContextWindow
    }

    private var displayedSessionCost: Double? {
        guard let cost = headlessSession?.sessionCostUSD, cost > 0 else { return nil }
        return cost
    }

    private var headlessSession: (any AgentSession)? {
        guard tab.transport == .headless else { return nil }
        return AgentSessionManager.shared.existingSession(for: tab.id)
    }

    private var compactAction: CompactAction? {
        if tab.provider == .codex, tab.transport == .headless {
            let session = headlessSession as? CodexSession
            return CompactAction(
                availability: session?.compactAvailability ?? .unavailable(reason: "Connect this chat before compacting."),
                run: { Task { _ = await session?.compact() } }
            )
        }
        guard tab.provider == .claudeCode, let session = claudeSession else { return nil }
        let hasConversation = !(tab.agentSessionID ?? "").isEmpty
        return CompactAction(
            availability: CompactAction.availability(
                isWorking: session.isWorking,
                isRestarting: session.isRestarting,
                hasConversation: hasConversation
            ),
            run: { [tab, task] in
                let live = session.hasExited
                    ? AgentLauncher.relaunchHeadless(task: tab.task ?? task, tab: tab)
                    : session
                (live as? HeadlessSession)?.submit(text: CompactAction.command)
            }
        )
    }

    private var sideQuestionSession: (any SideQuestionSession)? {
        headlessSession as? any SideQuestionSession
    }

    /// Redo and fork are Claude Code control requests.
    private var claudeSession: HeadlessSession? {
        headlessSession as? HeadlessSession
    }

    /// Which of the tab's states is on screen. An optimistic first message is
    /// enough to reach the conversation, so the transcript is not what decides
    /// it — `conversationMessages` is.
    @ViewBuilder
    private func content(linearLinks: [LinkedLinearIssue]) -> some View {
        // Inherited history, or messages that will never be answered, would
        // hide why the chat failed and what to do instead.
        let branch = contentBranch
        if branch == .failedStart, let startFailure = headlessSession?.startFailure {
            startFailureState(startFailure)
        } else if branch == .conversation {
            conversationView(messages: conversationMessages, linearLinks: linearLinks)
        } else if let untrustedPath {
            untrustedDirectoryState(path: untrustedPath)
        } else if let startFailure = headlessSession?.startFailure {
            startFailureState(startFailure)
        } else if let error = headlessSession?.lastError, !error.isEmpty {
            agentErrorState(error)
        } else if SurfaceManager.shared.existingSession(for: tab.id) != nil
            || AgentSessionManager.shared.existingSession(for: tab.id) != nil
            || (tab.agentSessionID?.isEmpty == false) {
            // A process (or a resumable session) exists but has written no
            // transcript content yet — nothing to show but a quiet wait.
            emptyState(isComposerEnabled: tab.transport == .headless)
        } else {
            emptyState(isComposerEnabled: true)
        }
    }

    var body: some View {
        let linearLinks = linkedLinearIssues
        let pinned = settings.showsPullRequestStatus ? TaskStore.pinnedPullRequests(of: tab) : []
        return VStack(spacing: 0) {
            // The tracking rides on `content` rather than on the chain below,
            // which is already at the type-checker's limit.
            content(linearLinks: linearLinks)
                .modifier(StartNewChatConfirmation(tab: tab, isPresented: $isConfirmingNewChat))
                .onChange(of: Set(linearLinks.filter { $0.role == .mentioned }.map(\.identifier)), initial: true) { _, mentioned in
                    LinearMentionTracker.shared.observe(mentioned: mentioned, tabID: tab.id)
                }
                // The sidebar row retains these too, but it may never mount.
                .task(id: pinned) { LinkedPullRequestStore.shared.retain(pinned, owner: tab.id) }
                .modifier(OptimisticFirstMessageTracking(
                    messages: transcriptMessages,
                    startFailure: headlessSession?.startFailure,
                    tabID: tab.id,
                    pending: pendingFirstMessageBinding,
                    session: headlessSession
                ))
                .onChange(of: (headlessSession as? AntigravitySession)?.currentModePreset) { _, preset in
                    persistAntigravityModePreset(preset)
                }
                .onDrop(
                    of: ComposerImageDropDelegate.acceptedTypes,
                    delegate: ComposerImageDropDelegate(
                        isEnabled: acceptsImageAttachments,
                        attach: { [tabID = tab.id] in DraftStore.shared.attach($0, toTab: tabID) }
                    )
                )
        }
        .background(ThemeChrome.background(for: colorScheme) ?? Color.clear)
        .environment(\.chatFontSize, CGFloat(settings.chatFontSize))
        .environment(\.paneFocus, paneFocus)
        .onChange(of: isFocused, initial: true) { _, focused in paneFocus.isFocused = focused }
        .plumeTheme(bodySize: CGFloat(settings.chatFontSize))
        .onAppear { registerWatchIfNeeded() }
        .onAppear {
            ContentReadiness.shared.chatMounted(tabID: tab.id, owner: readinessOwner)
            ChatSurfaceStage.mount(after: .rows, advanceSurface)
        }
        .onChange(of: readinessExpectation, initial: true) { _, expectation in
            if let expectation { ContentReadiness.shared.setChatSurface(expectation, tabID: tab.id, owner: readinessOwner) }
        }
        .onDisappear { ContentReadiness.shared.chatUnmounted(tabID: tab.id, owner: readinessOwner) }
        .task(id: folderRowsInput) {
            let input = folderRowsInput
            let rows = await Task.detached { input.rows() }.value
            if !Task.isCancelled { FolderRowsCache.shared.setRows(rows, for: tab.id) }
        }
        .task(id: tab.agentSessionID) {
            guard let sessionID = tab.agentSessionID, !sessionID.isEmpty else { return }
            switch tab.provider {
            case .codex:
                await CodexItemStore.shared.restore(tabID: tab.id, threadID: sessionID)
                await CodexSubagentStore.shared.restore(tabID: tab.id, taskID: task.id, parentThreadID: sessionID)
            case .antigravity:
                await AntigravityItemStore.shared.restore(tabID: tab.id, sessionID: sessionID)
            case .claudeCode:
                break
            }
        }
        .onChange(of: gitDirectory, initial: true) { previous, current in
            if let previous { GitStateStore.shared.release(previous) }
            if let current {
                GitStateStore.shared.watch(current)
                CheckoutFactsStore.shared.load(current)
            }
        }
        .onDisappear {
            releaseGitDirectory()
        }
        .pullRequestWatch(directory: gitDirectory, isEnabled: settings.showsPullRequestStatus)
        .stackWatch(directory: gitDirectory, fetchesPullRequests: settings.showsPullRequestStatus)
        .linearIssueWatch(Set(linearLinks.map(\.identifier)))
        .onChange(of: planFilePath, initial: true) { _, path in
            if let path { planFile.watch(path: path) } else { planFile.stop() }
        }
        .onChange(of: tab.sessionJSONLPath) { _, _ in registerWatchIfNeeded() }
        // The store re-points a session that has moved between project
        // directories; persisting it here keeps a restart and the title
        // monitor on the same file.
        .onChange(of: TranscriptStore.shared.watchedPath(forTab: tab.id), initial: true) { _, watched in
            guard let watched, !watched.isEmpty, tab.sessionJSONLPath != watched else { return }
            tab.sessionJSONLPath = watched
        }
        // Only fires once per completed turn, not per stream event, so this
        // is already the debounced write the rest of the app requires.
        .onChange(of: headlessSession?.contextWindow) { _, window in
            persistContextWindow(window)
        }
        .onChange(of: headlessSession?.permissionMode) { _, mode in
            persistPermissionMode(mode)
        }
        .onChange(of: headlessSession?.model) { _, model in
            persistModel(model)
        }
        .onChange(of: headlessSession?.effort) { _, effort in
            persistEffort(effort)
        }
        .onChange(of: hasPlan) { _, hasPlan in
            if !hasPlan { planPresentation = .hidden(.closed) }
        }
        // A proposal presents itself rather than waiting to be opened.
        // Interrupting a read is fine: the overlay minimizes to a dock bar,
        // so dismissing it costs one click and keeps the plan reachable.
        .onChange(of: pendingPlan?.id) { _, id in
            guard id != nil else { return }
            settledPlan = nil
            planPresentation = .expanded
        }
        // `initial` so a tab returned to mid-proposal finds its way back to a
        // dock bar. The state is per-view and starts closed, and without this
        // an approval that was already pending when the view went away never
        // changes again — the plan would be reachable only from the info
        // pane, with no sign one was waiting.
        .onChange(of: planApproval, initial: true) { _, approval in
            planPresentation = planPresentation.reconciled(with: approval)
        }
        .onChange(of: codexPlan?.id) { _, id in
            presentPendingPlan(id)
        }
        .onChange(of: headlessSession?.sessionID, initial: true) { _, sessionID in
            persistHeadlessSessionID(sessionID)
        }
        .overlay {
            if planPresentation.isExpanded, hasPlan {
                planOverlay(dismiss: dismissPlanPanel) {
                    planPanel(path: planFilePath)
                        // The bar is the source whenever it exists, so the panel
                        // grows out of it; opened straight from the info pane
                        // there is none, and the effect is a no-op.
                        .matchedGeometryEffect(id: Self.planZoomID, in: planZoom, isSource: false)
                }
            }
        }
        .overlay {
            if let openSubagent {
                SubagentTranscriptOverlay(subagent: openSubagent, glass: planGlass) {
                    openSubagentID = nil
                }
                .environment(\.chatFontSize, CGFloat(settings.chatFontSize))
                .plumeTheme(bodySize: CGFloat(settings.chatFontSize))
                .transition(.scale(scale: 0.96).combined(with: .opacity))
            }
        }
        .overlay {
            if let openBackgroundTask {
                BackgroundTaskOutputOverlay(
                    target: openBackgroundTask,
                    isRunning: BackgroundTaskTracker.shared.inFlight(tabID: tab.id).contains { $0.id == openBackgroundTask.id },
                    glass: planGlass,
                    onOpenInTerminal: { path in
                        BackgroundTaskOutputOverlay.openInTerminal(
                            path: path, beside: tab, in: task, context: modelContext
                        )
                        self.openBackgroundTask = nil
                    },
                    onClose: { self.openBackgroundTask = nil }
                )
                .id(openBackgroundTask.id)
                .environment(\.chatFontSize, CGFloat(settings.chatFontSize))
                .plumeTheme(bodySize: CGFloat(settings.chatFontSize))
                .transition(BackgroundTaskOutputOverlay.PanelTransition())
            }
        }
        .overlay {
            if isSideChatShown, let sideQuestionSession {
                SideQuestionsOverlay(sideQuestions: sideQuestionSession.sideQuestions, glass: planGlass,
                                     onCancel: (headlessSession as? CodexSession)?.cancelSideQuestion) {
                    isSideChatShown = false
                }
                .environment(\.chatFontSize, CGFloat(settings.chatFontSize))
                .plumeTheme(bodySize: CGFloat(settings.chatFontSize))
                .transition(.scale(scale: 0.96).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.22), value: planPresentation)
        .animation(.snappy(duration: 0.22), value: openSubagentID)
        .animation(.snappy(duration: 0.22), value: openBackgroundTask)
        // One panel over the chat at a time: a pinned info pane stays
        // clickable under the output overlay, and both would claim Esc.
        .onChange(of: openBackgroundTask) { _, target in
            guard target != nil else { return }
            openSubagentID = nil
            isSideChatShown = false
            if planPresentation.isExpanded { dismissPlanPanel() }
        }
        .onChange(of: openSubagentID != nil || isSideChatShown || planPresentation.isExpanded) { _, opened in
            if opened { openBackgroundTask = nil }
        }
        .onChange(of: planPresentation) { _, presentation in
            guard presentation == .expanded, planApproval.showsApprovalOptions else {
                planFeedbackFocused = false
                return
            }
            // The feedback editor wraps NSTextView. Claim first responder on
            // the next run-loop turn, after the overlay's view has joined its
            // window; an accessibility press does not reliably perform the
            // native mouse-down focus handoff for that wrapper.
            DispatchQueue.main.async { planFeedbackFocused = true }
        }
        .animation(.snappy(duration: 0.22), value: isSideChatShown)
        // Outside the overlays, whose pages hold links too.
        .chatLinkHandling(directory: gitDirectory.map { URL(fileURLWithPath: $0) }, tabID: tab.id)
        .sheet(isPresented: $resumeSheetShown) {
            if let path = TabDirectoryStore.shared.directory(for: tab) {
                ResumeSessionSheet(
                    workingDirectory: path,
                    repoPath: tab.repoPath,
                    provider: tab.provider,
                    onSelect: resume
                )
            }
        }
    }

    private func errorBanner(_ error: String) -> some View {
        let failure = headlessSession?.startFailure
        let missing = failure?.remedy == .startNewChat
        let shown = failure?.bannerText(for: error) ?? error
        let isTrustQuestion = if case .trustDirectory = failure?.remedy { true } else { false }
        return ChatErrorBannerLayout(stacksWhenNarrow: !isTrustQuestion) {
            Label {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(shown)
                        .textSelection(.enabled)
                        .plumeID(AccessibilityID.chatErrorBanner, value: shown)
                    if !missing, let heldNotice {
                        Text(heldNotice)
                            .plumeID(AccessibilityID.chatHeldNotice, value: heldNotice)
                    }
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
        } actions: {
            if missing {
                Button("Start New Chat", action: startNewChat)
                    .plumeID(AccessibilityID.chatStartNewChatButton, invoke: startNewChat)
            } else if case let .trustDirectory(path) = failure?.remedy {
                TrustFolderActions(
                    path: path, layout: .inline,
                    onTrusted: relaunchAfterTrust, onOpenTerminal: openTerminalTab,
                    onRetry: relaunchAfterTrust
                )
            } else if headlessSession?.hasExited == true {
                Button("Reconnect") { reconnectAgent() }
                    .plumeID(AccessibilityID.chatStartFailureRetry, invoke: reconnectAgent)
                if failure?.offersNewChat == true {
                    Button("Start New Chat", action: startNewChat)
                        .plumeID(AccessibilityID.chatStartNewChatButton, invoke: startNewChat)
                }
            }
        }
        .font(.callout)
        .padding(Spacing.s)
        .background(.regularMaterial, in: .rect(cornerRadius: CornerRadius.large))
        .composerPanelColumn()
    }

    /// The floating bottom chrome: any queued messages, waiting their turn
    /// over the conversation, above the glass panel that holds the plan bar,
    /// composer and statusline.
    ///
    /// Measured together with `onGeometryChange`, whose action runs outside
    /// `body`, so the height reaches the list without a write during a
    /// render pass. Nothing inside this subtree reads `panelHeight`, which
    /// is what keeps the measurement from feeding back into itself.
    private func bottomChrome(transcript: Transcript) -> some View {
        VStack(spacing: dimensions.panelContentInset) {
            if let error = headlessSession?.lastError, !error.isEmpty, !isErrorCoveredByRecovery(error) {
                errorBanner(error)
            }
            if (tab.provider == .codex && CodexItemStore.shared.isSavedCopy(forTab: tab.id))
                || (tab.provider == .antigravity && AntigravityItemStore.shared.isSavedCopy(forTab: tab.id)) {
                Label("Saved conversation — reconnect to refresh history.", systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .listItemPadding(vertical: false)
            }
            RemoteControlToast(tabID: tab.id)
                .listItemPadding(vertical: false)
            RewindFailureToast(tabID: tab.id)
                .listItemPadding(vertical: false)
            RestartRefusalToast(tabID: tab.id)
                .listItemPadding(vertical: false)
            TurnRecoveryBanner(tabID: tab.id, onSwitchToManual: switchToManualMode)
                .composerPanelColumn()
            if !commandRuns.isEmpty {
                commandRunsView
            }
            if let sideQuestionSession, let exchange = sideQuestionSession.chippedSideQuestion {
                SideQuestionChip(
                    exchange: exchange,
                    glass: planGlass,
                    maxHeight: chatHeight / 2,
                    onOpenPanel: { isSideChatShown = true },
                    onDismiss: { sideQuestionSession.dismissChippedSideQuestion() },
                    onCancel: (headlessSession as? CodexSession).map { session in
                        { session.cancelSideQuestion(exchange.id) }
                    }
                )
                .composerPanelColumn()
            }
            VStack(spacing: 0) {
                QueuedMessageStack(
                    items: queuedMessageItems,
                    maxHeight: QueuedMessageStack.maxHeight(
                        inChatOfHeight: chatHeight, composerHeight: composerHeight
                    ),
                    bottomSpacing: dimensions.panelContentInset
                )
                .listItemPadding(bleed: true, vertical: false)
                composerPanel(transcript: transcript)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: claudeSession?.turnRecovery.reason)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: claudeSession?.turnRecovery.autoContinueAt)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            panelHeight = height
            #if DEBUG
            ComposerResizeProbe.shared.panelHeightDidChange()
            #endif
            ChatPanelHeights.record(height, forTab: tab.id)
        }
        // A queued run is retired by the session taking its text off the
        // queue, which the session does without knowing runs exist. Watched
        // from here rather than the chip list, which retiring the last run
        // unmounts — taking the observation with it before it can fire.
        .onChange(of: headlessSession?.queuedMessages.map(\.plainText) ?? []) { _, queued in
            retireSentRuns(queued: Set(queued))
        }
    }

    /// The user's own messages keep to the composer panel's column, rather
    /// than the wider bleed column a sent bubble sits in. Sharing the panel's
    /// edge is part of what says "not sent yet".
    private var queuedMessageItems: [QueuedMessageItem] {
        (claudeSession.map(deliveringItems) ?? []) + (headlessSession.map(queuedItems) ?? []) + waitingItems
    }

    private func queuedItems(_ session: any AgentSession) -> [QueuedMessageItem] {
        let ids = session.queuedMessageIDs
        return queuedProse(session).map { index, message in
            let id = ids[index]
            let text = message.plainText
            let isEditable = session.canEditQueuedMessage(at: index)
            // Looked up on each click, since the queue moves on under a chip.
            @MainActor func currentIndex() -> Int? { session.queuedMessageIDs.firstIndex(of: id) }
            return QueuedMessageItem(
                id: id.uuidString,
                text: text,
                voice: isEditable ? .user : .agent,
                imageCount: message.count { if case .image = $0 { true } else { false } },
                state: .queued,
                control: .init(id: AccessibilityID.queuedMessage, label: text, value: "queued"),
                removeHelp: ChildSessionCoordinator.shared.removalTellsSender(ofQueuedAt: index, in: tab)
                    ? QueuedMessageItem.removeAndTellHelp : "Remove from queue",
                onSendNow: session.supportsSendNow ? { sendNowRequested = true } : nil,
                onEdit: isEditable ? { editQueuedMessageIndex = currentIndex() } : nil,
                onRemove: {
                    guard let index = currentIndex() else { return }
                    ChildSessionCoordinator.shared.removeQueuedMessage(at: index, from: session)
                }
            )
        }
    }

    /// What other agents and Plume left for this agent, until it can read it.
    private var waitingItems: [QueuedMessageItem] {
        let messages = ChildSessionCoordinator.shared.waitingMessages.byTab[tab.id] ?? []
        guard !messages.isEmpty else { return [] }
        let awaitsPlanAnswer = (headlessSession as? CodexSession).map { $0.planProposal != nil && !$0.isWorking } ?? false
        return messages.map { message in
            QueuedMessageItem(
                message, awaitingPlanAnswer: awaitsPlanAnswer,
                removalTellsSender: ChildSessionCoordinator.shared.removalTellsSender(ofWaiting: message.id, in: tab)
            ) {
                ChildSessionCoordinator.shared.removeWaitingMessages([message.id], from: tab)
            }
        }
    }

    /// Sent into the running turn, but not yet in the transcript: the CLI
    /// shows the model a mid-turn message only at its next request.
    private func deliveringItems(_ session: HeadlessSession) -> [QueuedMessageItem] {
        session.deliveringMessages.enumerated().map { index, message in
            let state: QueuedMessageItem.State = switch message.state {
            case .delivering: .delivering
            case .withdrawing: .withdrawing
            case .absorbed: .absorbed
            }
            return QueuedMessageItem(
                id: message.id,
                text: message.blocks.plainText,
                voice: message.isEditable ? .user : .agent,
                imageCount: message.blocks.count { if case .image = $0 { true } else { false } },
                state: state,
                control: .init(
                    id: AccessibilityID.deliveringMessage, label: "\(index)", value: message.blocks.plainText
                ),
                removeHelp: "Withdraw",
                onEdit: message.isEditable ? {
                    session.withdrawDeliveringMessage(id: message.id) { blocks in
                        if let blocks { withdrawnMessageToEdit = blocks }
                    }
                } : nil,
                onRemove: { session.discardDeliveringMessage(id: message.id) }
            )
        }
    }

    /// The queued messages the user actually wrote. A `!` command's output
    /// is queued as the tagged wire format, which reads as markup rather
    /// than as the command that produced it — its own chip says it better.
    private func queuedProse(
        _ session: any AgentSession
    ) -> [(offset: Int, element: [UserContentBlock])] {
        Self.prose(
            in: session.queuedMessages,
            spokenFor: CommandModeRuns.shared.queuedText(forTab: tab.id)
        )
    }

    /// Pure so the filter the view draws and the guard that shows it cannot
    /// drift apart: gating on the unfiltered queue leaves an empty row up
    /// whenever every queued entry belongs to a command chip.
    static func prose(
        in queued: [[UserContentBlock]],
        spokenFor: Set<String>
    ) -> [(offset: Int, element: [UserContentBlock])] {
        Array(queued.enumerated())
            .filter { !spokenFor.contains($0.element.plainText) }
    }

    private var commandRuns: [CommandModeRuns.Run] {
        CommandModeRuns.shared.runs(forTab: tab.id)
    }

    private var commandRunsView: some View {
        VStack(spacing: Spacing.xs) {
            ForEach(commandRuns) { run in
                CommandRunChip(run: run) {
                    CommandModeRuns.shared.cancel(run.id, tabID: tab.id, session: headlessSession)
                }
            }
        }
        .composerPanelColumn()
    }

    private func retireSentRuns(queued: Set<String>) {
        for run in commandRuns where run.isQueued {
            guard let text = run.queuedText, !queued.contains(text) else { continue }
            CommandModeRuns.shared.finish(run.id, tabID: tab.id)
        }
    }

    /// The bottom chrome as one floating panel: the plan dock bar when a plan
    /// is docked, then the composer, then the session facts under it. One glass
    /// surface carries all three. A closed plan opens from the info pane
    /// instead.
    private func composerPanel(transcript: Transcript) -> some View {
        let isDocked = planPresentation.hiddenForm == .dockBar
        let progress = composerProgress(paneShowsSteps: infoPaneShowsProgressSteps)
        return VStack(spacing: 0) {
            if hasPlan, isDocked {
                planDockBar(path: planFilePath)
                    .transition(.opacity)
                Divider()
            }
            if let progress {
                progress
                Divider()
            }
            ChatComposer(
                task: task,
                tab: tab,
                isVisible: isVisible && !planPresentation.isExpanded,
                isFocused: isFocused,
                hasContentAbove: isDocked || progress != nil,
                hasContentBelow: true,
                editQueuedMessageIndex: $editQueuedMessageIndex,
                withdrawnMessageToEdit: $withdrawnMessageToEdit,
                sendNowRequested: $sendNowRequested,
                onPageScroll: { listCommands.page(up: $0) }
            )
            Divider()
            statuslineFooter(transcript: transcript)
        }
        .animation(reduceMotion ? nil : InfoPaneLayout.sectionAnimation, value: progress != nil)
        .glassEffect(planGlass, in: .rect(cornerRadius: dimensions.panelCornerRadius))
        .composerPanelColumn()
        .padding(.bottom, dimensions.panelInset)
    }

    private func composerProgress(paneShowsSteps: Bool) -> CodexComposerProgress? {
        CodexComposerProgress(
            progress: headlessSession?.turnProgress,
            paneShowsSteps: settings.showsCodexProgressInInfoPane && paneShowsSteps,
            maxHeight: chatHeight > 0 ? min(160, chatHeight / 4) : 160
        )
    }

    /// Session-wide facts, below the composer rather than above it: what the
    /// conversation has spent reads as a footnote to the message being
    /// written rather than as a heading over it.
    ///
    /// It reads left to right as where this runs, then what it has spent.
    ///
    /// One `ViewThatFits` governs the whole row, because the branch name and
    /// the meters are the two things that give way and they have to give way
    /// in a fixed order. `StatuslineStage` lists the candidates, widest first:
    ///
    /// 1. Everything at its natural size, with the slack between the branch
    ///    name and the meters.
    /// 2. The branch name takes the leftover and truncates, down to
    ///    `statuslineBranchMinWidth`; the meters stay side by side.
    /// 3. The meters drop to bars alone, stacked, with the Fable and credit
    ///    glyphs still beside them.
    /// 4. The glyphs go too.
    ///
    /// Nothing above this may be `.fixedSize()` horizontally: an unbounded
    /// width proposal makes the first candidate fit forever. Vertically it
    /// must be, or the row stretches to whatever height the chat leaves it.
    private func statuslineFooter(transcript: Transcript) -> some View {
        StatuslineStages { stage in
            statuslineRow(transcript: transcript, stage: stage)
        }
        .fixedSize(horizontal: false, vertical: true)
        // The one leading edge the composer's text and controls also sit on.
        .padding(.horizontal, dimensions.composerFieldInset)
        .padding(.vertical, dimensions.statuslineVerticalPadding)
    }

    /// One candidate of the row: where this runs on the leading edge, the
    /// meters on the trailing one.
    private func statuslineRow(
        transcript: Transcript,
        stage: StatuslineStage
    ) -> some View {
        let meters = stage.meters
        let alertTab = QuotaWatchCoordinator.canWatch(tab) ? tab : nil
        return HStack(alignment: .top, spacing: dimensions.panelContentInset) {
            workspaceGroup(branchWidth: stage.branchWidth)
            // In every candidate, not just the widest: without it a row
            // narrower than the panel centers, holding the folder off the
            // leading edge and the meters off the trailing one. Its
            // `minLength` is fixed, so it still reports honest overflow.
            Spacer(minLength: dimensions.panelContentInset)
            HStack(alignment: .top, spacing: dimensions.statuslineTrailingGap) {
                StatuslineStripView(
                    layout: meters,
                    provider: tab.provider,
                    showsQuotaGlyphs: stage.showsQuotaGlyphs,
                    // Both arrive on a turn result, so a resumed conversation has
                    // neither until it takes a turn: the transcript's last usage
                    // and the tab's stored window cover that gap.
                    // contextMaxTokens falls back further still, to the model's
                    // nominal window — known before either does.
                    contextUsedTokens: headlessSession?.contextUsedTokens
                        ?? transcript.latestUsage?.contextUsedTokens,
                    contextMaxTokens: headlessSession?.contextWindow
                        ?? tab.contextWindowTokens
                        ?? headlessSession?.nominalContextWindow
                        ?? tab.model?.nominalContextWindow,
                    sessionCostUSD: displayedSessionCost,
                    codexWindows: tab.provider == .codex ? CodexQuotaStore.shared.windows : [],
                    antigravityWindows: tab.provider == .antigravity ? AntigravityQuotaStore.shared.windows : [],
                    antigravityCredits: tab.provider == .antigravity ? AntigravityQuotaStore.shared.credits : nil,
                    headlessSession: headlessSession as? HeadlessSession,
                    compact: compactAction,
                    alertTab: alertTab
                )
                if meters == .wide, tab.provider == .codex,
                   CodexQuotaStore.shared.windows.contains(where: { $0.usedPercent > 0 }) {
                    CodexQuotaStrip(windows: CodexQuotaStore.shared.windows, alertTab: alertTab)
                        .transition(.opacity)
                }
                if meters == .wide, tab.provider == .antigravity,
                   AntigravityQuotaStore.shared.hasDisplayableUsage {
                    AntigravityQuotaStrip(
                        windows: AntigravityQuotaStore.shared.windows,
                        credits: AntigravityQuotaStore.shared.credits,
                        receivedAt: AntigravityQuotaStore.shared.receivedAt,
                        alertTab: alertTab
                    )
                    .transition(.opacity)
                } else if meters == .wide, tab.provider == .antigravity,
                          AntigravityQuotaStore.shared.showsCreditsOnly,
                          let credits = AntigravityQuotaStore.shared.credits {
                    AntigravityCreditsDash(credits: credits, alertTab: alertTab)
                        .transition(.opacity)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .animation(
                QuotaTransition.animation,
                value: tab.provider == .codex && CodexQuotaStore.shared.windows.contains(where: { $0.usedPercent > 0 })
            )
            .animation(
                QuotaTransition.animation,
                value: tab.provider == .antigravity && AntigravityQuotaStore.shared.hasDisplayableUsage
            )
        }
    }

    /// Where this runs: the folder, the worktree, and that worktree's own
    /// ahead/behind and dirty markers. Always read-only: the statusline exists
    /// only once the tab has a conversation, and the choice belongs to the
    /// empty state (`workspaceChoice`).
    private func workspaceGroup(branchWidth: BranchWidth) -> some View {
        WorkspacePickerView(
            tab: tab,
            isEditable: false,
            branchWidth: branchWidth,
            state: GitStateStore.shared.state(for: gitDirectory),
            stateDirectory: gitDirectory
        )
        .font(typography.caption.font)
        .plumeID(AccessibilityID.composerWorkspacePicker)
    }

    /// A wash of the chat's own surface, so the glass reads as the chat holding
    /// a document rather than a system panel floating over it. Nil leaves the
    /// glass untinted, which is still legible.
    private var planTint: Color? {
        ThemeChrome.background(for: colorScheme)?.opacity(0.5)
    }

    /// A plan panel over the conversation, above a hit target that dismisses
    /// it on a click anywhere outside. The target stops clear of the bottom
    /// chrome — composer, statusline, toasts — so it never swallows a click
    /// meant for one of those.
    private func planOverlay(dismiss: @escaping () -> Void, @ViewBuilder panel: () -> some View) -> some View {
        ZStack {
            Color.clear
                .contentShape(.rect)
                .onTapGesture { dismiss() }
                .plumeID(AccessibilityID.planBackgroundDismiss, invoke: dismiss)
                .padding(.bottom, floatingPanelHeight)
            panel()
        }
        .transition(.opacity)
    }

    /// Every plan row opens the same panel, on the plan's latest version
    /// rather than the one that row proposed.
    private func openPlan() {
        planPresentation = .expanded
    }

    private func planPanel(path: String?) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: Spacing.s) {
                // The whole row dismisses, not just the trailing chevron;
                // close stays a sibling so it isn't a nested button.
                Button(action: dismissPlanPanel) {
                    HStack(spacing: Spacing.s) {
                        Text(path.map { ($0 as NSString).lastPathComponent } ?? "Proposed plan")
                            .font(.headline)
                        Spacer()
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .plumeID(AccessibilityID.planTitleRow)
                hidePlanButton
            }
            .padding(Spacing.s)
            Divider()
            PlanDocumentView(markdown: displayedPlanMarkdown)
            planFooter
        }
        .environment(\.chatFontSize, CGFloat(settings.chatFontSize))
        .plumeTheme(bodySize: CGFloat(settings.chatFontSize))
        .glassEffect(planGlass, in: .rect(cornerRadius: CornerRadius.overlay))
        .listItemPadding(bleed: true)
        .padding(.vertical, Spacing.xs)
    }

    /// One button for leaving the plan, whose form follows what leaving it
    /// does: a live proposal can only be tucked into the dock bar, anything
    /// else is dismissed outright.
    @ViewBuilder
    private var hidePlanButton: some View {
        let isDockingOnly = planApproval == .awaitingDecision
        Button(action: dismissPlanPanel) {
            Image(systemName: isDockingOnly ? "chevron.down" : "xmark.circle.fill")
                .emphasis(.secondary)
        }
        .buttonStyle(.plain)
        .paneKeyboardShortcut(.cancelAction)
        .help(isDockingOnly ? "Minimize" : "Close")
        .accessibilityLabel(isDockingOnly ? "Minimize" : "Close")
        .plumeID(isDockingOnly ? AccessibilityID.planMinimizeButton : AccessibilityID.planCloseButton)
    }

    /// Leaves the plan panel the way `hidePlanButton` does: tucked into the
    /// dock bar while a proposal is still live, closed outright otherwise.
    /// Shared by the close button, the title row, and a click outside the
    /// panel, so all three land on the same state.
    private func dismissPlanPanel() {
        planPresentation = .hidden(for: planApproval)
    }

    /// The approval options while a proposal is live, and where the plan
    /// landed otherwise. Held to content width and given room above, so the
    /// controls read as a decision rather than as more of the document.
    @ViewBuilder
    private var planFooter: some View {
        Divider()
        Group {
            if planApproval.showsApprovalOptions {
                planApprovalOptions
            } else if let label = planApproval.footerLabel {
                Text(label)
                    .font(typography.caption.font)
                    .emphasis(.subtle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .chatTextColumn()
        .padding(.top, Spacing.base)
        .padding(.bottom, Spacing.s)
        .padding(.horizontal, Spacing.s)
    }

    /// Feedback and the two decisions, right-aligned with Approve last —
    /// the primary option sits where the eye lands.
    ///
    /// The field is the composer's own editor, so a note reads the same
    /// wherever it is typed and obeys `composerSendKey` through the one rule
    /// in `ComposerNSTextView.keyDown`. Approve therefore takes no
    /// `.defaultAction` shortcut: a default button answers Return from
    /// `performKeyEquivalent`, which runs before the key ever reaches the
    /// focused field. ⌥↩ is captioned because nothing else on screen reveals
    /// it, and it is the only way to reach approve-with-feedback.
    @ViewBuilder
    private var planApprovalOptions: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            HStack(alignment: .center, spacing: DecisionCard.nestedPadding) {
                feedbackField
                ReservedWidthButton(
                    title: codexPlan == nil
                        ? PlanRejectionLabel.label(forReason: planRejectionReason)
                        : "Request changes",
                    labels: codexPlan == nil ? PlanRejectionLabel.allLabels : ["Request changes"]
                ) {
                    answerPlan(.reject)
                }
                .disabled(codexPlan != nil && headlessSession?.isWorking == true)
                .plumeID(AccessibilityID.planRejectButton)
                Button(codexPlan == nil ? "Approve" : "Implement plan") { answerPlan(.approve) }
                    .buttonStyle(.borderedProminent)
                    .disabled(codexPlan != nil && headlessSession?.isWorking == true)
                    .plumeID(AccessibilityID.planApproveButton, invoke: { answerPlan(.approve) })
            }
            Text(codexPlan == nil ? "⌥↩ approves with this feedback" : "Return requests changes")
                .font(typography.caption.font)
                .emphasis(.subtle)
        }
        .font(typography.caption.font)
    }

    private var feedbackField: some View {
        MarkdownComposerTextView(
            text: $planRejectionReason,
            placeholder: "Feedback (optional)",
            fontSize: CGFloat(settings.chatFontSize),
            isFocused: $planFeedbackFocused,
            sendKey: settings.composerSendKey,
            onSend: { answerPlan(.reject) },
            onOptionReturn: { answerPlan(codexPlan == nil ? .approveWithFeedback : .reject) },
            verticalInset: DecisionCard.composerFieldTextInset,
            accessibilityIdentifier: AccessibilityID.planFeedbackField
        )
        // `NSTextView` already inset its first glyph, so the shared field's
        // padding has to give that back rather than add to it.
        .padding(.horizontal, -Self.composerLineFragmentPadding)
        .decisionField(isFilled: !planRejectionReason.isEmpty, isFocused: planFeedbackFocused)
        .plumeID(AccessibilityID.planFeedbackField, value: planRejectionReason, setValue: { planRejectionReason = $0 })
        .onAppear {
            if planRejectionReason.isEmpty {
                planRejectionReason = DraftStore.shared.planFeedback(forTab: tab.id)
            }
            guard planApproval.showsApprovalOptions else { return }
            DispatchQueue.main.async { planFeedbackFocused = true }
        }
        .onChange(of: planRejectionReason) { _, text in
            DraftStore.shared.setPlanFeedback(text, forTab: tab.id)
        }
    }

    /// `NSTextView` draws its first glyph one line-fragment padding in from
    /// its frame, which the field's own padding has to account for.
    private static let composerLineFragmentPadding: CGFloat = 5

    private enum PlanDecision {
        case approve
        case reject
        /// Approve, and let the typed note steer the plan that comes back.
        case approveWithFeedback
    }

    /// Answers the live proposal and remembers where it landed, so the footer
    /// keeps saying so once the request is gone.
    private func answerPlan(_ decision: PlanDecision) {
        guard let session = headlessSession else { return }
        if let codex = session as? CodexSession, let codexPlan {
            switch decision {
            case .approve, .approveWithFeedback:
                guard codex.implementPlan(feedback: planRejectionReason) else { return }
                tab.codexCollaborationMode = .default
                settledPlan = .init(toolUseID: codexPlan.id, decision: .approved)
            case .reject:
                guard codex.requestPlanChanges(planRejectionReason) else { return }
                tab.codexCollaborationMode = .plan
                settledPlan = .init(toolUseID: codexPlan.id, decision: .rejected)
            }
            planRejectionReason = ""
            DraftStore.shared.setPlanFeedback("", forTab: tab.id)
            planPresentation = .hidden(.closed)
            return
        }
        guard let pendingPlan else { return }
        switch decision {
        case .approve:
            session.approvePlan(pendingPlan)
            settledPlan = .init(toolUseID: pendingPlan.id, decision: .approved)
        case .reject:
            session.resolve(
                pendingPlan,
                with: .deny(message: PlanResolution.denialMessage(reason: planRejectionReason))
            )
            settledPlan = .init(toolUseID: pendingPlan.id, decision: .rejected)
        case .approveWithFeedback:
            session.approvePlan(pendingPlan, feedback: planRejectionReason)
            settledPlan = .init(toolUseID: pendingPlan.id, decision: .approved)
        }
        planRejectionReason = ""
        DraftStore.shared.setPlanFeedback("", forTab: tab.id)
        planPresentation = .hidden(.closed)
    }

    private func planDockBar(path: String?) -> some View {
        HStack(spacing: Spacing.xs) {
            // The whole row expands, so the target is the bar rather than just
            // the chevron; close stays a sibling so it isn't a nested button.
            Button {
                planPresentation = .expanded
            } label: {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "doc.text")
                        .emphasis(.secondary)
                    if let title = displayedPlanMarkdown.flatMap(PlanSummary.title(of:)) {
                        Text(title)
                            .lineLimit(1)
                        // Same size as the title, so the bar is the same
                        // height with or without one and the conversation
                        // above it never shifts. It yields its width first.
                        Text(path.map { ($0 as NSString).lastPathComponent } ?? "Proposed plan")
                            .lineLimit(1)
                            .emphasis(.secondary)
                            .layoutPriority(-1)
                    } else {
                        Text(path.map { ($0 as NSString).lastPathComponent } ?? "Proposed plan")
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up")
                        .emphasis(.secondary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Expand the plan")
            .accessibilityLabel("Expand the plan")
            .plumeID(AccessibilityID.planExpandButton)
        }
        .font(.callout)
        // The one leading edge the composer's text and the statusline's
        // first segment also sit on.
        .padding(.horizontal, dimensions.composerFieldInset)
        .padding(.vertical, dimensions.panelContentInset)
        .matchedGeometryEffect(id: Self.planZoomID, in: planZoom)
    }

    /// One id: only one plan surface is ever on screen.
    private static let planZoomID = "plan"

    private var planGlass: Glass {
        planTint.map { Glass.regular.tint($0) } ?? .regular
    }

    /// Seeded from the tab's last mount so a remounted chat's first frame
    /// insets its rows past the panel before the panel has measured.
    private var floatingPanelHeight: CGFloat {
        panelHeight ?? ChatPanelHeights.height(forTab: tab.id)
    }

    /// The conversation itself. Reached with only an optimistic message too,
    /// so the session facts below it fall back to an empty transcript — there
    /// is nothing on disk to read them from yet.
    private func conversationView(messages: [ChatMessage], linearLinks: [LinkedLinearIssue]) -> some View {
        let transcript = transcript ?? Transcript()
        let geometry = splitOpeningStep.map(sideInfoPaneGeometry(during:)) ?? sideInfoPaneGeometry
        let isSplitOpening = splitOpeningStep != nil
        return ChatMessageList(
            messages: messages,
            status: status,
            bottomPadding: dimensions.listBottomPadding,
            floatingPanelHeight: floatingPanelHeight,
            tabID: tab.id,
            redoContext: redoContext(transcript: transcript),
            onOpenPlan: hasPlan ? { openPlan() } : nil,
            topInset: geometry.chatTopInset,
            trailingReserve: geometry.chatTrailingReserve,
            isSplitOpening: isSplitOpening,
            topTrailingReserve: geometry.isPinned ? 0 : collapsedInfoPaneSize.width + geometry.trailingInset,
            sidePane: sideInfoPane(geometry: geometry, linearLinks: linearLinks),
            stage: surfaceStage,
            panelGlass: planGlass,
            commands: listCommands
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatHeight = $0 }
        .onPreferenceChange(InfoPaneShowsProgressSteps.self) { infoPaneShowsProgressSteps = $0 }
        .environment(\.chatSubagentOpener, subagentOpener)
        .environment(\.chatSessionDirectory, sessionDirectory)
        .environment(\.chatProposalBoard, proposalBoard)
        .environment(
            \.chatRepliesSentToParent,
            RepliesSentToParent(raw: tab.repliesSentToParentRaw).messageIDs(aliases: transcript.messageIDByReplyID)
        )
        .overlay(alignment: .bottom) {
            let reserve = geometry.chatTrailingReserve
            // Moves with the chat's own horizontal shift.
            if surfaceStage.mountsComposer {
                bottomChrome(transcript: transcript)
                    .padding(.trailing, reserve)
                    .animation(isSplitOpening || reduceMotion ? nil : .easeOut(duration: 0.22), value: reserve)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            let redraws = !sideInfoPaneGeometry(width: width)
                .drawsSame(as: sideInfoPaneGeometry(width: conversationWidth.value))
            conversationWidth.update(width, redraws: redraws)
            Self.lastConversationWidth = width
        }
        // Held while a split opens, so both ends of the reserve are decided
        // from the form the pane had before it.
        .onChange(of: isSplitOpening ? nil : geometry.isPinned) { _, isPinned in
            guard let isPinned, conversationWidth.value > 0, settings.infoPaneState == .expanded else { return }
            setShowsInfoPaneBeside(isPinned)
        }
    }

    private func setShowsInfoPaneBeside(_ shows: Bool) {
        showsInfoPaneBeside = shows
        Self.lastShowsInfoPaneBeside = shows
    }

    /// Pinning shows the pane beside the chat wherever it fits there, even
    /// inside the dead band where a narrowed window had closed it.
    private func pinInfoPane() {
        setShowsInfoPaneBeside(true)
        settings.infoPaneState = .expanded
    }

    private var sideInfoPaneGeometry: InfoPaneLayout.SideGeometry {
        sideInfoPaneGeometry(width: conversationWidth.observed)
    }

    /// Decided for the width the pane settles at, so the info pane changes
    /// form once. A pane that closes does so along with the split.
    private func sideInfoPaneGeometry(during step: SplitOpeningStep) -> InfoPaneLayout.SideGeometry {
        var geometry = sideInfoPaneGeometry(width: step.finalWidth)
        let start = sideInfoPaneGeometry(width: step.startWidth)
        geometry.chatTrailingReserve = start.chatTrailingReserve
            + (geometry.chatTrailingReserve - start.chatTrailingReserve) * step.progress
        if start.isPinned, !geometry.isPinned {
            geometry.paneWidth = start.paneWidth
            geometry.openness = 1 - step.progress
        }
        return geometry
    }

    private func sideInfoPaneGeometry(width: CGFloat) -> InfoPaneLayout.SideGeometry {
        InfoPaneLayout.side(
            width: width,
            gap: dimensions.panelInset,
            chatColumnWidth: dimensions.composerPanelWidth + dimensions.horizontalBleedPadding * 2,
            comfortableChatWidth: max(
                dimensions.comfortableContentWidth + chatEdgePadding,
                WindowMetrics.paneMinimumWidth
            ),
            paneWidth: settings.infoPaneWidth,
            state: settings.infoPaneState,
            wasShownBeside: showsInfoPaneBeside,
            collapsedHeight: collapsedInfoPaneSize.height
        )
    }

    /// Prose sits inside a bleed row, so it pays both rows' edge padding
    /// before it reaches its full measure.
    private var chatEdgePadding: CGFloat {
        (dimensions.horizontalEdgePadding + dimensions.horizontalBleedPadding) * 2
    }

    private func sideInfoPane(geometry: InfoPaneLayout.SideGeometry, linearLinks: [LinkedLinearIssue]) -> some View {
        InfoSidePane(
            facts: infoPaneFacts(linearLinks: linearLinks),
            glass: planGlass,
            geometry: geometry,
            maxPaneWidth: { sideInfoPaneGeometry(width: conversationWidth.value).maxPaneWidth },
            bottomInset: floatingPanelHeight,
            onCollapsedSize: { size in
                collapsedInfoPaneSize = size
                Self.lastCollapsedInfoPaneSize = size
            },
            onPin: pinInfoPane,
            onOpenSubagent: { openSubagentID = $0.id },
            onOpenBackgroundTask: tab.provider == .claudeCode ? { openBackgroundTask = $0 } : nil,
            onOpenPlan: openPlan,
            onOpenSideChat: { isSideChatShown = true },
            remoteControlSession: headlessSession,
            linearActions: linearActions,
            pullRequestActions: pullRequestActions,
            folderActions: folderActions,
            onSelectTab: { [task] in Self.selectTab(id: $0, from: task) }
        )
    }

    /// What the rollback and fork buttons in a reply's footer act on.
    ///
    /// Nil in Release, where nothing reads it: a context that changes with
    /// every message restages every mounted row.
    ///
    /// Nil unless a Claude Code headless session is live: the rewind rides
    /// that session's control plane, and a fork resumes the session id it has
    /// recorded.
    ///
    /// Read from the transcript rather than from the rendered messages, which
    /// also carry the optimistic first message. That one's id is Plume's own
    /// string, not a uuid the CLI has ever seen, and sending it as the last
    /// seen message is refused as `stale_target`.
    private func redoContext(transcript: Transcript) -> MessageRedoContext? {
        #if DEBUG
        guard claudeSession != nil,
              let lastSeenUserMessageID = transcript.messages.last(where: { $0.role == .user })?.id
        else { return nil }
        return MessageRedoContext(
            tabID: tab.id,
            lastSeenUserMessageID: lastSeenUserMessageID,
            parentByMessageID: transcript.parentByMessageID,
            transcriptMessageIDs: Set(transcript.messages.map(\.id)),
            rollbackTargetByReplyID: MessageRedoContext.rollbackTargets(in: transcript.messages),
            canFork: forkSessionID != nil,
            onFork: { target in forkToNewTab(droppingFrom: target) },
            abandonedCountByMessageID: transcript.abandonedBranches.mapValues(\.count)
        )
        #else
        return nil
        #endif
    }


    /// The session a fork would resume, and the directory it would spawn in.
    /// The tab has no session id until the CLI reports one, and a discarded
    /// conversation drops it until the replacement arrives.
    private var forkSessionID: String? {
        guard let sessionID = tab.agentSessionID, !sessionID.isEmpty,
              TabDirectoryStore.shared.directory(for: tab) != nil
        else { return nil }
        return sessionID
    }

    /// Opens the conversation again in a new tab, without `target` and
    /// everything after it, as a separate Claude Code session. Both
    /// conversations stay live: the CLI writes the fork to its own transcript
    /// and leaves the resumed one alone.
    ///
    /// The new session's id is minted here rather than read back afterwards,
    /// so the tab records it before the process exists.
    private func forkToNewTab(droppingFrom target: String) {
        // Checked before the tab exists: `AgentLauncher` returns without a
        // word when either is missing, which would leave a tab that never
        // starts and never says why.
        guard let resumeSessionID = forkSessionID,
              let transcript,
              // The CLI cuts after a row, and cutting at the target itself
              // would keep it, opening the fork on two user turns in a row.
              let cutAfter = transcript.parentByMessageID[target]
        else { return }
        let newSessionID = UUID().uuidString.lowercased()
        let newTab = Self.prepareFork(
            from: tab, in: task, resumeSessionID: resumeSessionID, newSessionID: newSessionID, context: modelContext
        )
        // The fork writes no transcript until its first turn, so it opens on
        // the conversation it was cut from rather than on an empty tab.
        InheritedForkHistory.shared.adopt(from: transcript, cutBefore: target, tabID: newTab.id)
        AgentLauncher.launch(
            blocks: [],
            task: task,
            tab: newTab,
            resumeSessionID: resumeSessionID,
            fork: HeadlessCommand.Fork(
                newSessionID: newSessionID,
                cutAfterMessageUUID: cutAfter
            )
        )
    }

    static func prepareFork(
        from tab: TaskTab, in task: WorkTask, resumeSessionID: String, newSessionID: String, context modelContext: ModelContext
    ) -> TaskTab {
        let newTab = TaskStore.addTab(to: task, kind: .agent, provider: tab.provider, pane: tab.paneIndex, in: modelContext)
        newTab.workspace = TabDirectoryStore.shared.currentWorkspace(of: tab)
        newTab.transport = .headless
        newTab.inheritMove(from: tab, parentSessionID: resumeSessionID, forkSessionID: newSessionID)
        // A freshly minted id has no transcript to search for yet.
        AgentLauncher.recordSessionID(newSessionID, on: newTab) {
            SessionJSONLReader.transcriptPath(workingDirectory: $0, sessionID: $1)
        }
        newTab.model = tab.model
        newTab.isModelUserChosen = tab.isModelUserChosen
        newTab.permissionMode = tab.permissionMode
        newTab.effort = tab.effort
        newTab.isEffortUserChosen = tab.isEffortUserChosen
        newTab.additionalDirectories = tab.additionalDirectories
        newTab.integrationsData = tab.integrationsData
        try? modelContext.save()
        return newTab
    }

    /// The composer stays mounted once a session exists, disabled rather than
    /// removed: dropping it left a gap between sending the first message and
    /// the first line of transcript arriving.
    private func emptyState(isComposerEnabled: Bool) -> some View {
        CenteredScrollView {
            emptyStateContent(isComposerEnabled: isComposerEnabled)
        }
        // The composer sits outside the scroll, as it does over a
        // conversation. Taken as a safe area rather than an overlay so the
        // scroll view shortens by the same amount it insets — an overlay plus
        // padding makes the content taller than the viewport by the
        // composer's height, and the screen then scrolls with room to spare.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if surfaceStage.mountsComposer {
                VStack(spacing: dimensions.panelContentInset) {
                    RestartRefusalToast(tabID: tab.id)
                        .listItemPadding(vertical: false)
                    VStack(spacing: 0) {
                        QueuedMessageStack(
                            items: queuedMessageItems,
                            maxHeight: QueuedMessageStack.maxHeight(
                                inChatOfHeight: chatHeight, composerHeight: composerHeight
                            ),
                            bottomSpacing: dimensions.panelContentInset
                        )
                        .listItemPadding(bleed: true, vertical: false)
                        emptyStateComposer(isComposerEnabled: isComposerEnabled)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatHeight = $0 }
    }

    private func emptyStateComposer(isComposerEnabled: Bool) -> some View {
        let progress = composerProgress(paneShowsSteps: false)
        return GlassEffectContainer {
            VStack(spacing: 0) {
                if let progress {
                    progress
                    Divider()
                }
                ChatComposer(
                    task: task,
                    tab: tab,
                    isVisible: isVisible,
                    isFocused: isFocused,
                    hasContentAbove: progress != nil,
                    editQueuedMessageIndex: $editQueuedMessageIndex,
                    withdrawnMessageToEdit: $withdrawnMessageToEdit,
                    sendNowRequested: $sendNowRequested,
                    onLaunch: { [pendingFirstMessages, tabID = tab.id] in
                        pendingFirstMessages.set(OptimisticFirstMessage(text: $0), forTab: tabID)
                    }
                )
                .disabled(!isComposerEnabled)
            }
            .animation(reduceMotion ? nil : InfoPaneLayout.sectionAnimation, value: progress != nil)
            .glassEffect(planGlass, in: .rect(cornerRadius: dimensions.panelCornerRadius))
            .composerPanelColumn()
            .padding(.bottom, dimensions.panelInset)
        }
    }

    private func emptyStateContent(isComposerEnabled: Bool) -> some View {
        VStack(spacing: Spacing.s) {
            Spacer()
            // The composer's own column, so the sentence is as wide as the
            // panel below it and shares its leading edge rather than running
            // the width of the pane.
            VStack(alignment: .leading, spacing: dimensions.inlineClauseSpacing) {
                // Sized by the sentence's own font, like the folder and
                // worktree marks below it.
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(typography.headline.font)
                    .imageScale(.large)
                    .emphasis(.secondary)
                if isComposerEnabled {
                    workspaceChoice
                    if FolderEditingPolicy.canEdit(provider: tab.provider, transport: tab.transport) {
                        EmptyStateFolders(tab: tab)
                            .padding(.top, dimensions.inlineClauseSpacing)
                    }
                } else {
                    Text("Waiting for the first message…")
                        .font(.title2)
                        .emphasis(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, dimensions.composerFieldInset)
            .composerPanelColumn()
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    /// Where the agent will run, written as the empty state's own sentence
    /// rather than as a statusline chip. Before the first message this is the
    /// decision the screen is about, and the statusline drops its copy for
    /// that reason — see `emptyState`.
    private var workspaceChoice: some View {
        WorkspacePickerView(
            tab: tab,
            isEditable: true,
            branchWidth: .natural,
            prominence: .inline,
            state: GitStateStore.shared.state(for: gitDirectory),
            stateDirectory: gitDirectory,
            // Only before the first message: once a session exists, the tab
            // has the conversation it is going to have.
            resumeAction: canResume ? { resumeSheetShown = true } : nil
        )
        .font(typography.headline.font)
        .emphasis(.primary)
        .plumeID(AccessibilityID.composerWorkspacePicker)
    }

    private func reconnectAgent() {
        AgentLauncher.relaunchHeadless(task: task, tab: tab)
    }

    private func agentErrorState(_ message: String) -> some View {
        VStack(spacing: Spacing.s) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
                .foregroundStyle(colors.danger)
            Text("\(tab.provider.displayName) couldn't start")
                .font(.headline)
            Text(message)
                .font(.callout)
                .emphasis(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 480)
            heldMessagesNotice
            Button("Retry") {
                reconnectAgent()
            }
            .plumeID(AccessibilityID.chatStartFailureRetry, invoke: reconnectAgent)
            Button("New \(tab.provider.displayName) Tab") {
                TaskStore.addTab(to: task, kind: .agent, provider: tab.provider, pane: tab.paneIndex, in: modelContext)
            }
            .help("Start a separate conversation and keep this tab available to retry")
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Shown instead of the composer when `AgentLauncher` refused to spawn
    /// because Claude Code has not been told to trust this directory. The
    /// headless transport can't surface the real folder-trust prompt, so the
    /// user grants trust here or answers the prompt in a terminal tab.
    private func untrustedDirectoryState(path: String) -> some View {
        VStack(spacing: Spacing.s) {
            Spacer()
            Image(systemName: "lock.trianglebadge.exclamationmark")
                .font(.system(size: 28))
                .emphasis(.secondary)
            Text("This directory isn't trusted")
                .font(.headline)
            Text("Claude Code needs to ask about \((path as NSString).lastPathComponent) before it can run there, and this chat can't show that prompt.")
                .font(.callout)
                .emphasis(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            heldMessagesNotice
            TrustFolderActions(
                path: path, onTrusted: relaunchAfterTrust, onOpenTerminal: openTerminalTab, onRetry: relaunchAfterTrust
            )
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Shown when the headless process died before writing any transcript, so
    /// there is no conversation to put a notice inside. The reason is the
    /// process's own last stderr line, which is the only account of what
    /// happened.
    private func startFailureState(_ failure: ChatStartFailure) -> some View {
        VStack(spacing: Spacing.s) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
                .emphasis(.secondary)
            Text(failure.title)
                .font(.headline)
            if failure.remedy == .startNewChat {
                missingChatExplanation(failure.detail ?? "")
            } else if let detail = failure.detail {
                ChatNoticeRow(notice: ChatNotice(kind: .error, title: detail, detail: nil))
                    .frame(maxWidth: 420)
            }
            if failure.remedy == .redoInstead {
                Text("Roll back to that reply in this conversation instead — it rewinds in place and doesn't need the flag this fork asked for.")
                    .font(.callout)
                    .emphasis(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            if failure.remedy == .installCLI {
                Text("\(AppIdentity.displayName) runs \(tab.provider.displayName) through your login shell. Install \(tab.provider.displayName), or make sure it's on the PATH your shell profile sets.")
                    .font(.callout)
                    .emphasis(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            if !failure.replacesConversation { heldMessagesNotice }
            HStack(spacing: Spacing.s) {
                // The CLI would usually refuse the fork again, so this offers
                // to drop the empty fork tab instead.
                if failure.replacesInheritedHistory {
                    Button("Close This Tab") {
                        TaskStore.closeTab(tab, in: modelContext)
                    }
                    .buttonStyle(.borderedProminent)
                    .plumeID(AccessibilityID.chatForkFailureCloseTab)
                } else if failure.remedy == .startNewChat {
                    Button("Start New Chat", action: startNewChat)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(isFocused ? .defaultAction : nil)
                        .plumeID(AccessibilityID.chatStartNewChatButton, invoke: startNewChat)
                } else if case let .trustDirectory(path) = failure.remedy {
                    TrustFolderActions(
                        path: path,
                        onTrusted: relaunchAfterTrust,
                        onOpenTerminal: openTerminalTab,
                        onRetry: relaunchAfterTrust
                    )
                } else {
                    FailedStartButtonLayout { startFailureRetryButtons(failure) }
                }
            }
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func startFailureRetryButtons(_ failure: ChatStartFailure) -> some View {
        Button("Try Again", action: retryAfterStartFailure)
            .buttonStyle(.borderedProminent)
            .plumeID(AccessibilityID.chatStartFailureRetry, invoke: retryAfterStartFailure)
        if failure.offersNewChat {
            Button("Start New Chat", action: startNewChat)
                .plumeID(AccessibilityID.chatStartNewChatButton, invoke: startNewChat)
        }
        Button("Open Terminal Tab") {
            TaskStore.addTab(to: task, kind: .terminal, pane: tab.paneIndex, in: modelContext)
        }
        .plumeID(AccessibilityID.chatTrustOpenTerminal)
    }

    @ViewBuilder
    private func missingChatExplanation(_ detail: String) -> some View {
        Text(detail)
            .font(.callout)
            .emphasis(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
        let unsent = TaskStore.unsentContent(of: tab)
        if !unsent.text.isEmpty || !unsent.images.isEmpty {
            Text(ChatStartFailure.unsentNotice)
                .font(.callout)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
                .plumeID(AccessibilityID.chatUnsentNotice, value: ChatStartFailure.unsentNotice)
        }
    }

    private func startNewChat() {
        if TaskStore.newChatDeletesHistory(of: tab) {
            isConfirmingNewChat = true
        } else {
            TaskStore.startNewChat(tab)
        }
    }

    /// Relaunches the way Reconnect does, which sends what the refused launch
    /// was holding. With nothing to send or resume, the tab returns to its
    /// empty state. The trust write is slow enough for the tab to close or
    /// recover meanwhile, so this checks it still needs the retry.
    private func relaunchAfterTrust() {
        guard !tab.isDeleted, tab.task != nil, isRefusedForTrust else { return }
        guard tab.agentSessionID?.isEmpty == false else {
            retryAfterStartFailure()
            return
        }
        AgentLauncher.relaunchHeadless(task: tab.task ?? task, tab: tab)
    }

    private var isRefusedForTrust: Bool {
        if untrustedPath != nil { return true }
        if case .trustDirectory = headlessSession?.startFailure?.remedy { return true }
        return false
    }

    private func openTerminalTab() {
        TaskStore.addTab(to: task, kind: .terminal, pane: tab.paneIndex, in: modelContext)
    }

    private func retryAfterStartFailure() {
        AgentLauncher.retryFailedStart(task: tab.task ?? task, tab: tab)
    }

    private var heldNotice: String? {
        guard let headlessSession, headlessSession.hasExited else { return nil }
        return ChatStartFailure.heldNotice(
            for: AgentLauncher.queue(of: headlessSession),
            offersNewChat: headlessSession.startFailure?.offersNewChat == true
        )
    }

    @ViewBuilder
    private var heldMessagesNotice: some View {
        if let heldNotice {
            Text(heldNotice)
                .font(.callout)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
                .plumeID(AccessibilityID.chatHeldNotice, value: heldNotice)
        }
    }

    /// The terminal transport gets both watches from `MainWindow`'s hook
    /// callback; headless has no hooks, so this is the only place a headless
    /// tab's transcript path is known and both watches must start here.
    private func registerWatchIfNeeded() {
        guard let path = tab.sessionJSONLPath, !path.isEmpty else { return }
        TranscriptStore.shared.watch(tabID: tab.id, transcriptPath: path)
        // The store may have followed the session to another project
        // directory while this view was unmounted.
        let watched = TranscriptStore.shared.watchedPath(forTab: tab.id) ?? path
        AgentTitleMonitor.shared.watch(tabID: tab.id, transcriptPath: watched)
    }

    private func releaseGitDirectory() {
        guard let gitDirectory else { return }
        GitStateStore.shared.release(gitDirectory)
    }

    private func updateGitWatch(previous: String?, current: String?) {
        if let previous { GitStateStore.shared.release(previous) }
        if let current { GitStateStore.shared.watch(current) }
    }

    private func persistContextWindow(_ window: Int?) {
        guard let window, tab.contextWindowTokens != window else { return }
        tab.contextWindowTokens = window
    }

    private func persistPermissionMode(_ mode: PermissionMode?) {
        guard tab.provider == .claudeCode, let mode, tab.permissionMode != mode else { return }
        tab.permissionMode = mode
    }

    private var acceptsImageAttachments: Bool {
        guard tab.transport == .headless else { return false }
        if let antigravity = headlessSession as? AntigravitySession,
           antigravity.isReady,
           !antigravity.supportsImages {
            return false
        }
        return true
    }

    private func persistAntigravityModePreset(_ preset: AgentPermissionPreset?) {
        guard tab.provider == .antigravity, let preset, tab.permissionModeRaw != preset.id else { return }
        tab.permissionModeRaw = preset.id
    }

    private func persistModel(_ model: AgentModel?) {
        guard !tab.isModelUserChosen, let model, tab.model != model else { return }
        tab.model = model
    }

    private func persistEffort(_ effort: AgentEffort?) {
        if let claude = headlessSession as? HeadlessSession {
            AgentLauncher.persistEffort(of: claude, to: tab)
            return
        }
        guard let effort, tab.effort != effort else { return }
        tab.effort = effort
    }

    private func handlePlanPathChange(_ path: String?) {
        if path == nil { planPresentation = .hidden(.closed) }
    }

    private func presentPendingPlan(_ id: String?) {
        guard id != nil else { return }
        settledPlan = nil
        if planPresentation != .expanded { planPresentation = .expanded }
    }

    /// Storing the ID is the whole resume: both transports watch
    /// `tab.agentSessionID` and launch `claude --resume` from it.
    private func resume(_ session: StoredSession) {
        if tab.agentSessionID != session.sessionID {
            TitleStore.shared.beginNewConversation(forTab: tab.id)
        }
        tab.agentSessionID = session.sessionID
        tab.sessionJSONLPath = tab.provider == .claudeCode ? session.transcriptPath : nil
    }

    /// The TUI path learns these from hook events; headless has no hooks, so
    /// the stream's own `session_id` is the only source. Persisted so resume
    /// survives an app restart and so the chat has a transcript to read.
    private func persistHeadlessSessionID(_ sessionID: String?) {
        guard let sessionID, !sessionID.isEmpty, tab.agentSessionID != sessionID else { return }
        AgentLauncher.recordSessionID(sessionID, on: tab)
    }

}

/// A command-mode command still running, sitting where a queued message
/// would: its output becomes the next message once it finishes. Cancelling
/// kills it and sends nothing.
/// A `!` command while it runs.
///
/// Mirrors the chat's own `ShellCommandRow` — the command over what it
/// printed, joined as one shape — so the same command reads the same before
/// and after it lands in the transcript. In glass rather than a flat surface,
/// like the queued messages beside it, because this has not been sent yet.
///
/// Only the newest line of output shows. The point is to watch something long
/// make progress, not to read its output here; the whole of it goes to the
/// agent when the run finishes, and the chip gives way to the transcript.
private struct CommandRunChip: View, ThemedView {
    @Environment(\.theme) var theme

    let run: CommandModeRuns.Run
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            commandLine
            if !run.latestOutput.isEmpty {
                outputPreview
            }
        }
        .padding(Spacing.s)
        .glassEffect(Glass.regular.tint(colors.surfaceTint), in: .rect(cornerRadius: CornerRadius.large))
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var commandLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            status
            Text(run.command)
                .font(typography.body.font.monospaced())
                .lineSpacing(typography.body.lineSpacing)
                .lineLimit(commandLineLimit)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .emphasis(.secondary)
            }
            .buttonStyle(.plain)
            .help(run.isQueued ? "Discard this command's output" : "Stop this command")
            .accessibilityLabel(run.isQueued ? "Discard command output" : "Stop command")
        }
    }

    /// Working while it runs, then a clock: the command is done and what it
    /// printed is waiting for the agent to be free to take it.
    @ViewBuilder
    private var status: some View {
        if run.isQueued {
            Image(systemName: "clock")
                .font(typography.caption.font)
                .emphasis(.secondary)
                .help("Finished — waiting to send its output to the agent")
        } else {
            WorkingEllipsis(color: colors.activity)
                .font(typography.caption.font)
        }
    }

    /// Four lines of the command, truncated past that. A heredoc or a long
    /// pipeline would otherwise push the composer down the window, and the
    /// chip is a progress indicator rather than somewhere to read a script.
    /// A cap rather than a height: a one-line command takes one line.
    private let commandLineLimit = 4

    /// One line, monospaced and dimmed, so a command that prints steadily
    /// shows movement without the chip growing.
    private var outputPreview: some View {
        Text(run.latestOutput)
            .font(typography.caption.font.monospaced())
            .emphasis(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, Spacing.xs)
    }
}
