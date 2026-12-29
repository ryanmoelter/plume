import Foundation
import os

/// One Codex conversation, driving a tab.
///
/// The counterpart to `HeadlessSession`: same job, different protocol. Holds
/// the app-server client, the live turn state the chat renders, and the
/// approvals waiting on the user. See `docs/codex-protocol.md`.
@MainActor
@Observable
final class CodexSession: AgentSession, SideQuestionSession {
    /// Permission profiles and the rest of the v2 thread surface are gated
    /// behind this negotiated capability in current Codex releases.
    static let initializeCapabilities: JSONValue = .object([
        "experimentalApi": .bool(true),
        "optOutNotificationMethods": .array(
            CodexCommand.ignoredNotifications.map(JSONValue.string)
        )
    ])

    static var initializeParameters: JSONValue {
        .object([
            "clientInfo": .object([
                "name": .string("Plume"),
                "title": .string(AppIdentity.displayName),
                "version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")
            ]),
            "capabilities": initializeCapabilities
        ])
    }

    let tabID: UUID
    var taskID: UUID
    var processIdentifier: Int32? { client.processIdentifier }
    private var hasUserSubmitted = false
    @ObservationIgnored var titleContextProvider: ((UUID) -> (transport: AgentTransport, userTaskName: String?)?)?
    @ObservationIgnored private var generateTitle: CodexTitleGenerator.Generate
    @ObservationIgnored private var titleTask: Task<Void, Never>?
    private var titleRequester = SessionTitleRequester()
    private var openingMessage: String?
    private var hasServerTitle = false
    private var serverTitle: String?
    private var titleRevision = 0

    private(set) var sessionID: String?
    private(set) var turnProgress: CodexTurnProgress?
    #if DEBUG
    func seedTurnProgress(completed: Bool) {
        contextWindow = 200_000
        contextUsedTokens = 42_000
        turnProgress = CodexTurnProgress(plan: [
            .object(["step": .string("Read the requirements"), "status": .string("completed")]),
            .object(["step": .string("Implement the change"), "status": .string(completed ? "completed" : "inProgress")]),
            .object(["step": .string("Verify the result"), "status": .string(completed ? "completed" : "pending")])
        ])
    }
    #endif

    private(set) var isWorking = false {
        didSet {
            guard !isWorking else { return }
            turnProgress = nil
            turnFailure = nil
        }
    }
    private(set) var hasExited = false
    private(set) var exitStatus: Int32?
    private(set) var pendingPermissions: [PendingPermission] = []
    private(set) var streamingText = ""
    private(set) var streamingThinking = ""
    private(set) var rateLimit: RateLimitInfo?
    private var accountRateLimits = CodexRateLimits()
    var quotaWindows: [CodexQuotaWindow] { CodexQuotaStore.shared.windows }
    private var queuePaused = false
    /// Set by `sendNow`, so the next turn to go out is the whole queue as one.
    private var sendsQueueAsOneTurn = false
    private var selectedPermissionProfile: String?
    private var detachedProcesses: CodexDetachedProcessMonitor?
    @ObservationIgnored var onAdoptDirectories: (([String]) -> Void)?
    @ObservationIgnored var declinedDirectories: (() -> [String])?
    private(set) var launchDirectory: String?
    private(set) var appliedAdditionalDirectories: [String] = []
    private var additionalDirectories: [String] = []
    private var childNotesDirectories: [String] = []
    private var replacesWorkspaceRoots = false
    private var supportsWorkspaceRoots = false
    var hasPendingAdditionalDirectories: Bool {
        Set(additionalDirectories) != Set(appliedAdditionalDirectories)
    }

    func setAdditionalDirectories(_ paths: [String]) {
        additionalDirectories = AdditionalDirectories.list(paths, excluding: launchDirectory)
            .filter { !childNotesDirectories.contains($0) }
        replacesWorkspaceRoots = true
    }

    private func workspaceRoots(_ paths: [String]) -> JSONValue {
        let required = [launchDirectory].compactMap { $0 } + childNotesDirectories
        return .array(AdditionalDirectories.list(required + paths, excluding: nil).map(JSONValue.string))
    }
    /// Codex reports tokens, never dollars.
    let sessionCostUSD: Double? = nil
    private(set) var contextWindow: Int?
    private(set) var contextUsedTokens: Int?
    var nominalContextWindow: Int? { nil }
    /// Codex has no slash-command catalog. The composer separately discovers
    /// skills and completes their native `$name` references.
    let slashCommands: [SlashCommand] = []
    var startFailure: ChatStartFailure? {
        guard hasExited else { return nil }
        if hasActiveWriterConflict {
            return ChatStartFailure(title: "This conversation is open elsewhere", detail: lastError, remedy: .retry)
        }
        // An unsolicited app-server exit is a disconnect even at status zero.
        return ChatStartFailure.classify(error: lastError, exitStatus: exitStatus == 0 ? nil : exitStatus, provider: .codex)
    }

    private(set) var lastError: String?
    private(set) var hasActiveWriterConflict = false
    private var requestedResumeThreadID: String?
    private(set) var permissionMode: PermissionMode?
    private(set) var model: AgentModel?
    private(set) var effort: AgentEffort?
    private(set) var collaborationMode: CodexCollaborationMode = .default
    private(set) var hasReportedModeAndModel = false
    private(set) var queue: [QueuedMessage] = []
    var queuedMessages: [[UserContentBlock]] { queue.map(\.display) }
    var queuedMessageIDs: [UUID] { queue.map(\.id) }
    var queueWithdrawals = QueueWithdrawals()
    private(set) var sentMessages: [OptimisticSentMessage] = []
    /// The sent message whose `turn/start` has not reported its turn id yet.
    @ObservationIgnored private var turnStartMessageID: String?
    var unreadHostMessages: [HostMessage] { queue.flatMap { $0.parts.hosts } }
    var hasPendingParentBrief: Bool { !hasExited && !isReady && unreadHostMessages.contains(where: \.isFromParent) }
    private(set) var workingSince: Date?
    @ObservationIgnored var onTurnFinished: ((AgentTurnOutcome) -> Void)?
    @ObservationIgnored var onHostMessagesReturned: (([HostMessage], HostMessageReturn) -> Void)?
    /// Handed the messages the turn ended without taking, before it reports.
    @ObservationIgnored var onHostMessagesMissedTurn: (([HostMessage]) -> Void)?
    /// Told when host messages, preambles included, reach app-server.
    @ObservationIgnored var onHostMessagesWritten: (([HostMessage]) -> Void)?
    @ObservationIgnored var onThreadAdopted: ((String) -> Void)?
    private var activeHosts: [HostMessage] = []
    private var finalReply: String?
    private var finalReplyID: String?
    /// A note nobody asked for arrived after the turn's work was done, so
    /// `finalReply` stays the turn's report instead of the answer to the note.
    private var keepsFinalReply = false
    private var hasUsedToolSinceFinalReply = false
    /// The current turn's tool calls whose result the model has yet to read.
    private var openToolItemIDs: Set<String> = []
    /// Host messages for the running turn, until Codex takes them.
    @ObservationIgnored private(set) var hostMessagesAwaitingToolCall: [HostMessage] = []
    /// The one of them Codex is deciding on. A turn that ends meanwhile leaves
    /// it to the reply, which alone says whether Codex took it.
    @ObservationIgnored private var hostMessageBeingSteered: HostMessage?
    /// The user interrupted the running turn, which has yet to end.
    private var isStopping = false

    let supportsPlanApproval = true
    let supportsSteering = true
    private(set) var isSteering = false
    var canSteer: Bool {
        isWorking && currentTurnID != nil && sessionID != nil && !isSteering && !hasExited && turnFailure == nil
    }
    private(set) var planProposal: CodexItemStore.PlanProposal?

    private(set) var asyncQuestions: [CodexAsyncQuestion] = []
    @ObservationIgnored private var seenAsyncQuestionIDs: Set<String> = []
    private var answeringAsyncQuestionIDs: Set<String> = []

    private(set) var sideQuestions: [SideQuestion] = []
    private var dismissedSideQuestionID: String?
    @ObservationIgnored private var sideQuestionTasks: [String: Task<Void, Never>] = [:]

    var chippedSideQuestion: SideQuestion? {
        guard let question = sideQuestions.last, question.id != dismissedSideQuestionID else { return nil }
        return question
    }

    func dismissChippedSideQuestion() {
        dismissedSideQuestionID = sideQuestions.last?.id
    }

    private var pendingCompact: UUID?
    @ObservationIgnored private var handshakeTask: Task<Void, Never>?

    var compactAvailability: CompactAction.Availability {
        guard isReady, !hasExited, sessionID != nil else {
            return .unavailable(reason: "Connect this chat before compacting.")
        }
        guard !isWorking, currentTurnID == nil, pendingTurnStartSequence == nil, pendingCompact == nil,
              queue.isEmpty else { return .unavailable(reason: "Wait for the current turn and queue to finish.") }
        return .available
    }

    func compact() async -> String? {
        if case .unavailable(let reason) = compactAvailability { return reason }
        guard let sessionID else { return "Connect this chat before compacting." }
        let request = UUID()
        pendingCompact = request
        lastError = nil
        do {
            _ = try await client.send("thread/compact/start", .object(["threadId": .string(sessionID)]))
            return nil
        } catch {
            let message = "Couldn’t compact this chat: \(error.localizedDescription)"
            if pendingCompact == request {
                pendingCompact = nil
                lastError = message
                flushQueue()
            }
            return message
        }
    }

    func askSideQuestion(_ question: String, threadID: String) async -> String? {
        if !isReady { await handshakeTask?.value }
        guard isReady, !hasExited, sessionID == threadID else {
            return "Couldn’t reconnect to this conversation."
        }
        guard sideQuestionTasks.count < 3 else { return "Three side questions are already running." }
        let id = UUID().uuidString
        sideQuestions.append(SideQuestion(id: id, question: question, askedAt: .now, state: .running,
                                          contextLabel: "Completed turns"))
        let liveTurnID = currentTurnID
        let read = Task { [weak self, client] in
            do {
                let result = try await client.readSideQuestionTurns(threadID: threadID)
                guard !Task.isCancelled else { return }
                guard let turns = result["data"]?.arrayValue else {
                    self?.finishSideQuestion(id, state: .failed("Couldn’t read completed turns."))
                    return
                }
                guard let prompt = CodexSideQuestion.prompt(question: question, turns: turns, excluding: liveTurnID) else {
                    self?.finishSideQuestion(id, state: .failed("No completed turns with text are available yet."))
                    return
                }
                self?.sideQuestionTasks[id] = Task { [weak self] in
                    let answer = await CodexEphemeralInference.generate(.sideQuestion(prompt))
                    guard !Task.isCancelled else { return }
                    self?.finishSideQuestion(id, state: answer.map(SideQuestion.State.answered)
                        ?? .failed("Codex couldn’t answer the side question. Try again."))
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = error is CodexAppServerClient.SideQuestionHistoryTimeout
                    ? "Reading completed turns timed out." : "Couldn’t read completed turns."
                self?.finishSideQuestion(id, state: .failed(message))
            }
        }
        sideQuestionTasks[id] = read
        await read.value
        if hasExited { return "Codex disconnected." }
        if case .failed(let reason)? = sideQuestions.first(where: { $0.id == id })?.state { return reason }
        return nil
    }

    func cancelSideQuestion(_ id: String) {
        guard let task = sideQuestionTasks[id] else { return }
        task.cancel()
        finishSideQuestion(id, state: .failed("Canceled."))
    }

    private func finishSideQuestion(_ id: String, state: SideQuestion.State) {
        sideQuestionTasks[id] = nil
        guard let index = sideQuestions.firstIndex(where: { $0.id == id }) else { return }
        sideQuestions[index].state = state
        if case .answered = state { sideQuestions[index].answeredAt = .now }
    }

    private func cancelSideQuestions() {
        for id in Array(sideQuestionTasks.keys) { cancelSideQuestion(id) }
    }

    private let client: CodexAppServerClient
    private let standaloneRemoteControl: CodexRemoteControl?
    var remoteControl: CodexRemoteControl { client.sharedRemoteControl ?? standaloneRemoteControl! }
    /// Headless Codex tabs share a host and its remote-control state.
    var effectiveRemoteControl: CodexRemoteControl {
        CodexRemoteControlLease.shared.owner ?? remoteControl
    }
    var isRemotelyControlled: Bool { !hasExited && remoteControl.isAvailableForRemoteAccess }
    /// A thread id is published as soon as start/resume answers so the model
    /// can persist it, but user turns wait until authoritative history has
    /// finished merging.
    private var isReady = false
    private var hasStartedHandshake = false
    /// From launch until the handshake has merged the thread's history,
    /// whether or not that load succeeded.
    private(set) var isLoadingHistory = false
    private var allowsPlumeTools = false
    @ObservationIgnored var childSessionTools: CodexChildSessionTools?
    @ObservationIgnored var agentTools: CodexAgentTools?
    @ObservationIgnored var userMessagePreamble: (() -> HostMessage?)?
    /// Told in its place for a plan or question the user answered with a click alone.
    @ObservationIgnored var onAnsweredWithoutTyping: (() -> Void)?
    @ObservationIgnored private var runningChildTools: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var childToolApprovals: [String: PlumeToolRun] = [:]
    @ObservationIgnored private var pendingOffers: Set<String> = []

    /// What a turn Plume started runs under.
    private struct TurnSettings {
        let turnID: String
        let settings: CodexAgentTools.CallerSettings
    }
    /// Only `finishTurnStart` sets it, and `runningSettings(forTurn:)` is the only way to read it.
    private var turnSettings: TurnSettings?
    /// Every turn ID Codex has named. Codex can add a `turn/start` to one of
    /// these turns, which then keeps its own settings.
    @ObservationIgnored private var knownTurnIDs: Set<String> = []
    private var approvalPolicy: JSONValue?
    private var approvalsReviewer: String?

    private var selectedSettings: CodexAgentTools.CallerSettings {
        .init(
            profile: selectedPermissionProfile, approvalPolicy: approvalPolicy, approvalsReviewer: approvalsReviewer,
            isPlanning: collaborationMode == .plan
        )
    }

    /// Nil when Plume doesn't know them: another client started the turn, or
    /// Codex hasn't answered Plume's `turn/start` yet.
    private func runningSettings(forTurn turnID: String?) -> CodexAgentTools.CallerSettings? {
        guard let turnSettings, turnSettings.turnID == turnID else { return nil }
        return turnSettings.settings
    }

    /// The selected settings and the running turn's. Nil stands for ones Plume doesn't know.
    var settingsInUse: [CodexAgentTools.CallerSettings?] {
        [selectedSettings] + (isWorking ? [runningSettings(forTurn: currentTurnID)] : [])
    }

    var permissionProfilesInUse: [String?] { settingsInUse.map { $0?.profile } }

    /// Whether the running and the selected settings both let this agent
    /// message one with any access, without a card.
    var messagesAnyAgentUnasked: Bool {
        let running = isWorking ? runningSettings(forTurn: currentTurnID) : selectedSettings
        return !hasExited && CodexAgentTools.messageGate(running: running, selected: selectedSettings) == .allow
    }

    /// A Plume tool call that waits for the user, or is about to run.
    private struct PlumeToolRun {
        let declinedText: String
        /// Passed whether the user approved the call.
        let run: (Bool) async -> PlumeMCPServer.ToolResult

        /// What the agent reads when the user denies the call.
        func declinedText(denial: String) -> String {
            ChildSessionFormats.declined(declinedText, denial: denial)
        }
    }

    var childSessionCollaborationMode: CodexCollaborationMode {
        runningSettings(forTurn: currentTurnID)?.isPlanning == true ? .plan : collaborationMode
    }
    private var nextTurnStartSequence = 0
    private var pendingTurnStartSequence: Int?
    /// `turn/interrupt` is addressed to a specific turn, so the id from
    /// `turn/started` has to be kept.
    private var currentTurnID: String? {
        didSet {
            if oldValue != currentTurnID {
                turnProgress = nil
                if currentTurnID != nil { seenAsyncQuestionIDs.removeAll() }
            }
        }
    }

    /// A turn's final `error`. Codex still counts the turn as active until its
    /// `turn/completed`, and would add a `turn/start` sent before that to it.
    private struct TurnFailure {
        let turnID: String?
        let message: String?
    }
    private var turnFailure: TurnFailure? {
        didSet { if turnFailure == nil { cancelFailedTurnTimeout() } }
    }
    static let failedTurnTimeout: Duration = .seconds(10)
    @ObservationIgnored var failedTurnScheduler: any TimeoutScheduler = DispatchTimeoutScheduler()
    @ObservationIgnored private var pendingFailedTurnTimeout: (@Sendable () -> Void)?
    /// Failed turns Plume ended itself because their `turn/completed` didn't
    /// come. One that came while a `turn/start` waited for its ID is kept as
    /// the value, in case that start was added to the same turn.
    private var turnsEndedByTimeout: [String: JSONValue?] = [:]
    /// The composer reports work as soon as `turn/start` is written, before
    /// either source of the turn id may have arrived. Remember an interrupt
    /// requested in that window and deliver it once the id is known.
    private var interruptRequested = false
    /// Approval requests are answered by the ID that carried them.
    private var permissionRequestIDs: [String: CodexRPC.RequestID] = [:]
    private var permissionKinds: [String: PermissionRequestKind] = [:]
    private var deferredInbound: [DeferredInbound] = []
    private var knownChildThreadIDs: Set<String> = []
    private var unrelatedThreadIDs: Set<String> = []
    private var foreignInbound: [String: [DeferredInbound]] = [:]
    private var ancestryReads: [String: Task<Void, Never>] = [:]

    private enum DeferredInbound {
        case notification(String, JSONValue)
        case request(CodexRPC.RequestID, String, JSONValue)
    }

    private enum PermissionRequestKind {
        case decision
        case permissions(JSONValue)
        case question
    }

    private struct ChildFileChangeKey: Hashable {
        let threadID: String
        let turnID: String
        let itemID: String
    }

    /// Child transcripts stay out of the root chat. File changes are retained
    /// only because a later child approval request needs to show its patch.
    private var childFileChanges: [ChildFileChangeKey: JSONValue] = [:]
    private var childHydrations: [String: Task<Void, Never>] = [:]
    private var attemptedChildHydrations: Set<String> = []
    private var failedChildHydrations: Set<String> = []
    static let childStatusCheckInterval: Duration = .seconds(15)
    @ObservationIgnored var childStatusScheduler: any TimeoutScheduler = DispatchTimeoutScheduler()
    @ObservationIgnored private var pendingChildStatusCheck: (@Sendable () -> Void)?
    @ObservationIgnored private var childStatusCheck: Task<Void, Never>?

    let itemStore: CodexItemStore

    init(tabID: UUID, taskID: UUID, initialEffort: AgentEffort? = nil, client: CodexAppServerClient? = nil, itemStore: CodexItemStore = CodexItemStore(), generateTitle: CodexTitleGenerator.Generate? = nil) {
        let client = client ?? CodexAppServerClient.sharedSessionClient()
        self.itemStore = itemStore
        self.tabID = tabID
        self.taskID = taskID
        self.effort = initialEffort
        self.client = client
        self.generateTitle = generateTitle ?? CodexTitleGenerator.generate
        self.standaloneRemoteControl = client.usesSharedServer ? nil : CodexRemoteControl(lease: .shared) { [client] method, params in
            try await client.send(method, params)
        }
        client.onNotification = { [weak self] method, params in
            self?.handle(notification: method, params: params)
        }
        client.onServerRequest = { [weak self] id, method, params in
            self?.handle(request: id, method: method, params: params)
        }
        client.onExit = { [weak self] status, message in
            self?.handleExit(status: status, message: message)
        }
    }

    func start(
        workingDirectory: String?,
        resumeThreadID: String?,
        model: AgentModel?,
        collaborationMode: CodexCollaborationMode = .default,
        permissionProfile: String? = nil,
        defaultPermissionProfile: String = AgentPermissionPreset.codexWorkspace.id,
        isChildSession: Bool = false,
        childNotesDirectories: [String] = [],
        preserveRemoteConfiguration: Bool = false,
        environment: [String: String],
        threadEnvironment: [String: String] = [:],
        additionalDirectories: [String] = [],
        replaceAdditionalDirectories: Bool = false
    ) {
        guard !hasStartedHandshake else { return }
        requestedResumeThreadID = resumeThreadID
        launchDirectory = workingDirectory
        self.childNotesDirectories = childNotesDirectories
        self.additionalDirectories = AdditionalDirectories.list(additionalDirectories, excluding: workingDirectory)
            .filter { !childNotesDirectories.contains($0) }
        replacesWorkspaceRoots = !preserveRemoteConfiguration && (replaceAdditionalDirectories || !self.additionalDirectories.isEmpty)
        if preserveRemoteConfiguration { effort = nil }
        if let model, !preserveRemoteConfiguration { self.model = model }
        self.collaborationMode = collaborationMode
        hasStartedHandshake = true
        allowsPlumeTools = !preserveRemoteConfiguration
        isReady = false
        isLoadingHistory = true
        do {
            try client.start(workingDirectory: workingDirectory, environment: environment)
        } catch {
            isLoadingHistory = false
            Log.agent.error("Codex launch failed: \(error.localizedDescription, privacy: .public)")
            lastError = error.localizedDescription
            hasExited = true
            StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
            return
        }
        handshakeTask = Task {
            defer { handshakeTask = nil }
            await handshake(
                workingDirectory: workingDirectory,
                resumeThreadID: resumeThreadID,
                permissionProfile: permissionProfile,
                defaultPermissionProfile: defaultPermissionProfile,
                isChildSession: isChildSession,
                preserveRemoteConfiguration: preserveRemoteConfiguration,
                threadEnvironment: threadEnvironment
            )
        }
    }

    /// Per-thread `config` overrides that add `environment` to every command
    /// the thread runs. Dotted keys merge into the user's own
    /// `shell_environment_policy.set` rather than replacing it.
    static func threadConfig(environment: [String: String]) -> JSONValue? {
        guard !environment.isEmpty else { return nil }
        return .object(Dictionary(uniqueKeysWithValues: environment.map {
            ("shell_environment_policy.set.\($0.key)", .string($0.value))
        }))
    }

    private func handshake(
        workingDirectory: String?,
        resumeThreadID: String?,
        permissionProfile: String?,
        defaultPermissionProfile: String,
        isChildSession: Bool,
        preserveRemoteConfiguration: Bool,
        threadEnvironment: [String: String]
    ) async {
        defer { isLoadingHistory = false }
        do {
            _ = try await client.send("initialize", Self.initializeParameters)
            client.notify("initialized")

            await hydrateRateLimits()

            await hydrateCatalogs(workingDirectory: workingDirectory)

            let resolvedPermissionProfile = CodexCatalogStore.shared.resolvedProfile(
                for: tabID,
                requestedID: permissionProfile,
                fallbackID: defaultPermissionProfile
            )

            var params: [String: JSONValue] = [:]
            if let workingDirectory { params["cwd"] = .string(workingDirectory) }
            if let model { params["model"] = .string(model.id) }
            selectedPermissionProfile = if isChildSession, resolvedPermissionProfile?.id != permissionProfile {
                AgentPermissionPreset.codexWorkspace.id
            } else {
                resolvedPermissionProfile?.id
            }
            if let selectedPermissionProfile { params["permissions"] = .string(selectedPermissionProfile) }
            var threadConfiguration = Self.threadConfig(environment: threadEnvironment)?.objectValue ?? [:]
            if !preserveRemoteConfiguration, client.processIdentifier != nil {
                do {
                    var readParams: [String: JSONValue] = ["includeLayers": .bool(false)]
                    if let workingDirectory { readParams["cwd"] = .string(workingDirectory) }
                    let configuration = try await client.send("config/read", .object(readParams))
                    guard !hasExited, !Task.isCancelled else { return }
                    if let effective = configuration["config"], effective.objectValue != nil {
                        let monitor = CodexDetachedProcessMonitor(tabID: tabID)
                        detachedProcesses = monitor
                        let overrides = await monitor.prepare(configuration: effective)
                        threadConfiguration.merge(overrides) { _, new in new }
                    }
                } catch {
                    Log.agent.error("Codex detached-work configuration is unavailable")
                }
            }
            guard !hasExited else { return }
            if !threadConfiguration.isEmpty { params["config"] = .object(threadConfiguration) }
            let requestedDirectories = additionalDirectories
            let requestedRoots = !preserveRemoteConfiguration && (replacesWorkspaceRoots || !childNotesDirectories.isEmpty)
            if requestedRoots {
                params["runtimeWorkspaceRoots"] = workspaceRoots(requestedDirectories)
            }
            let method: String
            if let resumeThreadID, !resumeThreadID.isEmpty {
                method = "thread/resume"
                if preserveRemoteConfiguration {
                    // Attach to the shared server's running thread without
                    // applying stale tab defaults over the remote client.
                    params = [:]
                    selectedPermissionProfile = nil
                }
                params["threadId"] = .string(resumeThreadID)
            } else {
                method = "thread/start"
                params["dynamicTools"] = .array(
                    [CodexPresenceTool.definition] + (childSessionTools?.definitions ?? []) + (agentTools?.definitions ?? [])
                )
            }
            let result = try await client.send(method, .object(params))
            supportsWorkspaceRoots = result["runtimeWorkspaceRoots"]?.arrayValue != nil
            if requestedRoots && !supportsWorkspaceRoots {
                throw SessionFailure.unsupportedWorkspaceRoots
            }
            guard adopt(startResponse: result), let threadID = sessionID else {
                throw SessionFailure.missingThreadID
            }
            launchDirectory = result["cwd"]?.stringValue ?? result["thread"]?["cwd"]?.stringValue ?? workingDirectory
            if let roots = result["runtimeWorkspaceRoots"]?.arrayValue?.compactMap(\.stringValue) {
                appliedAdditionalDirectories = AdditionalDirectories.list(roots, excluding: launchDirectory)
                    .filter { !childNotesDirectories.contains($0) }
                if !replacesWorkspaceRoots {
                    let declined = Set(declinedDirectories?() ?? [])
                    additionalDirectories = appliedAdditionalDirectories.filter { !declined.contains($0) }
                    replacesWorkspaceRoots = additionalDirectories != appliedAdditionalDirectories
                    onAdoptDirectories?(additionalDirectories)
                }
            }
            drainDeferredInbound()
            await hydrateHistory(threadID: threadID, turns: result["thread"]?["turns"]?.arrayValue ?? [])
            planProposal = itemStore.latestPendingPlan(forTab: tabID)
            guard !hasExited else { return }
            isReady = true
            backgroundTasks.refresh(threadID: threadID)
            Task { await refreshSkills() }
            if !isWorking { StatusEngine.shared.setStatus(.awaitingReply, taskID: taskID, tabID: tabID) }
            flushQueue()
        } catch {
            guard !hasExited else { return }
            captureUnsentParentBrief()
            reportFailure(error)
            stop()
            reportChildOutcome(text: lastError, isError: true, exited: true)
        }
    }

    func hydrateRateLimits() async {
        do {
            let result = try await client.send("account/rateLimits/read", .object([:]))
            rateLimit = accountRateLimits.receive(result)
            CodexQuotaStore.shared.record(result)
        } catch {
            // API-key accounts may have no account quota snapshot.
            Log.agent.error("Codex account quota load failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func hydrateCatalogs(workingDirectory: String?) async {
        do {
            let values = try await client.listModels()
            CodexCatalogStore.shared.replaceModels(tabID: tabID, values: values)
        } catch {
            Log.agent.error("Codex model catalog load failed: \(error.localizedDescription, privacy: .public)")
        }
        do {
            var params: [String: JSONValue] = [:]
            if let workingDirectory { params["cwd"] = .string(workingDirectory) }
            let values = try await paginated(method: "permissionProfile/list", baseParams: params)
            CodexCatalogStore.shared.replaceProfiles(tabID: tabID, values: values)
        } catch {
            Log.agent.error("Codex permission profile load failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func paginated(
        method: String,
        baseParams: [String: JSONValue]
    ) async throws -> [JSONValue] {
        var cursor: String?
        var values: [JSONValue] = []
        repeat {
            var params = baseParams
            if let cursor { params["cursor"] = .string(cursor) }
            let result = try await client.send(method, .object(params))
            values += result["data"]?.arrayValue ?? []
            cursor = result["nextCursor"]?.stringValue
        } while cursor != nil
        return values
    }

    private func recordApprovalSettings(_ settings: JSONValue) {
        approvalPolicy = settings["approvalPolicy"]
        approvalsReviewer = settings["approvalsReviewer"]?.stringValue
    }

    /// Start and resume report model and effort beside `thread`, not inside
    /// it. The nested fields are persisted summaries and can be stale.
    @discardableResult
    private func adopt(startResponse result: JSONValue) -> Bool {
        guard let id = result["thread"]?["id"]?.stringValue, !id.isEmpty else { return false }
        itemStore.bind(tabID: tabID, threadID: id)
        sessionID = id
        recordApprovalSettings(result)
        onThreadAdopted?(id)
        restoreRuntimeState(from: result["thread"] ?? .null)
        serverTitle = CodexThreadTitle.name(result["thread"]?["name"]?.stringValue)
        hasServerTitle = serverTitle != nil
        if let serverTitle {
            TitleStore.shared.setTitle(serverTitle, forTab: tabID, source: .reply)
        } else if let preview = CodexThreadTitle.preview(result["thread"]?["preview"]?.stringValue) {
            TitleStore.shared.setTitle(preview, forTab: tabID, source: .fallback)
        }
        TabDirectoryStore.shared.setDirectory(result["thread"]?["cwd"]?.stringValue, forTab: tabID)
        if let reported = result["model"]?.stringValue {
            model = CodexCatalogStore.shared.models(for: tabID).first { $0.id == reported }
                ?? AgentModel(id: reported, label: reported)
        }
        if effort == nil, let reported = result["reasoningEffort"]?.stringValue {
            effort = AgentEffort(rawValue: reported)
        }
        if let effort, !CodexCatalogStore.shared.efforts(for: tabID, modelID: model?.id).contains(effort) {
            self.effort = result["reasoningEffort"]?.stringValue.flatMap(AgentEffort.recognizing)
        }
        hasReportedModeAndModel = true
        return true
    }

    /// Resume can attach after a remote turn started, so no turn/started
    /// event is guaranteed. Apply this snapshot before draining buffered
    /// notifications; newer completion/start events then always win. History
    /// hydration must never reapply this older runtime snapshot.
    private func restoreRuntimeState(from thread: JSONValue) {
        knownTurnIDs.formUnion(thread["turns"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? [])
        let status = thread["status"]?["type"]?.stringValue
        let activeTurn = thread["turns"]?.arrayValue?.last {
            $0["status"]?.stringValue == "inProgress"
        }
        guard status == "active" || (status == nil && activeTurn != nil) else { return }
        isWorking = true
        if workingSince == nil { workingSince = .now }
        currentTurnID = activeTurn?["id"]?.stringValue
        let flags = thread["status"]?["activeFlags"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let taskStatus: TaskStatus = flags.contains("waitingOnApproval") ? .permissionNeeded
            : flags.contains("waitingOnUserInput") ? .questionAsked : .working
        StatusEngine.shared.setStatus(taskStatus, taskID: taskID, tabID: tabID)
    }

    private func hydrateHistory(threadID: String, turns: [JSONValue]) async {
        let revision = itemStore.revision(forTab: tabID)
        var cursor: String?
        var items: [JSONValue] = []
        repeat {
            var params: [String: JSONValue] = [
                "threadId": .string(threadID),
                "sortDirection": .string("asc")
            ]
            if let cursor { params["cursor"] = .string(cursor) }
            do {
                let result = try await client.send("thread/items/list", .object(params))
                items += result["data"]?.arrayValue ?? []
                cursor = result["nextCursor"]?.stringValue
            } catch {
                // History is an enhancement to a live conversation. A point
                // release without this method must not prevent sending.
                Log.agent.error("Codex history load failed: \(error.localizedDescription, privacy: .public)")
                return
            }
        } while cursor != nil
        let completedTurns = Set(turns.compactMap { turn -> String? in
            switch turn["status"]?.stringValue {
            case "completed", "failed", "interrupted": return turn["id"]?.stringValue
            default: return nil
            }
        })
        itemStore.mergeHistory(tabID: tabID, entries: items, since: revision, completedTurns: completedTurns)
        itemStore.historyHydrated(tabID: tabID)
        for entry in items { discoverSubagents(in: entry["item"] ?? entry, historical: true) }
        CodexSubagentStore.shared.parentHistoryHydrated(tabID: tabID)
    }

    private func discoverSubagents(in item: JSONValue, historical: Bool = false) {
        guard let sessionID else { return }
        let discovered = CodexSubagentStore.shared.receiveParentItem(
            tabID: tabID, taskID: taskID, parentThreadID: sessionID, item: item, historical: historical
        )
        for threadID in discovered {
            acceptChild(threadID)
            hydrateChild(threadID: threadID)
            if !historical, item["kind"]?.stringValue == "interacted" {
                Task { [weak self] in
                    await self?.reconcileChild(threadID: threadID)
                    self?.watchWorkingChildren()
                }
            }
        }
        watchWorkingChildren()
    }

    private func reconcileChild(threadID: String) async {
        guard !hasExited else { return }
        let store = CodexSubagentStore.shared
        let revision = store.lifecycleRevision(tabID: tabID, threadID: threadID)
        let status: JSONValue?
        do {
            let result = try await client.send("thread/read", .object([
                "threadId": .string(threadID), "includeTurns": .bool(false)
            ]))
            status = result["thread"]?["status"]
        } catch let failure as CodexAppServerClient.Failure where failure.isThreadNotLoaded {
            status = .string("notLoaded")
        } catch {
            return
        }
        guard !hasExited else { return }
        store.reconcileActivity(tabID: tabID, threadID: threadID, threadStatus: status, since: revision)
    }

    /// Children report their own turns, but one lost event would leave the
    /// tab waiting forever. While any child counts as working, this asks the
    /// server for each one's status.
    private func watchWorkingChildren() {
        guard pendingChildStatusCheck == nil, childStatusCheck == nil, !hasExited,
              !CodexSubagentStore.shared.workingThreadIDs(tabID: tabID).isEmpty else { return }
        pendingChildStatusCheck = childStatusScheduler.schedule(after: Self.childStatusCheckInterval) { [weak self] in
            Task { @MainActor [weak self] in self?.checkWorkingChildren() }
        }
    }

    private func checkWorkingChildren() {
        guard pendingChildStatusCheck != nil else { return }
        pendingChildStatusCheck = nil
        childStatusCheck = Task { [weak self] in
            guard let self else { return }
            for threadID in CodexSubagentStore.shared.workingThreadIDs(tabID: tabID) {
                await reconcileChild(threadID: threadID)
            }
            guard !Task.isCancelled else { return }
            childStatusCheck = nil
            watchWorkingChildren()
        }
    }

    private func stopWatchingChildren() {
        pendingChildStatusCheck?()
        pendingChildStatusCheck = nil
        childStatusCheck?.cancel()
        childStatusCheck = nil
    }

    private func hydrateChild(threadID: String, retry: Bool = false) {
        guard childHydrations[threadID] == nil,
              !attemptedChildHydrations.contains(threadID) || (retry && failedChildHydrations.contains(threadID))
        else { return }
        backgroundTasks.refresh(threadID: threadID)
        attemptedChildHydrations.insert(threadID)
        childHydrations[threadID] = Task { [weak self] in
            guard let self else { return }
            defer { childHydrations.removeValue(forKey: threadID) }
            do {
                let lifecycleRevision = CodexSubagentStore.shared.lifecycleRevision(tabID: tabID, threadID: threadID)
                let itemRevision = CodexSubagentStore.shared.revision(tabID: tabID, threadID: threadID)
                let metadata = try await client.send("thread/read", .object([
                    "threadId": .string(threadID), "includeTurns": .bool(false)
                ]))
                try Task.checkCancellation()
                CodexSubagentStore.shared.receiveThreadMetadata(tabID: tabID, threadID: threadID, thread: metadata["thread"] ?? .null, since: lifecycleRevision)
                watchWorkingChildren()
                var cursor: String?
                var entries: [JSONValue] = []
                repeat {
                    var params: [String: JSONValue] = ["threadId": .string(threadID), "sortDirection": .string("asc")]
                    if let cursor { params["cursor"] = .string(cursor) }
                    let result = try await client.send("thread/items/list", .object(params))
                    try Task.checkCancellation()
                    entries += result["data"]?.arrayValue ?? []
                    cursor = result["nextCursor"]?.stringValue
                } while cursor != nil
                CodexSubagentStore.shared.mergeHistory(tabID: tabID, threadID: threadID, entries: entries, since: itemRevision)
                failedChildHydrations.remove(threadID)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                failedChildHydrations.insert(threadID)
                CodexSubagentStore.shared.hydrationFailed(tabID: tabID, threadID: threadID, error: error)
            }
        }
    }

    private var skillDirectory: String? {
        TabDirectoryStore.shared.directory(forTab: tabID)
    }

    private func refreshSkills() async {
        guard let directory = skillDirectory else { return }
        do {
            let result = try await client.send("skills/list", .object([
                "cwds": .array([.string(directory)]), "forceReload": .bool(true)
            ]))
            guard !hasExited else { return }
            CodexSkillStore.shared.replace(result, directory: directory)
        } catch { /* Skill discovery never prevents ordinary conversation. */ }
    }

    private func turnInput(_ blocks: [UserContentBlock]) -> [JSONValue] {
        blocks.flatMap { block -> [JSONValue] in
            switch block {
            case .text(let text):
                CodexSkill.input(text: text, skills: CodexSkillStore.shared.skills(in: skillDirectory))
            case .image(let image):
                [.object(["type": .string("image"),
                          "url": .string("data:\(image.mediaType);base64,\(image.base64)")])]
            }
        }
    }

    @ObservationIgnored private lazy var backgroundTasks = CodexBackgroundTaskTracker(tabID: tabID) { [client] method, params in
        try await client.send(method, params)
    }

    // MARK: - Sending

    func submit(text: String) {
        submit(blocks: [.text(text)])
    }

    @discardableResult
    func submit(blocks: [UserContentBlock]) -> AgentDelivery {
        let normalized = blocks.normalized
        guard normalized.hasContent else { return .queued }
        hasUserSubmitted = true
        return submit(QueuedMessage(parts: [.user(normalized)]))
    }

    func submitOpening(_ blocks: [UserContentBlock]) {
        hasUserSubmitted = true
        submit(QueuedMessage(parts: [.user(blocks)], opensChat: true))
    }

    @discardableResult
    func submit(_ message: QueuedMessage) -> AgentDelivery {
        if openingMessage == nil, !message.display.plainText.isEmpty { openingMessage = message.display.plainText }
        // A normal follow-up is also an answer to a pending proposal. Clear
        // the decision surface immediately; `send` repeats this for a message
        // queued before the proposal arrived.
        if message.parts.areAskedFor { planProposal = nil }
        guard isReady, let threadID = sessionID, !isWorking, pendingCompact == nil, pendingTurnStartSequence == nil else {
            if queuePaused, !isWorking, !hasExited {
                queuePaused = false
                queue.insert(message, at: 0)
            } else {
                queue.append(message)
            }
            if hasPendingParentBrief, workingSince == nil { workingSince = .now }
            return .queued
        }
        queuePaused = false
        send(message, threadID: threadID)
        return .sent
    }

    /// Queue pause and merge state carried across a refresh, captured before
    /// `stop()` marks the previous session exited.
    struct QueueState {
        let queuePaused: Bool
        let sendsQueueAsOneTurn: Bool
    }

    func capturedQueueState() -> QueueState {
        QueueState(
            queuePaused: queuePaused && !hasExited,
            sendsQueueAsOneTurn: sendsQueueAsOneTurn
        )
    }

    func inheritQueueState(_ state: QueueState) {
        queuePaused = state.queuePaused
        sendsQueueAsOneTurn = state.sendsQueueAsOneTurn
    }

    func inheritQueueState(from previous: CodexSession) {
        inheritQueueState(previous.capturedQueueState())
    }

    /// Adds text to the active turn. Failure is reported to the caller so
    /// the composer retains the draft; steering never falls back to queueing.
    func steer(text: String) async -> Bool {
        await steer(blocks: [.text(text)])
    }

    func steer(blocks: [UserContentBlock]) async -> Bool {
        await steer(blocks: blocks, answersPlan: true)
    }

    private func steer(blocks: [UserContentBlock], answersPlan: Bool) async -> Bool {
        let normalized = blocks.normalized
        guard normalized.hasContent, canSteer else { return false }
        hasUserSubmitted = true
        // Listed before the request, so a `turn/completed` that beats the
        // reply retires it with the turn. An exit drops it either way.
        let sent = recordingSent(normalized, turnID: currentTurnID, steersTurn: true)
        if let sent { sentMessages.append(sent) }
        guard await steerTurn(with: normalized, answersPlan: answersPlan) else {
            if let sent { sentMessages.removeAll { $0.id == sent.id } }
            return false
        }
        return true
    }

    func canAnswerAsyncQuestion(_ request: CodexAsyncQuestion) -> Bool {
        guard !hasExited, !isStopping, !answeringAsyncQuestionIDs.contains(request.id) else { return false }
        return isWorking ? canSteer : isReady && sessionID != nil && pendingCompact == nil && pendingTurnStartSequence == nil
    }

    func answerAsyncQuestion(_ request: CodexAsyncQuestion, answers: [String: String]) {
        guard asyncQuestions.contains(request), canAnswerAsyncQuestion(request),
              let reply = request.reply(answers: answers) else { return }
        let blocks: [UserContentBlock] = [.text(reply)]
        if isWorking {
            guard let turnID = currentTurnID else { return }
            answeringAsyncQuestionIDs.insert(request.id)
            Task {
                defer { answeringAsyncQuestionIDs.remove(request.id) }
                guard currentTurnID == turnID, !isStopping, asyncQuestions.contains(request),
                      await steer(blocks: blocks, answersPlan: false) else { return }
                dismissAsyncQuestion(request)
            }
        } else {
            guard let threadID = sessionID else { return }
            answeringAsyncQuestionIDs.insert(request.id)
            queuePaused = false
            send(
                QueuedMessage(parts: [request.isTyped(answers) ? .user(blocks) : .plume(blocks)]),
                threadID: threadID, answering: request
            )
        }
    }

    func dismissAsyncQuestion(_ request: CodexAsyncQuestion) {
        asyncQuestions.removeAll { $0.id == request.id }
    }

    /// Steers with a message Plume writes on another session's behalf, which
    /// then counts toward the running turn's outcome like one it started with.
    func steer(_ message: HostMessage) async -> Bool {
        let wire = message.wire.normalized
        let turnID = currentTurnID
        // A failure here falls back to the queue, so it is no error to show.
        guard wire.hasContent, canSteer,
              await steerTurn(with: wire, reportsFailure: false, answersPlan: QueuedMessage.Part.host(message).isAskedFor)
        else { return false }
        if currentTurnID == turnID { activeHosts.append(message) }
        onHostMessagesWritten?([message])
        return true
    }

    /// Steers with a message nobody asked for, but only while a tool call is
    /// open: once the model has written its last reply, Codex would answer the
    /// message in the same turn, and that answer would be the turn's report.
    /// Until a call opens the message waits, and it goes back to the host if
    /// the turn ends first. False when no turn can take it.
    func steerAfterToolCall(_ message: HostMessage) -> Bool {
        guard isWorking, currentTurnID != nil, !hasExited, !isStopping, message.wire.hasContent else { return false }
        hostMessagesAwaitingToolCall.append(message)
        steerMessagesAwaitingToolCall()
        return true
    }

    private func steerMessagesAwaitingToolCall() {
        guard !hostMessagesAwaitingToolCall.isEmpty else { return }
        Task {
            while canSteer, !isStopping, !openToolItemIDs.isEmpty, !hostMessagesAwaitingToolCall.isEmpty {
                let message = hostMessagesAwaitingToolCall.removeFirst()
                hostMessageBeingSteered = message
                let isTaken = await steer(message)
                let unread = isTaken ? nil : hostMessageBeingSteered
                hostMessageBeingSteered = nil
                guard !isTaken else { continue }
                if let unread { keepRefused(unread) }
                break
            }
        }
    }

    /// The message waits for the next tool call or the turn's end. With no
    /// turn left to wait on, it goes back to the host.
    private func keepRefused(_ message: HostMessage) {
        if isWorking {
            hostMessagesAwaitingToolCall.insert(message, at: 0)
        } else if hasExited, exitStatus == nil {
            returnToHost([message], .undelivered)
        } else {
            onHostMessagesMissedTurn?([message])
        }
    }

    private func reportMissedTurn() {
        let messages = hostMessagesAwaitingToolCall
        guard !messages.isEmpty else { return }
        hostMessagesAwaitingToolCall = []
        onHostMessagesMissedTurn?(messages)
    }

    /// Changes the host messages Codex hasn't taken, dropping those `rewrite`
    /// returns nil for. One left unable to start a turn leaves the queue for
    /// the host.
    func rewriteUnreadHostMessages(_ rewrite: (HostMessage) -> HostMessage?) {
        hostMessagesAwaitingToolCall = hostMessagesAwaitingToolCall.compactMap(rewrite)
        hostMessageBeingSteered = hostMessageBeingSteered.flatMap(rewrite)
        returnToHost(queue.rewriteHostMessages(rewrite), .undelivered)
    }

    private func returnToHost(_ messages: [HostMessage], _ reason: HostMessageReturn) {
        if !messages.isEmpty { onHostMessagesReturned?(messages, reason) }
    }

    private func steerTurn(
        with normalized: [UserContentBlock], reportsFailure: Bool = true, answersPlan: Bool = true
    ) async -> Bool {
        guard let threadID = sessionID, let turnID = currentTurnID else { return false }
        isSteering = true
        defer { isSteering = false }
        do {
            _ = try await client.send("turn/steer", .object([
                "threadId": .string(threadID),
                "expectedTurnId": .string(turnID),
                "input": .array(turnInput(normalized))
            ]))
            if answersPlan { planProposal = nil }
            return true
        } catch {
            if reportsFailure {
                lastError = (error as? CodexAppServerClient.Failure).map(String.init(describing:))
                    ?? error.localizedDescription
            }
            return false
        }
    }

    private func send(_ message: QueuedMessage, threadID: String, answering question: CodexAsyncQuestion? = nil) {
        let parts = message.parts
        if replacesWorkspaceRoots && !supportsWorkspaceRoots {
            queue.insert(message, at: 0)
            captureUnsentParentBrief()
            reportFailure(SessionFailure.unsupportedWorkspaceRoots)
            stop()
            reportChildOutcome(text: lastError, isError: true, exited: true)
            return
        }
        var turn = OutgoingTurn(parts: parts, opensChat: message.opensChat)
        if parts.areUserWritten {
            turn.preamble = [userMessagePreamble?()].compactMap(\.self)
        } else if turn.userBlocks != nil {
            onAnsweredWithoutTyping?()
        }
        let sent = turn.userBlocks == nil ? nil : recordingSent(turn.display, turnID: nil)
        if let sent { sentMessages.append(sent) }
        turnStartMessageID = sent?.id
        let blocks = turn.wire
        activeHosts = turn.hosts
        if turn.userBlocks != nil { hasUserSubmitted = true }
        forgetTurnProgress()
        if question == nil, parts.areAskedFor { planProposal = nil }
        lastError = nil
        streamingText = ""
        streamingThinking = ""
        isWorking = true
        if workingSince == nil { workingSince = .now }
        nextTurnStartSequence += 1
        let sequence = nextTurnStartSequence
        pendingTurnStartSequence = sequence
        reportPendingPermissions()
        var params: [String: JSONValue] = [
            "threadId": .string(threadID),
            "input": .array(turnInput(blocks))
        ]
        let requestedDirectories = additionalDirectories
        let requestedRoots = replacesWorkspaceRoots
        if requestedRoots { params["runtimeWorkspaceRoots"] = workspaceRoots(requestedDirectories) }
        if let selectedPermissionProfile { params["permissions"] = .string(selectedPermissionProfile) }
        if let effort { params["effort"] = .string(effort.rawValue) }
        if let model { params["model"] = .string(model.id) }
        turnSettings = nil
        let requestedSettings = selectedSettings
        let earlierTurnIDs = knownTurnIDs
        if let collaborationMode = collaborationModeValue() {
            params["collaborationMode"] = collaborationMode
        }
        Task {
            defer { if let question { answeringAsyncQuestionIDs.remove(question.id) } }
            do {
                let result = try await client.send("turn/start", .object(params))
                if let question { dismissAsyncQuestion(question) }
                onHostMessagesWritten?(turn.preamble + turn.hosts)
                if requestedRoots { appliedAdditionalDirectories = requestedDirectories }
                if TitleStore.shared.title(forTab: tabID) == nil, let title = CodexThreadTitle.preview(blocks.plainText) {
                    TitleStore.shared.setTitle(title, forTab: tabID, source: .fallback)
                }
                finishTurnStart(
                    sequence: sequence, result: result, settings: requestedSettings, earlierTurnIDs: earlierTurnIDs
                )
                requestTitleIfDue()
            } catch {
                // Whether or not Codex took it, the queue or the error now says so.
                if let sent { sentMessages.removeAll { $0.id == sent.id } }
                failTurnStart(sequence: sequence, error: error, turn: turn, answering: question)
            }
        }
    }

    private func recordingSent(_ blocks: [UserContentBlock], turnID: String?, steersTurn: Bool = false) -> OptimisticSentMessage? {
        OptimisticSentMessage.recording(
            blocks,
            tabID: tabID,
            transcript: itemStore.transcript(forTab: tabID)?.messages ?? [],
            turnID: turnID,
            steersTurn: steersTurn
        )
    }

    private func assignStartedTurn(_ turnID: String?) {
        guard let turnID, let id = turnStartMessageID else { return }
        turnStartMessageID = nil
        guard let index = sentMessages.firstIndex(where: { $0.id == id }) else { return }
        sentMessages[index].turnID = turnID
    }

    func settleSentMessages(against transcript: [ChatMessage]) {
        let remaining = OptimisticSentMessage.unsettled(sentMessages, in: transcript)
        if remaining != sentMessages { sentMessages = remaining }
    }

    /// The sent messages a turn carried. A turn with no id claims every one,
    /// since a message for the next turn is only sent once this call returns.
    private func sentMessageIDs(inTurn turnID: String?) -> Set<String> {
        Set(sentMessages.lazy.filter { turnID == nil || $0.turnID == turnID }.map(\.id))
    }

    /// The turn's items have all arrived by its completion, so a message
    /// they did not settle never will be.
    private func retireSentMessages(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        settleSentMessages(against: itemStore.transcript(forTab: tabID)?.messages ?? [])
        if sentMessages.contains(where: { ids.contains($0.id) }) {
            sentMessages.removeAll { ids.contains($0.id) }
        }
    }

    /// Once no app-server holds them, a row would claim a delivery nothing
    /// can confirm any more, and requeuing one could send it twice.
    private func dropSentMessages() {
        turnStartMessageID = nil
        if !sentMessages.isEmpty { sentMessages = [] }
    }

    private func flushQueue() {
        guard isReady, !queuePaused, !hasExited, pendingCompact == nil,
              pendingTurnStartSequence == nil,
              let threadID = sessionID,
              !isWorking,
              !queue.isEmpty
        else { return }
        if planProposal != nil, !sendsQueueAsOneTurn {
            returnToHost(queue.takeUnasked(), .undelivered)
            guard !queue.isEmpty else { return }
        }
        send(sendsQueueAsOneTurn ? takeQueueAsOneTurn() : queue.removeFirst(), threadID: threadID)
    }

    private func takeQueueAsOneTurn() -> QueuedMessage {
        sendsQueueAsOneTurn = false
        defer { queue = [] }
        return QueuedMessage(parts: queue.flatMap(\.parts), opensChat: holdsOpeningMessage)
    }

    private func finishTurnStart(
        sequence: Int, result: JSONValue, settings: CodexAgentTools.CallerSettings, earlierTurnIDs: Set<String>
    ) {
        guard pendingTurnStartSequence == sequence else { return }
        pendingTurnStartSequence = nil
        let turnID = result["turn"]?["id"]?.stringValue
        if let turnID {
            knownTurnIDs.insert(turnID)
            if !earlierTurnIDs.contains(turnID) { turnSettings = TurnSettings(turnID: turnID, settings: settings) }
        }
        assignStartedTurn(turnID)
        // A very short turn can complete before this request continuation is
        // resumed. Do not resurrect it after `turn/completed` cleared it.
        if isWorking, currentTurnID == nil {
            currentTurnID = turnID
            if let turnID, let completion = turnsEndedByTimeout.removeValue(forKey: turnID) ?? nil {
                endTurn(completion, threadID: sessionID)
                return
            }
            awaitFailedTurnsEnd()
            deliverPendingInterruptIfPossible()
        } else if !isWorking {
            flushQueue()
        }
    }

    private func failTurnStart(sequence: Int, error: Error, turn: OutgoingTurn, answering question: CodexAsyncQuestion?) {
        guard pendingTurnStartSequence == sequence else { return }
        pendingTurnStartSequence = nil
        if let failure = error as? CodexAppServerClient.Failure, failure == .notRunning {
            queue.insert(QueuedMessage(parts: turn.parts, opensChat: turn.opensChat), at: 0)
            if let question { dismissAsyncQuestion(question) }
            if !turn.preamble.isEmpty { onHostMessagesReturned?(turn.preamble, .undelivered) }
        }
        // Once the request was written, a transport failure cannot tell us
        // whether Codex accepted it. Never put the text back in the queue and
        // risk running the same user turn twice after recovery.
        reportFailure(error)
        reportChildOutcome(text: lastError, isError: true)
    }

    @discardableResult
    func removeQueuedMessage(at index: Int, _ reason: HostMessageReturn) -> [UserContentBlock]? {
        guard queue.indices.contains(index) else { return nil }
        let message = queue.remove(at: index)
        queueWithdrawals.record(message.display, reason)
        if !isWorking, !hasPendingParentBrief { workingSince = nil }
        if !message.parts.hosts.isEmpty { onHostMessagesReturned?(message.parts.hosts, reason) }
        return message.parts.userBlocks
    }

    func canEditQueuedMessage(at index: Int) -> Bool {
        queue.indices.contains(index) && queue[index].parts.userBlocks != nil
    }

    /// The merged turn goes out when the interrupted turn completes, which
    /// otherwise pauses the queue.
    func sendNow(appending blocks: [UserContentBlock]) {
        let normalized = blocks.normalized
        if normalized.hasContent {
            hasUserSubmitted = true
            queue.append(QueuedMessage(parts: [.user(normalized)]))
        }
        guard !queue.isEmpty else { return }
        sendsQueueAsOneTurn = true
        queuePaused = false
        if isWorking { interrupt() } else { flushQueue() }
    }

    /// A control request, never a signal — a signal abandons the turn instead
    /// of ending it.
    func interrupt() {
        guard isWorking, sessionID != nil else { return }
        isStopping = true
        interruptRequested = true
        deliverPendingInterruptIfPossible()
    }

    private func deliverPendingInterruptIfPossible() {
        guard interruptRequested,
              let threadID = sessionID,
              let turnID = currentTurnID
        else { return }
        interruptRequested = false
        Task {
            _ = try? await client.send("turn/interrupt", .object([
                "threadId": .string(threadID),
                "turnId": .string(turnID)
            ]))
        }
    }

    func failToLaunch(reason: String) {
        lastError = reason
        hasExited = true
        isWorking = false
        StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
    }

    func stop() {
        pendingCompact = nil
        asyncQuestions.removeAll()
        cancelSideQuestions()
        cancelChildSessionTools()
        titleTask?.cancel()
        titleTask = nil
        Task {
            await itemStore.flush(tabID: tabID)
            await CodexSubagentStore.shared.flush(tabID: tabID)
        }
        if !client.usesSharedServer { remoteControl.stop() }
        backgroundTasks.stop()
        detachedProcesses?.stop()
        CodexSubagentStore.shared.connectionClosed(tabID: tabID)
        isReady = false
        isWorking = false
        for permission in pendingPermissions where permission.codexElicitation != nil {
            answerElicitation(permission, action: .cancel)
        }
        let unsent = hostMessagesAwaitingToolCall
        hostMessagesAwaitingToolCall = []
        returnToHost(unsent, .undelivered)
        workingSince = nil
        pendingTurnStartSequence = nil
        pendingPermissions.removeAll()
        permissionRequestIDs.removeAll()
        permissionKinds.removeAll()
        childFileChanges.removeAll()
        clearForeignRouting()
        stopWatchingChildren()
        for task in childHydrations.values { task.cancel() }
        childHydrations.removeAll()
        attemptedChildHydrations.removeAll()
        failedChildHydrations.removeAll()
        interruptRequested = false
        if let sessionID { client.releaseThread(threadID: sessionID, turnID: currentTurnID) }
        client.stop()
        hasExited = true
        dropSentMessages()
    }

    /// Refresh carries only unsent messages. The interrupted turn may have
    /// already performed work, so the parent decides whether to send it again.
    func reportInterruptedParentTurn() {
        guard hasExited, activeHosts.contains(where: \.isFromParent) else { return }
        let outcome = takeChildOutcome(text: finalReply, isError: false, interrupted: true, replyID: finalReplyID)
        onTurnFinished?(outcome)
    }

    // MARK: - Settings

    func setPermissionMode(_ mode: PermissionMode) {
        Log.agent.error("Codex has no equivalent of Claude Code's permission modes")
    }

    func setPermissionProfile(_ profile: AgentPermissionPreset) {
        // Turn parameters are the single source of truth for the next send.
        // Keeping this local also avoids racing independent settings RPCs.
        selectedPermissionProfile = profile.id
    }

    func setModel(_ newModel: AgentModel) {
        model = newModel
        if let effort, !CodexCatalogStore.shared.efforts(for: tabID, modelID: newModel.id).contains(effort) {
            self.effort = CodexCatalogStore.shared.defaultEffort(for: tabID, modelID: newModel.id)
        }
    }

    func setEffort(_ newEffort: AgentEffort) {
        effort = newEffort
    }

    func setCollaborationMode(_ mode: CodexCollaborationMode) {
        collaborationMode = mode
    }

    private func collaborationModeValue() -> JSONValue? {
        guard let model else { return nil }
        return .object([
            "mode": .string(collaborationMode.rawValue),
            "settings": .object([
                "model": .string(model.id),
                "reasoning_effort": effort.map { .string($0.rawValue) } ?? .null,
                "developer_instructions": .null
            ])
        ])
    }

    // MARK: - Answering

    func resolve(_ permission: PendingPermission, with decision: PermissionDecision) {
        guard permission.codexElicitation == nil else { return }
        guard let id = permissionRequestIDs.removeValue(forKey: permission.id) else { return }
        if childToolApprovals[permission.id] != nil {
            switch decision {
            case .allow: _ = resolveChildToolApproval(permission.id, requestID: id, approved: true)
            case .deny(let message): _ = resolveChildToolApproval(permission.id, requestID: id, approved: false, denial: message)
            }
            return
        }
        let kind = permissionKinds.removeValue(forKey: permission.id) ?? .decision
        if case .permissions(let requested) = kind {
            let granted: JSONValue = switch decision {
            case .allow: requested
            case .deny: .object([:])
            }
            client.respond(to: id, result: .object([
                "permissions": granted,
                "scope": .string("turn")
            ]))
            pendingPermissions.removeAll { $0.id == permission.id }
            reportPendingPermissions()
            return
        }
        // Codex's decisions are a closed set with no free-text field, so a
        // denial's message has nowhere to go.
        let verdict: String = switch decision {
        case .allow: "accept"
        case .deny: "decline"
        }
        client.respond(to: id, result: .object(["decision": .string(verdict)]))
        pendingPermissions.removeAll { $0.id == permission.id }
        reportPendingPermissions()
    }

    func resolve(_ permission: PendingPermission, with option: PermissionDecisionOption) {
        guard permission.codexElicitation == nil else { return }
        guard let id = permissionRequestIDs.removeValue(forKey: permission.id) else { return }
        if resolveChildToolApproval(permission.id, requestID: id, approved: option.allowsAction) { return }
        let kind = permissionKinds.removeValue(forKey: permission.id) ?? .decision
        if case .permissions(let requested) = kind {
            client.respond(to: id, result: .object([
                "permissions": option.allowsAction ? requested : .object([:]),
                "scope": .string(option.id == "session" ? "session" : "turn")
            ]))
        } else {
            client.respond(to: id, result: .object(["decision": .string(option.id)]))
        }
        pendingPermissions.removeAll { $0.id == permission.id }
        reportPendingPermissions()
    }

    func approvePlan(_ permission: PendingPermission) {
        Log.agent.error("Codex plan proposals are reviewed through a new turn, not a permission response")
    }

    func approvePlan(_ permission: PendingPermission, feedback: String) {
        approvePlan(permission)
    }

    @discardableResult
    func implementPlan(feedback: String = "") -> Bool {
        guard planProposal != nil, !isWorking, !hasExited else { return false }
        collaborationMode = .default
        planProposal = nil
        let feedback = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        answerPlan(feedback.isEmpty
            ? .plume([.text("Implement the proposed plan.")])
            : .user([.text("Implement the proposed plan with this feedback:\n\n\(feedback)")]))
        return true
    }

    @discardableResult
    func requestPlanChanges(_ feedback: String) -> Bool {
        guard planProposal != nil, !isWorking, !hasExited else { return false }
        collaborationMode = .plan
        planProposal = nil
        let feedback = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        answerPlan(feedback.isEmpty
            ? .plume([.text("Revise the proposed plan and present a new proposal.")])
            : .user([.text("Revise the proposed plan with this feedback:\n\n\(feedback)")]))
        return true
    }

    private func answerPlan(_ answer: QueuedMessage.Part) {
        hasUserSubmitted = true
        submit(QueuedMessage(parts: [answer]))
    }

    func answer(_ permission: PendingPermission, answers: [String: String]) {
        guard permission.codexElicitation == nil else { return }
        guard let id = permissionRequestIDs.removeValue(forKey: permission.id) else { return }
        permissionKinds.removeValue(forKey: permission.id)
        var mapped: [String: JSONValue] = [:]
        if case .questions(let questions)? = permission.interactive {
            for question in questions {
                guard let answer = answers[question.question] ?? answers[question.id] else { continue }
                let values = question.multiSelect
                    ? answer.components(separatedBy: ", ")
                    : [answer]
                mapped[question.id] = .object([
                    "answers": .array(values.map(JSONValue.string))
                ])
            }
        }
        client.respond(to: id, result: .object(["answers": .object(mapped)]))
        pendingPermissions.removeAll { $0.id == permission.id }
        reportPendingPermissions()
    }

    func answerElicitation(
        _ permission: PendingPermission,
        action: CodexElicitationAction,
        content: [String: JSONValue]? = nil
    ) {
        guard let request = permission.codexElicitation,
              pendingPermissions.contains(where: { $0.id == permission.id && $0.codexElicitation == request }),
              action != .accept || request.accepts(content: content),
              let id = permissionRequestIDs.removeValue(forKey: permission.id) else { return }
        var result: [String: JSONValue] = ["action": .string(action.rawValue)]
        if action == .accept, case .form = request.mode, let content {
            result["content"] = .object(content)
        }
        permissionKinds.removeValue(forKey: permission.id)
        pendingPermissions.removeAll { $0.id == permission.id }
        client.respond(to: id, result: .object(result))
        reportPendingPermissions()
    }

    // MARK: - Incoming

    private func handle(notification method: String, params: JSONValue) {
        guard !hasExited, !client.usesSharedServer || hasStartedHandshake else { return }
        if let incomingThreadID = threadID(in: params) {
            guard let sessionID else {
                if hasStartedHandshake {
                    deferredInbound.append(.notification(method, params))
                    return
                }
                route(notification: method, params: params)
                return
            }
            if incomingThreadID != sessionID {
                if method == "turn/plan/updated" { return }
                guard knownChildThreadIDs.contains(incomingThreadID) else {
                    validateForeign(.notification(method, params), threadID: incomingThreadID,
                                    metadata: method == "thread/started" ? params["thread"] : nil)
                    return
                }
                if method == "serverRequest/resolved" {
                    route(notification: method, params: params)
                } else {
                    captureChildFileChange(method: method, params: params, threadID: incomingThreadID)
                    routeChild(notification: method, params: params, threadID: incomingThreadID)
                }
                return
            }
        }
        route(notification: method, params: params)
    }

    /// App-server broadcasts thread metadata even to unsubscribed clients.
    /// A foreign ID is not a subagent until its ancestry reaches this tab.
    private func validateForeign(_ event: DeferredInbound, threadID: String, metadata: JSONValue? = nil) {
        guard !hasExited, let rootID = sessionID, !unrelatedThreadIDs.contains(threadID) else { return }
        if let metadata, subagentParent(in: metadata) == nil {
            rejectForeign(threadID)
            return
        }
        guard foreignInbound[threadID] != nil || foreignInbound.count < 16 else { return }
        // Bound both concurrent lookups and retained streaming data. Normally
        // thread/started or the parent's spawn item establishes identity first.
        if foreignInbound[threadID, default: []].count < 128 {
            foreignInbound[threadID, default: []].append(event)
        }
        guard ancestryReads[threadID] == nil else { return }
        ancestryReads[threadID] = Task { [weak self] in
            guard let self else { return }
            defer { ancestryReads.removeValue(forKey: threadID) }
            do {
                var currentID = threadID
                var currentMetadata = metadata
                var visited: Set<String> = []
                for _ in 0..<16 {
                    guard visited.insert(currentID).inserted else { break }
                    if currentMetadata == nil {
                        let result = try await client.send("thread/read", .object([
                            "threadId": .string(currentID), "includeTurns": .bool(false)
                        ]))
                        currentMetadata = result["thread"]
                    }
                    guard !Task.isCancelled, !hasExited, sessionID == rootID else { return }
                    guard let parent = subagentParent(in: currentMetadata ?? .null) else { break }
                    if parent == rootID || knownChildThreadIDs.contains(parent) {
                        for id in visited { acceptChild(id) }
                        return
                    }
                    currentID = parent
                    currentMetadata = nil
                }
                rejectForeign(threadID)
            } catch {
                // No proof of ownership: leave other clients' requests alone.
                // A later parent spawn item can still establish the child.
                foreignInbound.removeValue(forKey: threadID)
            }
        }
    }

    private func subagentParent(in thread: JSONValue) -> String? {
        thread["source"]?["subAgent"]?["thread_spawn"]?["parent_thread_id"]?.stringValue
    }

    private func acceptChild(_ threadID: String) {
        guard threadID != sessionID else { return }
        knownChildThreadIDs.insert(threadID)
        unrelatedThreadIDs.remove(threadID)
        let inbound = foreignInbound.removeValue(forKey: threadID) ?? []
        for event in inbound {
            switch event {
            case .notification(let method, let params): handle(notification: method, params: params)
            case .request(let id, let method, let params): handle(request: id, method: method, params: params)
            }
        }
    }

    private func rejectForeign(_ threadID: String) {
        foreignInbound.removeValue(forKey: threadID)
        if unrelatedThreadIDs.count < 256 { unrelatedThreadIDs.insert(threadID) }
    }

    private func clearForeignRouting() {
        for task in ancestryReads.values { task.cancel() }
        ancestryReads.removeAll()
        foreignInbound.removeAll()
        knownChildThreadIDs.removeAll()
        unrelatedThreadIDs.removeAll()
    }

    private func captureChildFileChange(method: String, params: JSONValue, threadID: String) {
        guard method == "item/started"
                || method == "item/completed"
                || method == "item/fileChange/patchUpdated",
              let itemID = params["itemId"]?.stringValue ?? params["item"]?["id"]?.stringValue,
              let turnID = params["turnId"]?.stringValue
        else { return }

        let changes: JSONValue?
        if method == "item/fileChange/patchUpdated" {
            changes = params["changes"]
        } else if params["item"]?["type"]?.stringValue == "fileChange" {
            changes = params["item"]?["changes"]
        } else {
            changes = nil
        }
        guard let changes else { return }
        childFileChanges[ChildFileChangeKey(threadID: threadID, turnID: turnID, itemID: itemID)] = changes
    }

    private func routeChild(notification method: String, params: JSONValue, threadID: String) {
        defer { watchWorkingChildren() }
        switch method {
        case "thread/status/changed":
            hydrateChild(threadID: threadID, retry: params["status"]?["type"]?.stringValue == "active")
            CodexSubagentStore.shared.receiveThreadMetadata(
                tabID: tabID, threadID: threadID,
                thread: .object(["status": params["status"] ?? .null])
            )
        case "turn/started":
            hydrateChild(threadID: threadID, retry: true)
            CodexSubagentStore.shared.receiveTurnLifecycle(tabID: tabID, threadID: threadID, working: true)
        case "turn/completed":
            cancelTurnElicitations(threadID: threadID, turnID: params["turn"]?["id"]?.stringValue)
            hydrateChild(threadID: threadID)
            backgroundTasks.refresh(threadID: threadID)
            detachedProcesses?.refresh()
            CodexSubagentStore.shared.receiveTurnLifecycle(tabID: tabID, threadID: threadID, working: false, status: params["turn"]?["status"]?.stringValue)
        case "item/started", "item/completed":
            hydrateChild(threadID: threadID)
            guard let item = params["item"] else { return }
            if item["type"]?.stringValue == "commandExecution" {
                backgroundTasks.refresh(threadID: threadID)
                if method == "item/completed" { detachedProcesses?.refresh() }
            }
            CodexSubagentStore.shared.receiveChildItem(tabID: tabID, threadID: threadID, item: item, turnID: params["turnId"]?.stringValue, lifecycle: method == "item/started" ? .started : .completed)
            discoverSubagents(in: item)
        case "item/agentMessage/delta", "item/plan/delta":
            guard let itemID = params["itemId"]?.stringValue else { return }
            CodexSubagentStore.shared.appendText(tabID: tabID, threadID: threadID, itemID: itemID, turnID: params["turnId"]?.stringValue, type: method == "item/plan/delta" ? "plan" : "agentMessage", field: "text", delta: params["delta"]?.stringValue ?? "")
        case "item/reasoning/textDelta", "item/reasoning/summaryTextDelta":
            guard let itemID = params["itemId"]?.stringValue else { return }
            let summary = method == "item/reasoning/summaryTextDelta"
            CodexSubagentStore.shared.appendText(tabID: tabID, threadID: threadID, itemID: itemID, turnID: params["turnId"]?.stringValue, type: "reasoning", field: summary ? "summary" : "content", index: params[summary ? "summaryIndex" : "contentIndex"]?.intValue ?? 0, delta: params["delta"]?.stringValue ?? "")
        case "item/commandExecution/outputDelta":
            guard let itemID = params["itemId"]?.stringValue else { return }
            CodexSubagentStore.shared.append(tabID: tabID, threadID: threadID, itemID: itemID, turnID: params["turnId"]?.stringValue, field: "aggregatedOutput", delta: params["delta"]?.stringValue ?? "")
        case "item/fileChange/patchUpdated":
            guard let itemID = params["itemId"]?.stringValue, let changes = params["changes"] else { return }
            CodexSubagentStore.shared.set(tabID: tabID, threadID: threadID, itemID: itemID, turnID: params["turnId"]?.stringValue, field: "changes", value: changes)
        default: break
        }
    }

    private func route(notification method: String, params: JSONValue) {
        if let turnID = params["turnId"]?.stringValue ?? params["turn"]?["id"]?.stringValue { knownTurnIDs.insert(turnID) }
        switch method {
        case "remoteControl/status/changed":
            remoteControl.receive(params)
        case "skills/changed":
            Task { await refreshSkills() }
        case "thread/name/updated":
            if let title = CodexThreadTitle.name(params["threadName"]?.stringValue) {
                hasServerTitle = true
                serverTitle = title
                titleRevision += 1
                TitleStore.shared.setTitle(title, forTab: tabID, source: .reply)
            }
        case "thread/settings/updated":
            recordApprovalSettings(params["threadSettings"] ?? .null)
        case "thread/started":
            break
        case "turn/started":
            pendingCompact = nil
            let startedID = params["turn"]?["id"]?.stringValue
            if pendingTurnStartSequence != nil { assignStartedTurn(startedID) }
            currentTurnID = startedID
            isWorking = true
            awaitFailedTurnsEnd()
            if workingSince == nil { workingSince = .now }
            streamingText = ""
            streamingThinking = ""
            reportPendingPermissions()
            deliverPendingInterruptIfPossible()
        case "turn/completed":
            if let sessionID { backgroundTasks.refresh(threadID: sessionID) }
            detachedProcesses?.refresh()
            let ended = sentMessageIDs(inTurn: params["turn"]?["id"]?.stringValue)
            let turn = params["turn"] ?? .null
            if !isLateCompletion(turn) { endTurn(turn, threadID: threadID(in: params) ?? sessionID) }
            Task {
                await itemStore.flush(tabID: tabID)
                retireSentMessages(ended)
                await CodexSubagentStore.shared.flush(tabID: tabID)
            }
        case "item/agentMessage/delta":
            if let itemID = params["itemId"]?.stringValue {
                itemStore.appendText(
                    tabID: tabID, itemID: itemID, turnID: params["turnId"]?.stringValue,
                    type: "agentMessage", field: "text",
                    delta: params["delta"]?.stringValue ?? ""
                )
            }
        case "item/reasoning/textDelta", "item/reasoning/summaryTextDelta":
            if let itemID = params["itemId"]?.stringValue {
                let isSummary = method == "item/reasoning/summaryTextDelta"
                itemStore.appendText(
                    tabID: tabID, itemID: itemID, turnID: params["turnId"]?.stringValue,
                    type: "reasoning",
                    field: isSummary ? "summary" : "content",
                    index: params[isSummary ? "summaryIndex" : "contentIndex"]?.intValue ?? 0,
                    delta: params["delta"]?.stringValue ?? ""
                )
            }
        case "item/plan/delta":
            if let itemID = params["itemId"]?.stringValue {
                itemStore.appendText(
                    tabID: tabID, itemID: itemID, turnID: params["turnId"]?.stringValue,
                    type: "plan", field: "text",
                    delta: params["delta"]?.stringValue ?? ""
                )
            }
        case "turn/plan/updated":
            guard isWorking, let sessionID, params["threadId"]?.stringValue == sessionID,
                  let currentTurnID, params["turnId"]?.stringValue == currentTurnID,
                  let plan = params["plan"]?.arrayValue else { return }
            let progress = CodexTurnProgress(plan: plan)
            turnProgress = progress.steps.isEmpty ? nil : progress
        case "thread/tokenUsage/updated":
            let usage = params["tokenUsage"]
            contextWindow = usage?["modelContextWindow"]?.intValue
            contextUsedTokens = usage?["last"]?["totalTokens"]?.intValue
        case "account/rateLimits/updated":
            rateLimit = accountRateLimits.receive(params)
            CodexQuotaStore.shared.record(params)
        case "error":
            lastError = params["error"]?["message"]?.stringValue
            // A retry is still the same turn in flight, so it is not a failure
            // the user has to act on.
            if params["willRetry"] != .bool(true) {
                receiveFinalError(turnID: params["turnId"]?.stringValue)
            }
        case "serverRequest/resolved":
            dropPermission(requestID: params["requestId"])
        case "item/started", "item/completed":
            if let item = params["item"] {
                if item["type"]?.stringValue == "commandExecution", let sessionID {
                    backgroundTasks.refresh(threadID: sessionID)
                    if method == "item/completed" { detachedProcesses?.refresh() }
                }
                discoverSubagents(in: item)
                let lifecycle: CodexItemStore.ItemLifecycle = method == "item/started" ? .started : .completed
                itemStore.upsert(
                    tabID: tabID,
                    item: item,
                    turnID: params["turnId"]?.stringValue,
                    lifecycle: lifecycle
                )
                if lifecycle == .completed, item["type"]?.stringValue == "plan" {
                    planProposal = itemStore.latestPendingPlan(forTab: tabID)
                }
                if params["turnId"]?.stringValue == currentTurnID {
                    if lifecycle == .completed, let currentTurnID,
                       let question = CodexAsyncQuestion(item: item, turnID: currentTurnID) {
                        if seenAsyncQuestionIDs.insert(question.id).inserted { asyncQuestions.append(question) }
                        // Async questions can carry final_answer even after the turn's actual reply.
                        if finalReply != nil { return }
                    }
                    followTurn(item, lifecycle)
                }
            }
        case "item/commandExecution/outputDelta":
            if let itemID = params["itemId"]?.stringValue {
                itemStore.append(
                    tabID: tabID,
                    itemID: itemID,
                    turnID: params["turnId"]?.stringValue,
                    field: "aggregatedOutput",
                    delta: params["delta"]?.stringValue ?? ""
                )
            }
        case "item/fileChange/patchUpdated":
            if let itemID = params["itemId"]?.stringValue, let changes = params["changes"] {
                itemStore.set(
                    tabID: tabID,
                    itemID: itemID,
                    turnID: params["turnId"]?.stringValue,
                    field: "changes",
                    value: changes
                )
            }
        default:
            break
        }
    }

    private func followTurn(_ item: JSONValue, _ lifecycle: CodexItemStore.ItemLifecycle) {
        let type = item["type"]?.stringValue
        if type == "userMessage" {
            let isAskedFor = CodexItemStore.isAskedFor(userMessage: item)
            keepsFinalReply = !isAskedFor && (keepsFinalReply || (finalReply != nil && !hasUsedToolSinceFinalReply))
        } else if type == "agentMessage", lifecycle == .completed, item["phase"]?.stringValue != "commentary", !keepsFinalReply {
            finalReply = item["text"]?.stringValue
            finalReplyID = item["id"]?.stringValue.map { CodexItemStore.messageID(itemID: $0, turnID: currentTurnID) }
            hasUsedToolSinceFinalReply = false
        } else if let type, let id = item["id"]?.stringValue, CodexItemStore.isLocalToolCall(type) {
            hasUsedToolSinceFinalReply = true
            if lifecycle == .started {
                openToolItemIDs.insert(id)
                steerMessagesAwaitingToolCall()
            } else {
                openToolItemIDs.remove(id)
            }
        }
    }

    private func forgetTurnProgress() {
        finalReply = nil
        finalReplyID = nil
        keepsFinalReply = false
        hasUsedToolSinceFinalReply = false
        openToolItemIDs = []
        isStopping = false
    }

    /// Codex also reports requests it rejected this way, a `/compact` for
    /// one, with an ID that is no turn's and no `turn/completed` to follow.
    private func receiveFinalError(turnID: String?) {
        pendingCompact = nil
        if let turnID, turnsEndedByTimeout[turnID] != nil { return }
        guard !isWorking else {
            if let turnID, let currentTurnID, turnID != currentTurnID { return }
            turnFailure = TurnFailure(turnID: turnID, message: lastError)
            awaitFailedTurnsEnd()
            return
        }
        queuePaused = true
        StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
        reportChildOutcome(text: lastError, isError: true)
    }

    /// Ends the running turn if it failed and its `turn/completed` never
    /// comes. While a `turn/start` waits for its ID, nothing says yet whether
    /// the error was that turn's.
    private func awaitFailedTurnsEnd() {
        guard let failure = turnFailure, currentTurnID != nil || pendingTurnStartSequence == nil else { return }
        if let failedID = failure.turnID, let currentTurnID, failedID != currentTurnID {
            turnFailure = nil
            return
        }
        cancelFailedTurnTimeout()
        pendingFailedTurnTimeout = failedTurnScheduler.schedule(after: Self.failedTurnTimeout) { [weak self] in
            Task { @MainActor [weak self] in self?.endFailedTurn(failure) }
        }
    }

    private func cancelFailedTurnTimeout() {
        pendingFailedTurnTimeout?()
        pendingFailedTurnTimeout = nil
    }

    private func endFailedTurn(_ failure: TurnFailure) {
        // The timeout can fire just as the turn ends and another one starts.
        guard let turnFailure, turnFailure.turnID == failure.turnID, isWorking else { return }
        var turn: [String: JSONValue] = ["status": .string("failed")]
        if let id = currentTurnID ?? failure.turnID {
            turn["id"] = .string(id)
            turnsEndedByTimeout.updateValue(nil, forKey: id)
        }
        endTurn(.object(turn), threadID: sessionID)
    }

    /// True for the late `turn/completed` of a turn Plume already ended, which
    /// must not end the one after it.
    private func isLateCompletion(_ turn: JSONValue) -> Bool {
        guard let id = turn["id"]?.stringValue, id != currentTurnID, turnsEndedByTimeout[id] != nil else { return false }
        if pendingTurnStartSequence != nil, currentTurnID == nil {
            turnsEndedByTimeout.updateValue(turn, forKey: id)
        } else {
            turnsEndedByTimeout.removeValue(forKey: id)
        }
        return true
    }

    private func endTurn(_ turn: JSONValue, threadID: String?) {
        let completedID = turn["id"]?.stringValue
        cancelTurnElicitations(threadID: threadID, turnID: completedID)
        if let id = completedID ?? currentTurnID {
            itemStore.completeTurn(
                tabID: tabID, turnID: id, items: turn["items"]?.arrayValue ?? [],
                onlyIfKnown: currentTurnID != nil && currentTurnID != id
            )
        }
        if let currentTurnID, let completedID, currentTurnID != completedID { return }
        let failureMessage = turn["error"]?["message"]?.stringValue ?? turnFailure?.message
        // Before the queue moves on, so they can ride its next message.
        reportMissedTurn()
        pendingCompact = nil
        isWorking = false
        workingSince = nil
        currentTurnID = nil
        interruptRequested = false
        cancelChildSessionTools()
        pendingPermissions.removeAll { permission in
            guard permission.codexElicitation == nil else { return false }
            permissionKinds.removeValue(forKey: permission.id)
            permissionRequestIDs.removeValue(forKey: permission.id)
            return true
        }
        let status = turn["status"]?.stringValue
        if status == "failed" || status == "interrupted", let completedID {
            asyncQuestions.removeAll { $0.turnID == completedID }
        }
        let reply = status == "failed" ? failureMessage : finalReply
        var outcome = takeChildOutcome(
            text: reply, isError: status == "failed", interrupted: status == "interrupted",
            replyID: status == "failed" ? nil : finalReplyID
        )
        outcome.askedTurnFollows = queue.contains(where: \.parts.areAskedFor) && sendsQueueAsOneTurn
        switch status {
        case "failed":
            queuePaused = true
            sendsQueueAsOneTurn = false
            lastError = failureMessage
            StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
        case "interrupted":
            StatusEngine.shared.setStatus(.interrupted, taskID: taskID, tabID: tabID)
            queuePaused = !sendsQueueAsOneTurn
            if queuePaused { returnToHost(queue.takeUnasked(), .undelivered) }
            if pendingTurnStartSequence == nil { flushQueue() }
        default:
            if startFailure == nil {
                PendingFirstMessageStore.shared.forget(tabID: tabID)
            }
            StatusEngine.shared.setStatus(.awaitingReply, taskID: taskID, tabID: tabID)
            if pendingTurnStartSequence == nil { flushQueue() }
            requestTitleIfDue()
        }
        if !pendingPermissions.isEmpty { reportPendingPermissions() }
        onTurnFinished?(outcome)
    }

    private func cancelTurnElicitations(threadID: String?, turnID: String?) {
        guard let threadID, let turnID else { return }
        for permission in pendingPermissions {
            guard let request = permission.codexElicitation,
                  request.threadID == threadID, request.turnID == turnID else { continue }
            answerElicitation(permission, action: .cancel)
        }
    }

    private func takeChildOutcome(
        text: String?, isError: Bool, interrupted: Bool = false, exited: Bool = false, replyID: String? = nil
    ) -> AgentTurnOutcome {
        let outcome = AgentTurnOutcome(
            text: text, isError: isError, wasInterrupted: interrupted,
            isHostDriven: !activeHosts.isEmpty, isParentDriven: activeHosts.contains(where: \.isFromParent),
            exitedMidTurn: exited,
            replyID: (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : replyID
        )
        activeHosts = []
        forgetTurnProgress()
        return outcome
    }

    private func reportChildOutcome(text: String?, isError: Bool, exited: Bool = false) {
        let outcome = takeChildOutcome(text: text, isError: isError, exited: exited)
        onTurnFinished?(outcome)
    }

    private func captureUnsentParentBrief() {
        if activeHosts.isEmpty, hasPendingParentBrief { activeHosts = unreadHostMessages }
    }

    private func requestTitleIfDue() {
        guard titleTask == nil, let threadID = sessionID,
              let context = titleContextProvider?(tabID) else { return }
        let plan = planProposal
        let description = titleRequester.descriptionForTitleRequest(.init(
            transport: context.transport, userTaskName: context.userTaskName,
            openingMessage: openingMessage,
            planFilePath: plan?.id, planTitle: plan.flatMap { PlanSummary.title(of: $0.markdown) },
            hasExistingTitle: hasServerTitle
        ))
        guard let description else { return }
        let revision = titleRevision
        titleTask = Task { [weak self, generateTitle] in
            let title = await generateTitle(description)
            guard let self else { return }
            defer {
                self.titleTask = nil
                // A plan turn that ended while this request ran was skipped.
                if !Task.isCancelled, !self.hasExited { self.requestTitleIfDue() }
            }
            guard !Task.isCancelled, !self.hasExited,
                  self.sessionID == threadID, self.titleRevision == revision,
                  let context = self.titleContextProvider?(self.tabID),
                  context.userTaskName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                  let title else { return }
            do {
                _ = try await self.client.send("thread/name/set", .object([
                    "threadId": .string(threadID), "name": .string(title)
                ]))
                guard !Task.isCancelled, !self.hasExited,
                      self.titleRevision == revision || self.serverTitle == title,
                      let context = self.titleContextProvider?(self.tabID),
                      context.userTaskName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
                else { return }
                self.hasServerTitle = true
                self.serverTitle = title
                TitleStore.shared.setTitle(title, forTab: self.tabID, source: .reply)
            } catch { /* A title failure must never fail the user's turn. */ }
        }
    }

    private func handle(request id: CodexRPC.RequestID, method: String, params: JSONValue) {
        guard !hasExited, !client.usesSharedServer || hasStartedHandshake else { return }
        if let incomingThreadID = threadID(in: params) {
            guard let sessionID else {
                if hasStartedHandshake {
                    deferredInbound.append(.request(id, method, params))
                    return
                }
                route(request: id, method: method, params: params, agentID: nil)
                return
            }
            guard incomingThreadID == sessionID else {
                guard knownChildThreadIDs.contains(incomingThreadID) else {
                    validateForeign(.request(id, method, params), threadID: incomingThreadID)
                    return
                }
                if isApprovalMethod(method) {
                    route(request: id, method: method, params: params, agentID: incomingThreadID)
                } else {
                    client.respondUnsupported(to: id, method: method)
                }
                return
            }
        }
        route(request: id, method: method, params: params, agentID: nil)
    }

    private func isApprovalMethod(_ method: String) -> Bool {
        switch method {
        case "item/commandExecution/requestApproval",
             "item/fileChange/requestApproval",
             "item/permissions/requestApproval",
             "item/tool/requestUserInput",
             "mcpServer/elicitation/request":
            return true
        default:
            return false
        }
    }

    private func route(
        request id: CodexRPC.RequestID,
        method: String,
        params: JSONValue,
        agentID: String?
    ) {
        switch method {
        case "item/tool/call":
            guard allowsPlumeTools, let sessionID, params["threadId"]?.stringValue == sessionID,
                  let currentTurnID, params["turnId"]?.stringValue == currentTurnID
            else {
                client.respondUnsupported(to: id, method: method)
                return
            }
            if params["tool"]?.stringValue == CodexPresenceTool.name {
                client.respond(to: id, result: CodexPresenceTool.call(params))
            } else if let agentTools, let tool = agentTools.tool(params) {
                handleAgentTool(tool, tools: agentTools, id: id, params: params)
            } else {
                handleChildTool(id, params: params)
            }
        case "item/commandExecution/requestApproval":
            enqueue(permission: commandPermission(params, agentID: agentID), id: id)
        case "item/fileChange/requestApproval":
            enqueue(permission: fileChangePermission(params, agentID: agentID), id: id)
        case "item/permissions/requestApproval":
            let permission = expandedPermissionsPermission(params, agentID: agentID)
            enqueue(
                permission: permission,
                id: id,
                kind: .permissions(params["permissions"] ?? .object([:]))
            )
        case "item/tool/requestUserInput":
            enqueue(permission: questionPermission(params, agentID: agentID), id: id, kind: .question)
        case "mcpServer/elicitation/request":
            guard permissionRequestIDs[permissionKey(id)] == nil else { return }
            guard let request = CodexElicitationRequest(params: params) else {
                client.respondUnsupported(to: id, method: method)
                return
            }
            if case .unsupported = request.mode {
                client.respond(to: id, result: .object(["action": .string("decline")]))
                return
            }
            enqueue(permission: PendingPermission(
                id: "",
                toolName: method,
                displayName: request.serverName,
                input: [:],
                description: request.message,
                decisionReason: nil,
                toolUseID: nil,
                agentID: agentID,
                interactive: nil,
                codexElicitation: request
            ), id: id)
        default:
            // Every server request must be answered, or the turn stalls.
            client.respondUnsupported(to: id, method: method)
        }
    }

    private func handleAgentTool(_ tool: CodexAgentTool, tools: CodexAgentTools, id: CodexRPC.RequestID, params: JSONValue) {
        let key = permissionKey(id)
        guard runningChildTools[key] == nil, childToolApprovals[key] == nil else { return }
        let call: CodexAgentTools.Call
        switch tools.parse(tool, params["arguments"]) {
        case .success(let parsed): call = parsed
        case .failure(let refusal):
            client.respond(to: id, result: CodexPresenceTool.result(refusal.message, success: false))
            return
        }
        switch tools.decide(call, running: runningSettings(forTurn: params["turnId"]?.stringValue), selected: selectedSettings) {
        case .refuse(let reason):
            client.respond(to: id, result: CodexPresenceTool.result(reason, success: false))
        case .run(let call):
            // At once, so the recipient can't change after `decide` checked it.
            let result = tools.run(call)
            client.respond(to: id, result: CodexPresenceTool.result(result.text, success: !result.isError))
        case .ask(let request):
            childToolApprovals[key] = .init(declinedText: request.declinedText) { _ in tools.run(request.call) }
            enqueue(permission: PendingPermission(
                id: key, toolName: tool.rawValue, displayName: request.title,
                input: request.details, description: request.description, decisionReason: request.reason,
                toolUseID: plumeToolUseID(params), agentID: nil, interactive: nil
            ), id: id)
        }
    }

    private func plumeToolUseID(_ params: JSONValue) -> String? {
        params["callId"]?.stringValue.flatMap { callID in
            currentTurnID.map { "\($0)#\(callID)" }
        } ?? toolUseID(in: params)
    }

    private func handleChildTool(_ id: CodexRPC.RequestID, params: JSONValue) {
        guard let tools = childSessionTools, let call = tools.call(params, toolUseID: plumeToolUseID(params)) else {
            client.respond(to: id, result: CodexPresenceTool.result("Unknown or invalid Plume tool.", success: false))
            return
        }
        let key = permissionKey(id)
        guard runningChildTools[key] == nil, childToolApprovals[key] == nil else { return }
        let terms = tools.startTerms(call.arguments)
        let approvable = PlumeToolRun(declinedText: ChildSessionFormats.startDeclined) { await tools.run(call, $0 ? terms : nil) }
        switch PlumeMCPServer.decision(
            toolName: call.tool.qualifiedName,
            input: call.arguments,
            permissionMode: childSessionCollaborationMode == .plan ? .plan : .manual
        ) {
        case .deny(let message):
            client.respond(to: id, result: CodexPresenceTool.result(message, success: false))
        case .allow:
            runChildTool(approvable, id: id, approved: false)
        case nil:
            childToolApprovals[key] = approvable
            enqueue(permission: PendingPermission(
                id: key, toolName: call.tool.codexName, displayName: ChildSessionFormats.startApprovalTitle,
                input: call.arguments, description: nil, decisionReason: terms?.reason,
                toolUseID: call.toolUseID, agentID: nil, interactive: nil
            ), id: id)
        }
    }

    private func resolveChildToolApproval(_ key: String, requestID: CodexRPC.RequestID, approved: Bool, denial: String = "") -> Bool {
        guard let tool = childToolApprovals.removeValue(forKey: key) else { return false }
        permissionKinds.removeValue(forKey: key)
        pendingPermissions.removeAll { $0.id == key }
        reportPendingPermissions()
        if approved {
            runChildTool(tool, id: requestID, approved: true)
        } else {
            client.respond(to: requestID, result: CodexPresenceTool.result(tool.declinedText(denial: denial), success: false))
        }
        return true
    }

    private func runChildTool(_ tool: PlumeToolRun, id: CodexRPC.RequestID, approved: Bool) {
        let key = permissionKey(id)
        runningChildTools[key] = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await tool.run(approved)
            guard let self, !Task.isCancelled else { return }
            self.runningChildTools[key] = nil
            self.client.respond(to: id, result: CodexPresenceTool.result(result.text, success: !result.isError))
        }
    }

    private func cancelChildSessionTools() {
        for task in runningChildTools.values { task.cancel() }
        runningChildTools.removeAll()
        childToolApprovals.removeAll()
        pendingOffers.removeAll()
    }

    func setOffer(_ toolUseID: String, waitsForUser: Bool) {
        guard isWorking, !hasExited else { return }
        if waitsForUser {
            pendingOffers.insert(toolUseID)
        } else {
            pendingOffers.remove(toolUseID)
        }
        reportPendingPermissions()
    }

    private func enqueue(
        permission: PendingPermission,
        id: CodexRPC.RequestID,
        kind: PermissionRequestKind = .decision
    ) {
        let key = permissionKey(id)
        guard permissionRequestIDs[key] == nil else { return }
        let keyedPermission = PendingPermission(
            id: key,
            toolName: permission.toolName,
            displayName: permission.displayName,
            input: permission.input,
            description: permission.description,
            decisionReason: permission.decisionReason,
            toolUseID: permission.toolUseID,
            agentID: permission.agentID,
            interactive: permission.interactive,
            decisions: permission.decisions,
            codexElicitation: permission.codexElicitation
        )
        permissionRequestIDs[key] = id
        permissionKinds[key] = kind
        pendingPermissions.append(keyedPermission)
        reportPendingPermissions()
    }

    /// Request IDs are JSON-RPC values, so numeric 5 and string "5" are
    /// distinct approval requests even though both have the same display text.
    private func permissionKey(_ id: CodexRPC.RequestID) -> String {
        switch id {
        case .number(let value): "number:\(value)"
        case .string(let value): "string:\(value)"
        }
    }

    private func toolUseID(in params: JSONValue) -> String? {
        guard let itemID = params["itemId"]?.stringValue else { return nil }
        guard let turnID = params["turnId"]?.stringValue, !turnID.isEmpty else { return itemID }
        return "\(turnID)#\(itemID)"
    }

    private func reportPendingPermissions() {
        guard !hasExited else { return }
        var status: TaskStatus? = pendingOffers.isEmpty ? nil : .questionAsked
        for permission in pendingPermissions {
            let candidate: TaskStatus = switch permission.interactive {
            case .plan: .planApproval
            case .questions: .questionAsked
            case nil: permission.codexElicitation == nil ? .permissionNeeded : .questionAsked
            }
            if candidate.priority > (status?.priority ?? -1) { status = candidate }
        }
        StatusEngine.shared.setStatus(
            status ?? (isWorking ? .working : .awaitingReply),
            taskID: taskID,
            tabID: tabID
        )
    }

    private func threadID(in params: JSONValue) -> String? {
        params["threadId"]?.stringValue ?? params["thread"]?["id"]?.stringValue
    }

    private func drainDeferredInbound() {
        let inbound = deferredInbound
        deferredInbound.removeAll()
        for event in inbound {
            switch event {
            case .notification(let method, let params): handle(notification: method, params: params)
            case .request(let id, let method, let params): handle(request: id, method: method, params: params)
            }
        }
    }

    private func expandedPermissionsPermission(_ params: JSONValue, agentID: String?) -> PendingPermission {
        let itemID = params["itemId"]?.stringValue ?? UUID().uuidString
        return PendingPermission(
            id: itemID,
            toolName: "Permissions",
            displayName: "Expand permissions",
            input: ["permissions": params["permissions"] ?? .object([:])],
            description: params["reason"]?.stringValue,
            decisionReason: nil,
            toolUseID: toolUseID(in: params),
            agentID: agentID,
            interactive: nil,
            decisions: [
                .init(id: "turn", label: "Allow for Turn", allowsAction: true),
                .init(id: "session", label: "Allow for Session", allowsAction: true),
                .init(id: "decline", label: "Deny", allowsAction: false)
            ]
        )
    }

    private func questionPermission(_ params: JSONValue, agentID: String?) -> PendingPermission {
        let itemID = params["itemId"]?.stringValue ?? UUID().uuidString
        let questions = params["questions"]?.arrayValue?.compactMap { value -> InteractiveToolPayload.AskedQuestion? in
            guard let id = value["id"]?.stringValue,
                  let question = value["question"]?.stringValue
            else { return nil }
            let options = value["options"]?.arrayValue?.compactMap { option -> InteractiveToolPayload.AskedQuestion.Option? in
                guard let label = option["label"]?.stringValue else { return nil }
                return .init(label: label, description: option["description"]?.stringValue ?? "")
            } ?? []
            return .init(
                id: id,
                header: value["header"]?.stringValue ?? "",
                question: question,
                multiSelect: false,
                options: options
            )
        } ?? []
        return PendingPermission(
            id: itemID,
            toolName: "RequestUserInput",
            displayName: "Question",
            input: [:],
            description: nil,
            decisionReason: nil,
            toolUseID: toolUseID(in: params),
            agentID: agentID,
            interactive: questions.isEmpty ? nil : .questions(questions)
        )
    }

    private func commandPermission(_ params: JSONValue, agentID: String?) -> PendingPermission {
        let command = params["command"]?.stringValue ?? ""
        return PendingPermission(
            id: params["itemId"]?.stringValue ?? UUID().uuidString,
            toolName: "Shell",
            displayName: "Run command",
            input: ["command": .string(command)],
            description: command,
            decisionReason: params["reason"]?.stringValue,
            toolUseID: toolUseID(in: params),
            agentID: agentID,
            interactive: nil,
            decisions: decisionOptions(in: params, fallback: ["accept", "decline"])
        )
    }

    /// The patch is not in the request — it arrived earlier on the item this
    /// names, which Plume does not track yet.
    private func fileChangePermission(_ params: JSONValue, agentID: String?) -> PendingPermission {
        let itemID = params["itemId"]?.stringValue ?? UUID().uuidString
        let turnID = params["turnId"]?.stringValue
        let input: [String: JSONValue]
        if let agentID,
           let turnID,
           let changes = childFileChanges[ChildFileChangeKey(threadID: agentID, turnID: turnID, itemID: itemID)] {
            // Keep the server's raw change payload for child approvals. The
            // child item is intentionally absent from the root item store.
            input = ["changes": changes]
        } else {
            input = itemStore.fileChangeInput(
                tabID: tabID,
                itemID: itemID,
                turnID: turnID
            )
        }
        return PendingPermission(
            id: itemID,
            toolName: "Edit",
            displayName: "Apply file changes",
            input: input,
            description: nil,
            decisionReason: params["reason"]?.stringValue,
            toolUseID: toolUseID(in: params),
            agentID: agentID,
            interactive: nil,
            decisions: decisionOptions(
                in: params,
                fallback: ["accept", "acceptForSession", "decline", "cancel"]
            )
        )
    }

    private func decisionOptions(in params: JSONValue, fallback: [String]) -> [PermissionDecisionOption] {
        let ids = params["availableDecisions"]?.arrayValue?.compactMap(\.stringValue) ?? fallback
        return ids.map { id in
            PermissionDecisionOption(
                id: id,
                label: decisionLabel(id),
                allowsAction: id == "accept" || id == "acceptForSession"
            )
        }
    }

    private func decisionLabel(_ id: String) -> String {
        switch id {
        case "accept": "Allow"
        case "acceptForSession": "Allow for Session"
        case "decline": "Deny"
        case "cancel": "Cancel"
        default: id
        }
    }

    private func dropPermission(requestID: JSONValue?) {
        guard let requestID, let id = CodexRPC.RequestID(json: requestID) else { return }
        let key = permissionKey(id)
        runningChildTools.removeValue(forKey: key)?.cancel()
        childToolApprovals.removeValue(forKey: key)
        guard permissionRequestIDs.removeValue(forKey: key) != nil else { return }
        permissionKinds.removeValue(forKey: key)
        pendingPermissions.removeAll { $0.id == key }
        reportPendingPermissions()
    }

    private func reportFailure(_ error: Error) {
        hasActiveWriterConflict = CodexThreadOwnership.isActiveWriterConflict(error, threadID: requestedResumeThreadID)
        isWorking = false
        workingSince = nil
        interruptRequested = false
        queuePaused = true
        sendsQueueAsOneTurn = false
        lastError = hasActiveWriterConflict
            ? "Continue in the app or terminal using this conversation. Close it there, then try again here."
            : (error as? CodexAppServerClient.Failure).map(String.init(describing:)) ?? error.localizedDescription
        StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
    }

    private func handleExit(status: Int32, message: String?) {
        pendingCompact = nil
        asyncQuestions.removeAll()
        cancelSideQuestions()
        cancelChildSessionTools()
        captureUnsentParentBrief()
        titleTask?.cancel()
        titleTask = nil
        clearForeignRouting()
        stopWatchingChildren()
        if !client.usesSharedServer { remoteControl.stop() }
        backgroundTasks.stop()
        detachedProcesses?.stop()
        CodexSubagentStore.shared.connectionClosed(tabID: tabID)
        reportMissedTurn()
        if isStopping { returnToHost(queue.takeUnasked(), .undelivered) }
        hasExited = true
        exitStatus = status
        isWorking = false
        workingSince = nil
        isReady = false
        pendingTurnStartSequence = nil
        dropSentMessages()
        interruptRequested = false
        sendsQueueAsOneTurn = false
        pendingPermissions.removeAll()
        permissionRequestIDs.removeAll()
        permissionKinds.removeAll()
        childFileChanges.removeAll()
        if let message { lastError = message }
        if lastError == nil { lastError = "Codex disconnected. Reconnect to resume this conversation." }
        // Explicit `stop()` suppresses AgentProcess's exit callback. Any exit
        // that reaches here is an unexpected loss of the app-server, even if
        // the subprocess happened to return zero.
        StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
        reportChildOutcome(text: lastError, isError: true, exited: true)
    }

    private enum SessionFailure: LocalizedError {
        case missingThreadID
        case unsupportedWorkspaceRoots

        var errorDescription: String? {
            switch self {
            case .missingThreadID: "Codex did not return a conversation ID."
            case .unsupportedWorkspaceRoots: "This Codex version cannot apply linked folders. Update Codex before sending this conversation."
            }
        }
    }
}
