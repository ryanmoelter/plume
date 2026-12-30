import Foundation
import Observation
import os

/// One headless Antigravity ACP conversation driving a Plume tab.
@MainActor
@Observable
final class AntigravitySession: AgentSession, StartApprovalAsking {
    let tabID: UUID
    var taskID: UUID
    let client: ACPClient
    let itemStore: AntigravityItemStore
    let catalogStore: AntigravityCatalogStore
    let subagentStore: AntigravitySubagentStore
    let backgroundTaskTracker: AntigravityBackgroundTaskTracker
    let remoteControl: AntigravityRemoteControl
    private let statusEngine: StatusEngine
    private let backgroundTasks: BackgroundTaskTracker
    let brainBaseDirectory: URL

    nonisolated static var defaultBrainBaseDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
    }

    @ObservationIgnored var titleContextProvider: ((UUID) -> (transport: AgentTransport, userTaskName: String?)?)?

    var processIdentifier: Int32? { client.processIdentifier }

    private(set) var sessionID: String?
    private(set) var turnProgress: CodexTurnProgress?
    private(set) var isReady = false
    private(set) var isLoadingHistory = false
    private(set) var isWorking = false {
        didSet { if !isWorking { turnProgress = nil } }
    }
    private(set) var workingSince: Date?
    private(set) var hasExited = false
    private(set) var exitStatus: Int32?
    private(set) var pendingPermissions: [PendingPermission] = []

    /// Chunks stream directly into `AntigravityItemStore` with `isLive: true`,
    /// so the trailing overlay stays empty to avoid duplicating prose.
    let streamingText = ""
    let streamingThinking = ""

    private(set) var sessionCostUSD: Double?
    private(set) var contextWindow: Int?
    private(set) var contextUsedTokens: Int?
    var nominalContextWindow: Int? { nil }
    private(set) var slashCommands: [SlashCommand] = []
    private(set) var lastError: String?
    private(set) var startFailure: ChatStartFailure?

    private(set) var permissionMode: PermissionMode?
    private(set) var model: AgentModel?
    private(set) var effort: AgentEffort?
    private(set) var hasReportedModeAndModel = false

    private(set) var availableModels: [AgentModel] = AgentModel.antigravitySelectable
    private(set) var availableEfforts: [AgentEffort] = AgentProviderKind.antigravity.efforts
    private(set) var availableModes: [AgentPermissionPreset] = AgentPermissionPreset.antigravityPresets
    private(set) var currentModePreset: AgentPermissionPreset?

    private(set) var queue: [QueuedMessage] = []
    var queuedMessages: [[UserContentBlock]] { queue.map(\.display) }
    var queuedMessageIDs: [UUID] { queue.map(\.id) }
    var queueWithdrawals = QueueWithdrawals()

    var mcpServer: PlumeMCPServer?
    @ObservationIgnored private let startApprovals = StartApprovals()
    var childSessionInstructions: String?
    private var mcpBridge: PlumeMCPHTTPBridge?
    var unreadHostMessages: [HostMessage] { queue.flatMap { $0.parts.hosts } }
    var hasPendingParentBrief: Bool { !hasExited && !isReady && unreadHostMessages.contains(where: \.isFromParent) }
    private var activeHosts: [HostMessage] = []
    private var activePreamble: [HostMessage] = []
    /// The chat message the last prompt sent, if it shows one.
    private var activeMessageID: String?
    private var activeHostsDelivered = false
    private var turnBaselineMessageIDs: Set<String> = []
    @ObservationIgnored var onTurnFinished: ((AgentTurnOutcome) -> Void)?
    @ObservationIgnored var onHostMessagesReturned: (([HostMessage], HostMessageReturn) -> Void)?
    @ObservationIgnored var onHostMessagesWritten: (([HostMessage]) -> Void)?
    @ObservationIgnored var userMessagePreamble: (() -> HostMessage?)?

    /// `sendPrompt` records each user turn into `AntigravityItemStore` synchronously
    /// before issuing `session/prompt`, so the transcript already contains every sent message.
    var sentMessages: [OptimisticSentMessage] { [] }
    func settleSentMessages(against transcript: [ChatMessage]) {}

    let supportsPlanApproval = true
    let supportsSendNow = false
    var isRemotelyControlled: Bool { !hasExited && remoteControl.isAvailableForRemoteAccess }

    private(set) var latestPlanMarkdown: String?
    private(set) var latestPlanFilePath: String?

    private(set) var supportsImages = false
    private(set) var agentCapabilities = ACPRPC.AgentCapabilities()

    /// The working directory and `--add-dir` paths this session launched with.
    private(set) var launchDirectory: String?
    private(set) var launchAdditionalDirectories: [String] = []
    /// The `--add-dir` paths last confirmed by a ready process for this
    /// conversation, carried across restarts until the new process becomes ready.
    private(set) var appliedAdditionalDirectories: [String] = []
    /// True while a restart waits for the session to go idle, and after one
    /// failed to launch, until a later idle moment retries it.
    private(set) var isRestartPending = false
    private(set) var hasFailedRestart = false
    /// True from a restart stopping this process until the new one replaces
    /// this session. Messages sent meanwhile queue for the new process.
    private(set) var isRestarting = false
    private(set) var restartRefusal: HeadlessRestart.Refusal?
    @ObservationIgnored private var pendingRestart: (() -> Bool)?
    @ObservationIgnored private var isObservingForRestart = false

    /// While true, failing to reopen the conversation ends this session with
    /// an error rather than opening a new conversation in its place.
    private var keepsConversation = false
    private var replacementSettings: ConversationSettings?
    /// Whether nothing has been sent in the open conversation yet, here or
    /// before a relaunch.
    private(set) var isConversationUnused = false
    @ObservationIgnored private var onConversationUsed: (() -> Void)?
    /// Handed the user's unanswered messages that a reopened chat turned out
    /// not to hold.
    @ObservationIgnored private var onMessagesNotSaved: (([[UserContentBlock]]) -> Void)?
    private var wasRefusedReopening = false

    private var hasStartedHandshake = false
    private var hasUserSubmitted = false
    /// IDs of queued messages paused by Stop or an error turn. Tracked per
    /// message so inserting and then removing a new message leaves the paused
    /// message paused.
    private var pausedMessageIDs: Set<UUID> = []
    private var sendsQueueAsOneTurn = false
    private var hasPendingPlanFeedback = false
    private var promptSequence = 0

    private var isNextQueuedMessagePaused: Bool {
        guard let firstID = queue.first?.id else { return false }
        return pausedMessageIDs.contains(firstID)
    }

    private func pauseQueue() {
        pausedMessageIDs.formUnion(queue.map(\.id))
    }

    private var modelConfigID: String?
    private var effortConfigID: String?
    private var modeConfigID: String?

    private var desiredModel: AgentModel?
    private var desiredModeID: String?
    private var desiredEffort: AgentEffort?

    private var confirmedModel: AgentModel?
    private var confirmedEffort: AgentEffort?
    private var confirmedModePreset: AgentPermissionPreset?
    /// Nil until the agent reports a mode, and in one Plume doesn't recognize.
    var confirmedPermissionMode: PermissionMode? {
        confirmedModePreset.flatMap { Self.permissionMode(forModeID: $0.id) }
    }
    private var lastNonPlanModePreset: AgentPermissionPreset?
    private var requestedNonPlanModeID: String?

    private var modelMutationGeneration = 0
    private var settledModelGeneration = 0
    private var effortMutationGeneration = 0
    private var settledEffortGeneration = 0
    private var modeMutationGeneration = 0
    private var settledModeGeneration = 0

    private var permissionRequestIDs: [String: ACPRPC.RequestID] = [:]
    private var permissionOptionsByID: [String: [ACPRPC.PermissionOption]] = [:]
    private var elicitationRequests: [String: (requestID: ACPRPC.RequestID, form: ACPRPC.ElicitationForm)] = [:]

    @ObservationIgnored private var handshakeTask: Task<Void, Never>?
    @ObservationIgnored private var activePromptTask: Task<Void, Never>?
    @ObservationIgnored private var brainPlanDiscoveryTask: Task<Void, Never>?

    init(
        tabID: UUID,
        taskID: UUID,
        client: ACPClient? = nil,
        itemStore: AntigravityItemStore = .shared,
        catalogStore: AntigravityCatalogStore = .shared,
        subagentStore: AntigravitySubagentStore = .shared,
        backgroundTaskTracker: AntigravityBackgroundTaskTracker = .shared,
        remoteControl: AntigravityRemoteControl = .shared,
        statusEngine: StatusEngine = .shared,
        backgroundTasks: BackgroundTaskTracker = .shared,
        brainBaseDirectory: URL = AntigravitySession.defaultBrainBaseDirectory
    ) {
        let resolvedClient = client ?? ACPClient.makeDefaultClient()
        self.tabID = tabID
        self.taskID = taskID
        self.client = resolvedClient
        self.itemStore = itemStore
        self.catalogStore = catalogStore
        self.subagentStore = subagentStore
        self.backgroundTaskTracker = backgroundTaskTracker
        self.remoteControl = remoteControl
        self.statusEngine = statusEngine
        self.backgroundTasks = backgroundTasks
        self.brainBaseDirectory = brainBaseDirectory
        self.availableModels = catalogStore.models(for: tabID)
        self.availableEfforts = catalogStore.efforts(for: tabID)
        self.availableModes = catalogStore.modes(for: tabID)

        resolvedClient.onNotification = { [weak self] method, params in
            self?.handleNotification(method: method, params: params)
        }
        resolvedClient.onServerRequest = { [weak self] id, method, params in
            self?.handleServerRequest(id: id, method: method, params: params) ?? false
        }
        resolvedClient.onExit = { [weak self] status, stderr in
            self?.handleExit(status: status, stderr: stderr)
        }
    }

    /// The settings a new conversation opens with.
    struct ConversationSettings {
        var model: AgentModel?
        var modeID: String?
        var effort: AgentEffort?
    }

    // MARK: - Lifecycle

    func start(
        workingDirectory: String,
        resumeSessionID: String? = nil,
        initialBlocks: [UserContentBlock] = [],
        model: AgentModel? = nil,
        modeID: String? = nil,
        effort: AgentEffort? = nil,
        additionalDirectories: [String] = [],
        cliTabID: UUID? = nil,
        keepsConversation: Bool = false,
        replacementSettings: ConversationSettings? = nil,
        onSessionID: @escaping (String) -> Void = { _ in },
        onConversationUsed: (() -> Void)? = nil,
        onMessagesNotSaved: (([[UserContentBlock]]) -> Void)? = nil
    ) {
        guard !hasStartedHandshake else { return }
        hasStartedHandshake = true
        if requestedNonPlanModeID == nil, let modeID, Self.permissionMode(forModeID: modeID) != .plan {
            requestedNonPlanModeID = modeID
        }
        self.onConversationUsed = onConversationUsed
        self.onMessagesNotSaved = onMessagesNotSaved
        self.keepsConversation = keepsConversation
        self.replacementSettings = replacementSettings
        let normalizedDirectory = workingDirectory.isEmpty ? nil : workingDirectory
        launchDirectory = normalizedDirectory
        let resolvedAdditionalDirectories = AdditionalDirectories.list(
            additionalDirectories,
            excluding: normalizedDirectory
        )
        launchAdditionalDirectories = resolvedAdditionalDirectories
        availableModels = catalogStore.models(for: tabID, workingDirectory: normalizedDirectory)
        availableEfforts = catalogStore.efforts(for: tabID, workingDirectory: normalizedDirectory)
        availableModes = catalogStore.modes(for: tabID, workingDirectory: normalizedDirectory)
        hasExited = false
        exitStatus = nil
        lastError = nil
        startFailure = nil
        isReady = false
        let hasResumeID = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        isLoadingHistory = hasResumeID

        let normalizedInitial = initialBlocks.normalized
        if normalizedInitial.hasContent {
            hasUserSubmitted = true
            queue.append(QueuedMessage(parts: [.user(normalizedInitial)], opensChat: true))
        }
        if desiredModel == nil { desiredModel = model }
        if desiredModeID == nil { desiredModeID = modeID }
        if desiredEffort == nil { desiredEffort = effort }

        do {
            try client.start(
                workingDirectory: workingDirectory,
                environment: ACPCommand.environment(taskID: taskID, tabID: cliTabID ?? tabID, isSubagent: cliTabID.map { $0 != tabID } ?? false),
                additionalDirectories: resolvedAdditionalDirectories
            )
        } catch {
            Log.agent.error("Antigravity launch failed: \(error.localizedDescription, privacy: .public)")
            lastError = error.localizedDescription
            startFailure = ChatStartFailure.classify(error: lastError, exitStatus: nil, provider: .antigravity)
            hasExited = true
            isLoadingHistory = false
            isWorking = false
            statusEngine.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
            return
        }

        handshakeTask = Task { [weak self] in
            await self?.performHandshake(
                workingDirectory: workingDirectory,
                resumeSessionID: resumeSessionID,
                onSessionID: onSessionID
            )
        }
    }

    /// Records a launch failure before the ACP process starts (for example,
    /// when `agy` is missing on `PATH`), preserving any submitted blocks on the
    /// queue so a subsequent reconnect delivers them.
    func failBeforeLaunch(blocks: [UserContentBlock] = [], status: Int32, stderr: String?) {
        let normalized = blocks.normalized
        if normalized.hasContent {
            hasUserSubmitted = true
            queue.append(QueuedMessage(parts: [.user(normalized)], opensChat: true))
        }
        client.simulateExit(status: status, stderr: stderr)
    }

    private func performHandshake(
        workingDirectory: String,
        resumeSessionID: String?,
        onSessionID: @escaping (String) -> Void
    ) async {
        defer {
            handshakeTask = nil
            isLoadingHistory = false
        }
        guard !hasExited, !Task.isCancelled else { return }
        do {
            let initResult = try await client.request(
                "initialize",
                params: ACPRPC.initializeParams(
                    clientName: "plume",
                    clientTitle: AppIdentity.displayName
                )
            )
            guard !hasExited, !Task.isCancelled else { return }

            let capabilities = ACPRPC.AgentCapabilities(initializeResult: initResult)
            agentCapabilities = capabilities
            supportsImages = capabilities.promptCapabilities.image

            var mcpServers: [JSONValue] = []
            var eagerMcpServers: [String] = []
            if let mcpServer, client.launchesProcess {
                let bridge = PlumeMCPHTTPBridge(mcpServer: mcpServer)
                _ = try await bridge.start()
                guard !hasExited, !Task.isCancelled else {
                    bridge.stop()
                    return
                }
                mcpBridge = bridge
                if let config = bridge.acpServerConfig() {
                    mcpServers = [config]
                    eagerMcpServers = [mcpServer.name]
                }
            }

            let (resolvedID, sessionResult, isFreshSession) = try await openOrResumeSession(
                workingDirectory: workingDirectory,
                resumeSessionID: resumeSessionID,
                capabilities: capabilities,
                mcpServers: mcpServers,
                eagerMcpServers: eagerMcpServers
            )
            isLoadingHistory = false
            guard !hasExited, !Task.isCancelled else { return }

            sessionID = resolvedID
            // `session/resume` sends no history, so only a loaded conversation
            // can show that it's empty.
            let isKnownEmpty = capabilities.loadSession && !itemStore.holdsMessages(forTab: tabID)
            isConversationUnused = isFreshSession || (!keepsConversation && isKnownEmpty)
            onSessionID(resolvedID)
            if !keepsConversation, !isConversationUnused { onConversationUsed?() }
            if isFreshSession, let replacementSettings {
                desiredModel = desiredModel ?? replacementSettings.model
                desiredModeID = desiredModeID ?? replacementSettings.modeID
                desiredEffort = desiredEffort ?? replacementSettings.effort
                if requestedNonPlanModeID == nil,
                   let modeID = desiredModeID,
                   Self.permissionMode(forModeID: modeID) != .plan {
                    requestedNonPlanModeID = modeID
                }
            }
            if latestPlanFilePath == nil, let restoredPlanPath = itemStore.planFilePath(forTab: tabID) {
                latestPlanFilePath = restoredPlanPath
            }
            scheduleBrainPlanDiscoveryIfNeeded(for: resolvedID)

            if !workingDirectory.isEmpty {
                TabDirectoryStore.shared.setDirectory(workingDirectory, forTab: tabID)
            }

            applyConfiguration(
                ACPRPC.SessionConfiguration(json: sessionResult),
                isInitialHydration: true,
                capturesDefaults: isFreshSession
            )
            hasReportedModeAndModel = true

            // Apply launch-requested or mid-handshake user overrides. Loop so
            // any change made while an override request is in flight is also applied.
            while !hasExited, !Task.isCancelled {
                if let targetModel = desiredModel {
                    desiredModel = nil
                    if targetModel.id != confirmedModel?.id {
                        model = targetModel
                        modelMutationGeneration += 1
                        await applyModel(targetModel, sessionID: resolvedID, generation: modelMutationGeneration)
                        continue
                    } else {
                        settledModelGeneration = modelMutationGeneration
                        model = confirmedModel
                    }
                }
                if let targetModeID = desiredModeID {
                    desiredModeID = nil
                    let isOffered = availableModes.contains { $0.id == targetModeID }
                    // An older `agy` lacks some modes and would only refuse them.
                    if isOffered, targetModeID != confirmedModePreset?.id {
                        updateCurrentMode(targetModeID)
                        modeMutationGeneration += 1
                        await applyModeID(targetModeID, sessionID: resolvedID, generation: modeMutationGeneration)
                        continue
                    } else {
                        settledModeGeneration = modeMutationGeneration
                        revertToConfirmedMode()
                    }
                }
                if let targetEffort = desiredEffort {
                    desiredEffort = nil
                    if targetEffort != confirmedEffort {
                        effort = targetEffort
                        effortMutationGeneration += 1
                        await applyEffort(targetEffort, sessionID: resolvedID, generation: effortMutationGeneration)
                        continue
                    } else {
                        settledEffortGeneration = effortMutationGeneration
                        effort = confirmedEffort
                    }
                }
                break
            }

            guard !hasExited, !Task.isCancelled else { return }
            settleModeToReturnToAfterPlan()
            appliedAdditionalDirectories = launchAdditionalDirectories
            isReady = true
            remoteControl.refreshIfNeeded()
            if firePendingRestartIfIdle() { return }
            if !isWorking && (queue.isEmpty || isNextQueuedMessagePaused) {
                workingSince = nil
                statusEngine.setStatus(.awaitingReply, taskID: taskID, tabID: tabID)
            }
            flushQueue()
        } catch is CancellationError {
            return
        } catch {
            guard !hasExited else { return }
            let message = errorMessage(error)
            Log.agent.error("Antigravity handshake failed: \(message, privacy: .public)")
            lastError = message
            startFailure = ChatStartFailure.classify(
                error: message,
                exitStatus: exitStatus,
                provider: .antigravity
            )
            startFailure?.offersNewChat = wasRefusedReopening
                && !ChatStartFailure.isSignInOrConnectionProblem(message, code: (error as? ACPClient.Failure)?.serverCode)
            mcpServer?.cancelAllCalls()
            stopMCPBridge()
            backgroundTaskTracker.connectionClosed(tabID: tabID)
            clearPendingRestart()
            isWorking = false
            workingSince = nil
            isReady = false
            hasExited = true
            returnUndeliveredHostMessages(includeQueue: true)
            statusEngine.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
            client.stop()
        }
    }

    private func openOrResumeSession(
        workingDirectory: String,
        resumeSessionID: String?,
        capabilities: ACPRPC.AgentCapabilities,
        mcpServers: [JSONValue],
        eagerMcpServers: [String]
    ) async throws -> (sessionID: String, result: JSONValue, isFreshSession: Bool) {
        let rpcAdditionalDirectories = capabilities.supportsAdditionalDirectories
            ? launchAdditionalDirectories
            : []
        let trimmedResume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let resumeID = trimmedResume, !resumeID.isEmpty {
            if capabilities.loadSession {
                await itemStore.restoreBeforeReplay(tabID: tabID, sessionID: resumeID)
                guard !hasExited, !Task.isCancelled else { throw CancellationError() }
                itemStore.beginReplay(tabID: tabID)
                subagentStore.beginReplay(tabID: tabID)
                backgroundTaskTracker.beginReplay(tabID: tabID)
                do {
                    let result = try await client.request(
                        "session/load",
                        params: ACPRPC.sessionLoadParams(
                            sessionID: resumeID,
                            cwd: workingDirectory,
                            mcpServers: mcpServers,
                            additionalDirectories: rpcAdditionalDirectories,
                            eagerMcpServers: eagerMcpServers
                        )
                    )
                    guard !hasExited, !Task.isCancelled else {
                        itemStore.restoreReplay(tabID: tabID)
                        subagentStore.restoreReplay(tabID: tabID)
                        backgroundTaskTracker.restoreReplay(tabID: tabID)
                        throw CancellationError()
                    }
                    let resolvedID = result["sessionId"]?.stringValue ?? resumeID
                    let notSaved = itemStore.takeMessagesMissingFromReplay(tabID: tabID)
                    itemStore.bind(tabID: tabID, sessionID: resolvedID)
                    itemStore.commitReplay(tabID: tabID)
                    if !notSaved.isEmpty { onMessagesNotSaved?(notSaved) }
                    itemStore.finishAssistantTurn(tabID: tabID)
                    itemStore.historyHydrated(tabID: tabID)
                    subagentStore.commitReplay(tabID: tabID)
                    backgroundTaskTracker.commitReplay(tabID: tabID)
                    return (resolvedID, result, false)
                } catch let failure as ACPClient.Failure {
                    itemStore.restoreReplay(tabID: tabID)
                    subagentStore.restoreReplay(tabID: tabID)
                    backgroundTaskTracker.restoreReplay(tabID: tabID)
                    guard case .server = failure else { throw failure }
                    guard !keepsConversation else {
                        wasRefusedReopening = true
                        throw failure
                    }
                    Log.agent.error("Antigravity session/load failed (\(failure.localizedDescription, privacy: .public)); falling back to session/new")
                } catch {
                    itemStore.restoreReplay(tabID: tabID)
                    subagentStore.restoreReplay(tabID: tabID)
                    backgroundTaskTracker.restoreReplay(tabID: tabID)
                    throw error
                }
            } else if capabilities.supportsResume {
                do {
                    let result = try await client.request(
                        "session/resume",
                        params: ACPRPC.sessionResumeParams(
                            sessionID: resumeID,
                            cwd: workingDirectory,
                            mcpServers: mcpServers,
                            additionalDirectories: rpcAdditionalDirectories,
                            eagerMcpServers: eagerMcpServers
                        )
                    )
                    let resolvedID = result["sessionId"]?.stringValue ?? resumeID
                    itemStore.bind(tabID: tabID, sessionID: resolvedID)
                    await itemStore.restore(tabID: tabID, sessionID: resolvedID)
                    guard !hasExited, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    itemStore.historyHydrated(tabID: tabID)
                    return (resolvedID, result, false)
                } catch let failure as ACPClient.Failure {
                    guard case .server = failure else { throw failure }
                    guard !keepsConversation else {
                        wasRefusedReopening = true
                        throw failure
                    }
                    Log.agent.error("Antigravity session/resume failed (\(failure.localizedDescription, privacy: .public)); falling back to session/new")
                }
            } else if keepsConversation {
                wasRefusedReopening = true
                throw SessionFailure.cannotReopenConversation
            }
        }

        let combinedPrompt = [ACPCommand.systemPromptAppend(), childSessionInstructions]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        let result = try await client.request(
            "session/new",
            params: ACPRPC.sessionNewParams(
                cwd: workingDirectory,
                mcpServers: mcpServers,
                additionalDirectories: rpcAdditionalDirectories,
                systemPromptAppend: combinedPrompt.isEmpty ? nil : combinedPrompt,
                eagerMcpServers: eagerMcpServers
            )
        )
        guard !hasExited, !Task.isCancelled else { throw CancellationError() }
        guard let newID = result["sessionId"]?.stringValue, !newID.isEmpty else {
            throw SessionFailure.missingSessionID
        }
        if trimmedResume?.isEmpty == false {
            itemStore.discardReplayAndClear(tabID: tabID)
            subagentStore.discardReplayAndClear(tabID: tabID)
            backgroundTaskTracker.discardReplayAndClear(tabID: tabID)
            latestPlanMarkdown = nil
            latestPlanFilePath = nil
        }
        itemStore.bind(tabID: tabID, sessionID: newID)
        itemStore.historyHydrated(tabID: tabID)
        return (newID, result, true)
    }

    func stop() {
        clearPendingRestart()
        restartRefusal = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        activePromptTask?.cancel()
        activePromptTask = nil
        brainPlanDiscoveryTask?.cancel()
        brainPlanDiscoveryTask = nil
        promptSequence += 1

        mcpServer?.cancelAllCalls()
        stopMCPBridge()

        cancelPendingPermissions()
        turnProgress = nil
        latestPlanMarkdown = nil
        latestPlanFilePath = nil
        itemStore.restoreReplay(tabID: tabID)
        itemStore.finishAssistantTurn(tabID: tabID)
        Task { [itemStore, tabID] in
            await itemStore.flush(tabID: tabID)
        }
        subagentStore.restoreReplay(tabID: tabID)
        subagentStore.connectionClosed(tabID: tabID)
        backgroundTaskTracker.connectionClosed(tabID: tabID)

        isReady = false
        isLoadingHistory = false
        isWorking = false
        workingSince = nil
        sendsQueueAsOneTurn = false
        hasPendingPlanFeedback = false
        desiredModel = nil
        desiredModeID = nil
        desiredEffort = nil
        hasExited = true
        returnUndeliveredHostMessages(includeQueue: true)
        activeHosts = []
        activePreamble = []
        activeHostsDelivered = false
        turnBaselineMessageIDs = []
        client.stop()
    }

    /// Stops the process for a restart. The caller waits on the returned
    /// process's exit before resuming, so the two never overlap on the same
    /// conversation.
    ///
    /// The session stays live (`hasExited == false`) until the new one replaces
    /// it, so messages submitted in the gap queue here and transfer across.
    func stopForRestart() -> AgentProcess? {
        isRestarting = true
        clearPendingRestart()
        restartRefusal = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        activePromptTask?.cancel()
        activePromptTask = nil
        brainPlanDiscoveryTask?.cancel()
        brainPlanDiscoveryTask = nil
        promptSequence += 1

        mcpServer?.cancelAllCalls()
        stopMCPBridge()

        cancelPendingPermissions()
        itemStore.restoreReplay(tabID: tabID)
        itemStore.finishAssistantTurn(tabID: tabID)
        subagentStore.restoreReplay(tabID: tabID)
        subagentStore.connectionClosed(tabID: tabID)
        backgroundTaskTracker.connectionClosed(tabID: tabID)

        if !activeHostsDelivered {
            let undelivered = activePreamble + activeHosts
            if !undelivered.isEmpty {
                queue.insert(QueuedMessage(parts: undelivered.map(QueuedMessage.Part.host)), at: 0)
            }
        }
        activeHosts = []
        activePreamble = []
        activeHostsDelivered = false
        turnBaselineMessageIDs = []

        isReady = false
        isLoadingHistory = false
        isWorking = false
        workingSince = nil
        hasPendingPlanFeedback = false
        desiredModel = nil
        desiredModeID = nil
        desiredEffort = nil
        return client.stop()
    }

    // MARK: - Restart When Idle

    var restartBlockers: [HeadlessSession.RestartBlocker] {
        var blockers: [HeadlessSession.RestartBlocker] = []
        if isWorking || (hasStartedHandshake && !isReady && !hasExited) { blockers.append(.turn) }
        if statusEngine.hasWorkingSubagents(tabID: tabID) { blockers.append(.subagents) }
        if !backgroundTasks.inFlight(tabID: tabID).isEmpty { blockers.append(.backgroundTasks) }
        return blockers
    }

    var isBusy: Bool { !restartBlockers.isEmpty }

    /// Runs `restart` as soon as the session is idle. A waiting restart
    /// never holds a message back: one sent meanwhile goes to this process,
    /// unless it queues behind a turn, whose end hands the queue to the new
    /// process.
    func restartWhenIdle(_ restart: @escaping () -> Bool) {
        pendingRestart = restart
        isRestartPending = true
        hasFailedRestart = false
        firePendingRestartIfIdle()
    }

    /// Anything still queued goes to this process, since no restart will
    /// carry it over now.
    func cancelPendingRestart() {
        clearPendingRestart()
        if !isWorking, !hasExited, !isRestarting {
            flushQueue()
        }
    }

    func refuseRestart(_ refusal: HeadlessRestart.Refusal) {
        restartRefusal = refusal
        if refusal.isPermanent {
            cancelPendingRestart()
        }
    }

    func dismissRestartRefusal() {
        restartRefusal = nil
    }

    private func clearPendingRestart() {
        pendingRestart = nil
        isRestartPending = false
        hasFailedRestart = false
    }

    /// Whatever the old process's state makes busy — a turn ending, a
    /// subagent finishing, the background task list emptying — re-runs this
    /// through observation, so no single event has to remember to.
    ///
    /// A restart that fails to launch stays pending, and the next time the
    /// session goes busy and idle again retries it.
    @discardableResult
    private func firePendingRestartIfIdle() -> Bool {
        guard let restart = pendingRestart else { return false }
        if !isBusy {
            if restart() {
                clearPendingRestart()
                return true
            }
            guard pendingRestart != nil else { return false }
            hasFailedRestart = true
        }
        guard !isObservingForRestart else { return false }
        isObservingForRestart = true
        withObservationTracking {
            _ = isBusy
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                isObservingForRestart = false
                firePendingRestartIfIdle()
            }
        }
        return false
    }

    // MARK: - Submitting & Queue

    func submit(text: String) {
        _ = submit(blocks: [.text(text)])
    }

    @discardableResult
    func submit(blocks: [UserContentBlock]) -> AgentDelivery {
        let normalized = blocks.normalized
        guard normalized.hasContent else { return .queued }
        hasUserSubmitted = true
        return submit(QueuedMessage(parts: [.user(normalized)]))
    }

    @discardableResult
    func submit(_ message: QueuedMessage) -> AgentDelivery {
        let probe = OutgoingTurn(parts: message.parts)
        guard probe.wire.hasContent || message.display.hasContent else { return .queued }
        if message.parts.userBlocks != nil {
            hasUserSubmitted = true
            restartRefusal = nil
        }

        guard isReady, !isWorking, !isRestarting, !hasExited, let sessionID else {
            if !isWorking, !hasExited,
               let firstPausedIndex = queue.firstIndex(where: { pausedMessageIDs.contains($0.id) }) {
                queue.insert(message, at: firstPausedIndex)
            } else {
                queue.append(message)
            }
            if hasPendingParentBrief, workingSince == nil { workingSince = .now }
            return .queued
        }

        pausedMessageIDs.removeAll()
        sendTurn(parts: message.parts, sessionID: sessionID)
        return .sent
    }

    func requeue(_ messages: [QueuedMessage]) {
        queue.append(contentsOf: messages)
    }

    /// Queue and folder state carried across a restart or reconnect, captured
    /// before `stop()` tears down the previous session.
    struct InheritedState {
        let pausedMessageIDs: Set<UUID>
        let sendsQueueAsOneTurn: Bool
        let appliedAdditionalDirectories: [String]
    }

    func capturedInheritedState() -> InheritedState {
        InheritedState(
            pausedMessageIDs: pausedMessageIDs,
            sendsQueueAsOneTurn: sendsQueueAsOneTurn,
            appliedAdditionalDirectories: isReady ? launchAdditionalDirectories : appliedAdditionalDirectories
        )
    }

    func inherit(_ state: InheritedState) {
        pausedMessageIDs = state.pausedMessageIDs
        sendsQueueAsOneTurn = state.sendsQueueAsOneTurn
        if !isReady {
            appliedAdditionalDirectories = state.appliedAdditionalDirectories
        }
    }

    /// Whether the queue waits, whether it goes out as one turn, and which
    /// folders were last applied outlive the process a restart replaces.
    func inheritQueueState(from previous: AntigravitySession) {
        inherit(previous.capturedInheritedState())
    }

    @discardableResult
    func removeQueuedMessage(at index: Int, _ reason: HostMessageReturn) -> [UserContentBlock]? {
        guard queue.indices.contains(index) else { return nil }
        let removed = queue.remove(at: index)
        pausedMessageIDs.remove(removed.id)
        if queue.isEmpty {
            sendsQueueAsOneTurn = false
            hasPendingPlanFeedback = false
        }
        queueWithdrawals.record(removed.display, reason)
        if !isWorking, !hasPendingParentBrief { workingSince = nil }
        if !removed.parts.hosts.isEmpty { onHostMessagesReturned?(removed.parts.hosts, reason) }
        return removed.parts.userBlocks
    }

    /// Changes the queued host messages, dropping those `rewrite` returns nil
    /// for. One left unable to start a turn goes back to the host.
    func rewriteUnreadHostMessages(_ rewrite: (HostMessage) -> HostMessage?) {
        let held = queue.rewriteHostMessages(rewrite)
        if !held.isEmpty { onHostMessagesReturned?(held, .undelivered) }
    }

    /// The user stopped the agent, so nothing they didn't ask for may run next.
    private func returnUnaskedMessages() {
        let unasked = queue.takeUnasked()
        if !unasked.isEmpty { onHostMessagesReturned?(unasked, .undelivered) }
    }

    func canEditQueuedMessage(at index: Int) -> Bool {
        queue.indices.contains(index) && queue[index].parts.userBlocks != nil
    }

    func sendNow(appending blocks: [UserContentBlock]) {
        let normalized = blocks.normalized
        if normalized.hasContent {
            hasUserSubmitted = true
            queue.append(QueuedMessage(parts: [.user(normalized)]))
        }
        guard !queue.isEmpty else { return }
        restartRefusal = nil
        sendsQueueAsOneTurn = true
        pausedMessageIDs.removeAll()
        if isWorking {
            interrupt()
        } else {
            flushQueue()
        }
    }

    func interrupt() {
        startApprovals.withdrawAll()
        guard isWorking, !hasExited, let sessionID else { return }
        hasPendingPlanFeedback = false
        client.notify("session/cancel", params: ACPRPC.sessionCancelParams(sessionID: sessionID))
        cancelPendingPermissions()
        reportPendingPermissions()
    }

    private func sendTurn(parts: [QueuedMessage.Part], sessionID: String) {
        var turn = OutgoingTurn(parts: parts)
        if turn.parts.areUserWritten, let preamble = userMessagePreamble?() {
            turn.preamble = [preamble]
        }
        let shown = turn.transcriptBlocks
        activeMessageID = shown.hasContent
            ? itemStore.recordUserMessage(tabID: tabID, blocks: shown, written: turn.userBlocks, sent: turn.wire)
            : nil
        if activeMessageID != nil, startFailure == nil {
            PendingFirstMessageStore.shared.forget(tabID: tabID)
        }
        if turn.userBlocks != nil {
            recordFallbackTitleIfNeeded(from: turn.display.plainText)
            hasUserSubmitted = true
        }

        activeHosts = turn.hosts
        activePreamble = turn.preamble
        activeHostsDelivered = false
        turnBaselineMessageIDs = Set((itemStore.transcript(forTab: tabID)?.messages ?? []).map(\.id))
        let writtenHosts = turn.preamble + turn.hosts

        if isConversationUnused {
            isConversationUnused = false
            onConversationUsed?()
        }

        lastError = nil
        turnProgress = nil
        isWorking = true
        if workingSince == nil { workingSince = .now }
        reportPendingPermissions()

        var promptBlocks = ACPRPC.promptBlocks(from: turn.wire, supportsImages: supportsImages)
        if promptBlocks.isEmpty {
            promptBlocks = [.object(["type": .string("text"), "text": .string("")])]
        }

        promptSequence += 1
        let sequence = promptSequence
        activePromptTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.client.request(
                    "session/prompt",
                    params: ACPRPC.sessionPromptParams(sessionID: sessionID, prompt: promptBlocks),
                    onSent: { [weak self] in
                        guard let self, !self.hasExited, self.promptSequence == sequence else { return }
                        self.activeHostsDelivered = true
                        if !writtenHosts.isEmpty {
                            self.onHostMessagesWritten?(writtenHosts)
                        }
                    }
                )
                guard !self.hasExited, self.promptSequence == sequence else { return }
                self.finishPrompt(result: result)
            } catch {
                guard !self.hasExited, self.promptSequence == sequence else { return }
                self.failPrompt(error: error)
            }
        }
    }

    private func finishPrompt(result: JSONValue) {
        activePromptTask = nil
        let response = ACPRPC.PromptResponse(json: result)
        // PromptResponse.usage sums tokens across every LLM call in the turn
        // rather than reporting current context window occupancy; context fill
        // comes exclusively from `usage_update` notifications.
        if let cost = response.costUSD {
            sessionCostUSD = cost
        }

        itemStore.finishAssistantTurn(tabID: tabID)
        Task { [itemStore, tabID] in
            await itemStore.flush(tabID: tabID)
        }
        isWorking = false
        workingSince = nil
        cancelPendingPermissions(keepingStartApprovals: true)
        AntigravityUsagePoller.shared.turnEnded()

        let stopReason = response.stopReason ?? "end_turn"
        if let activeMessageID {
            let isAnswered = switch stopReason {
            case "error": false
            case "cancelled": itemStore.hasOutput(afterMessage: activeMessageID, forTab: tabID)
            default: true
            }
            if isAnswered { itemStore.markMessageAnswered(tabID: tabID, id: activeMessageID) }
        }
        let reply = lastAssistantReplySinceTurnStart()
        let askedTurnFollows = stopReason == "cancelled"
            && (sendsQueueAsOneTurn || hasPendingPlanFeedback)
            && queue.contains(where: \.parts.areAskedFor)
        let outcome: AgentTurnOutcome
        switch stopReason {
        case "end_turn":
            outcome = takeTurnOutcome(
                text: reply.text,
                isError: false,
                wasInterrupted: false,
                askedTurnFollows: false,
                replyID: reply.id
            )
            reportPendingPermissions()
            pausedMessageIDs.removeAll()
            hasPendingPlanFeedback = false
            if firePendingRestartIfIdle() {
                onTurnFinished?(outcome)
                return
            }
            flushQueue()
        case "cancelled":
            outcome = takeTurnOutcome(
                text: reply.text,
                isError: false,
                wasInterrupted: true,
                askedTurnFollows: askedTurnFollows,
                replyID: reply.id
            )
            statusEngine.setStatus(.interrupted, taskID: taskID, tabID: tabID)
            if sendsQueueAsOneTurn || hasPendingPlanFeedback {
                hasPendingPlanFeedback = false
                pausedMessageIDs.removeAll()
                if firePendingRestartIfIdle() {
                    onTurnFinished?(outcome)
                    return
                }
                flushQueue()
            } else {
                pauseQueue()
                returnUnaskedMessages()
                if firePendingRestartIfIdle() {
                    onTurnFinished?(outcome)
                    return
                }
            }
        case "error":
            let errorText = response.errorMessage ?? "Antigravity stopped with an error."
            lastError = errorText
            outcome = takeTurnOutcome(
                text: errorText,
                isError: true,
                wasInterrupted: false,
                askedTurnFollows: false,
                replyID: nil
            )
            pauseQueue()
            sendsQueueAsOneTurn = false
            statusEngine.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
            _ = firePendingRestartIfIdle()
        default:
            outcome = takeTurnOutcome(
                text: reply.text,
                isError: false,
                wasInterrupted: false,
                askedTurnFollows: false,
                replyID: reply.id
            )
            pauseQueue()
            sendsQueueAsOneTurn = false
            reportPendingPermissions()
            _ = firePendingRestartIfIdle()
        }
        onTurnFinished?(outcome)
    }

    private func failPrompt(error: Error) {
        activePromptTask = nil
        itemStore.finishAssistantTurn(tabID: tabID)
        Task { [itemStore, tabID] in
            await itemStore.flush(tabID: tabID)
        }
        isWorking = false
        workingSince = nil
        cancelPendingPermissions(keepingStartApprovals: true)

        pauseQueue()
        sendsQueueAsOneTurn = false
        let reply = lastAssistantReplySinceTurnStart()
        let isCancellation = error is CancellationError
        let text: String?
        if isCancellation {
            text = reply.text
            statusEngine.setStatus(.interrupted, taskID: taskID, tabID: tabID)
            returnUnaskedMessages()
        } else {
            let message = errorMessage(error)
            lastError = message
            text = message
            statusEngine.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
        }
        let undelivered: [HostMessage]
        let outcome: AgentTurnOutcome
        if !activeHostsDelivered {
            undelivered = activePreamble + activeHosts
            activePreamble = []
            activeHosts = []
            activeHostsDelivered = false
            turnBaselineMessageIDs = []
            outcome = AgentTurnOutcome(
                text: text,
                isError: !isCancellation,
                wasInterrupted: isCancellation,
                isHostDriven: false,
                isParentDriven: false,
                exitedMidTurn: false,
                askedTurnFollows: false,
                replyID: isCancellation ? reply.id : nil
            )
        } else {
            undelivered = []
            outcome = takeTurnOutcome(
                text: text,
                isError: !isCancellation,
                wasInterrupted: isCancellation,
                askedTurnFollows: false,
                replyID: isCancellation ? reply.id : nil
            )
        }
        _ = firePendingRestartIfIdle()
        if !undelivered.isEmpty {
            onHostMessagesReturned?(undelivered, .undelivered)
        }
        onTurnFinished?(outcome)
    }

    private func flushQueue() {
        if queue.isEmpty {
            sendsQueueAsOneTurn = false
            hasPendingPlanFeedback = false
            return
        }
        guard isReady, !isNextQueuedMessagePaused, !hasExited, !isWorking, !isRestarting, let sessionID else {
            return
        }
        hasPendingPlanFeedback = false
        let nextParts: [QueuedMessage.Part]
        if sendsQueueAsOneTurn {
            sendsQueueAsOneTurn = false
            pausedMessageIDs.removeAll()
            nextParts = queue.flatMap(\.parts)
            queue.removeAll()
        } else {
            let next = queue.removeFirst()
            pausedMessageIDs.remove(next.id)
            nextParts = next.parts
        }
        let probe = OutgoingTurn(parts: nextParts)
        guard probe.wire.hasContent || probe.display.hasContent else {
            flushQueue()
            return
        }
        sendTurn(parts: nextParts, sessionID: sessionID)
    }

    // MARK: - Settings (Model, Effort, Mode)

    func setModel(_ newModel: AgentModel) {
        model = newModel
        modelMutationGeneration += 1
        let generation = modelMutationGeneration
        guard isReady, !hasExited, let sessionID else {
            if !hasExited { desiredModel = newModel }
            return
        }
        Task { [weak self] in
            await self?.applyModel(newModel, sessionID: sessionID, generation: generation)
        }
    }

    func setEffort(_ newEffort: AgentEffort) {
        effort = newEffort
        effortMutationGeneration += 1
        let generation = effortMutationGeneration
        guard isReady, !hasExited, let sessionID else {
            if !hasExited { desiredEffort = newEffort }
            return
        }
        Task { [weak self] in
            await self?.applyEffort(newEffort, sessionID: sessionID, generation: generation)
        }
    }

    func setPermissionPreset(_ preset: AgentPermissionPreset) {
        currentModePreset = preset
        let resolvedMode = Self.permissionMode(forModeID: preset.id)
        permissionMode = resolvedMode
        if resolvedMode != .plan {
            lastNonPlanModePreset = preset
            requestedNonPlanModeID = preset.id
        }
        modeMutationGeneration += 1
        let generation = modeMutationGeneration
        guard isReady, !hasExited, let sessionID else {
            if !hasExited { desiredModeID = preset.id }
            return
        }
        Task { [weak self] in
            await self?.applyModeID(preset.id, sessionID: sessionID, generation: generation)
        }
    }

    func setPermissionMode(_ mode: PermissionMode) {
        let modeID = Self.modeID(for: mode)
        let preset = availableModes.first(where: { $0.id == modeID })
            ?? AgentPermissionPreset(id: modeID, label: mode.label)
        setPermissionPreset(preset)
    }

    private func applyModel(_ target: AgentModel, sessionID: String, generation: Int) async {
        if let configID = modelConfigID {
            do {
                let response = try await client.request(
                    "session/set_config_option",
                    params: ACPRPC.setConfigOptionParams(sessionID: sessionID, configID: configID, value: target.id)
                )
                guard !hasExited, !Task.isCancelled else { return }
                if generation > settledModelGeneration {
                    settledModelGeneration = generation
                    confirmedModel = availableModels.first(where: { $0.id == target.id }) ?? target
                    if generation == modelMutationGeneration {
                        model = confirmedModel
                    }
                    applyConfigOptionResponse(response)
                }
                return
            } catch {
                guard !hasExited, !Task.isCancelled, generation == modelMutationGeneration else { return }
                Log.agent.error("Antigravity set_config_option(model) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard !hasExited, !Task.isCancelled, generation == modelMutationGeneration else { return }
        do {
            let response = try await client.request(
                "session/set_model",
                params: ACPRPC.setModelParams(sessionID: sessionID, modelID: target.id)
            )
            guard !hasExited, !Task.isCancelled else { return }
            if generation > settledModelGeneration {
                settledModelGeneration = generation
                confirmedModel = availableModels.first(where: { $0.id == target.id }) ?? target
                if generation == modelMutationGeneration {
                    model = confirmedModel
                }
                applyConfigOptionResponse(response)
            }
        } catch {
            guard !hasExited, !Task.isCancelled, generation == modelMutationGeneration else { return }
            settledModelGeneration = generation
            Log.agent.error("Antigravity session/set_model failed: \(error.localizedDescription, privacy: .public)")
            model = confirmedModel
        }
    }

    private func applyEffort(_ target: AgentEffort, sessionID: String, generation: Int) async {
        let configID = effortConfigID ?? "thought_level"
        do {
            let response = try await client.request(
                "session/set_config_option",
                params: ACPRPC.setConfigOptionParams(sessionID: sessionID, configID: configID, value: target.rawValue)
            )
            guard !hasExited, !Task.isCancelled else { return }
            if generation > settledEffortGeneration {
                settledEffortGeneration = generation
                confirmedEffort = target
                if generation == effortMutationGeneration {
                    effort = target
                }
                applyConfigOptionResponse(response)
            }
        } catch {
            guard !hasExited, !Task.isCancelled, generation == effortMutationGeneration else { return }
            settledEffortGeneration = generation
            Log.agent.error("Antigravity set_config_option(thought_level) failed: \(error.localizedDescription, privacy: .public)")
            effort = confirmedEffort
        }
    }

    private func applyModeID(_ targetModeID: String, sessionID: String, generation: Int) async {
        if let configID = modeConfigID {
            do {
                let response = try await client.request(
                    "session/set_config_option",
                    params: ACPRPC.setConfigOptionParams(sessionID: sessionID, configID: configID, value: targetModeID)
                )
                guard !hasExited, !Task.isCancelled else { return }
                if generation > settledModeGeneration {
                    settledModeGeneration = generation
                    recordConfirmedMode(targetModeID)
                    if generation == modeMutationGeneration {
                        updateCurrentMode(targetModeID)
                    }
                    applyConfigOptionResponse(response)
                }
                return
            } catch {
                guard !hasExited, !Task.isCancelled, generation == modeMutationGeneration else { return }
                if Self.isConnectionLoss(error) { return }
                Log.agent.error("Antigravity set_config_option(mode) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard !hasExited, !Task.isCancelled, generation == modeMutationGeneration else { return }
        do {
            let response = try await client.request(
                "session/set_mode",
                params: ACPRPC.setModeParams(sessionID: sessionID, modeID: targetModeID)
            )
            guard !hasExited, !Task.isCancelled else { return }
            if generation > settledModeGeneration {
                settledModeGeneration = generation
                recordConfirmedMode(targetModeID)
                if generation == modeMutationGeneration {
                    updateCurrentMode(targetModeID)
                }
                applyConfigOptionResponse(response)
            }
        } catch {
            guard !hasExited, !Task.isCancelled, generation == modeMutationGeneration else { return }
            if Self.isConnectionLoss(error) { return }
            settledModeGeneration = generation
            Log.agent.error("Antigravity session/set_mode failed: \(error.localizedDescription, privacy: .public)")
            revertToConfirmedMode()
        }
    }

    private nonisolated static func isConnectionLoss(_ error: Error) -> Bool {
        guard let failure = error as? ACPClient.Failure else { return false }
        switch failure {
        case .notRunning, .exited: return true
        case .server: return false
        }
    }

    private func applyConfigOptionResponse(_ response: JSONValue) {
        guard response["configOptions"]?.arrayValue != nil else { return }
        applyConfiguration(ACPRPC.SessionConfiguration(json: response), capturesDefaults: false)
    }

    private func applyConfiguration(
        _ configuration: ACPRPC.SessionConfiguration,
        isInitialHydration: Bool = false,
        capturesDefaults: Bool = false
    ) {
        catalogStore.replace(
            tabID: tabID,
            workingDirectory: launchDirectory,
            configuration: configuration,
            capturesDefaults: capturesDefaults
        )
        let modelInFlight = !isInitialHydration && settledModelGeneration < modelMutationGeneration
        let effortInFlight = !isInitialHydration && settledEffortGeneration < effortMutationGeneration
        let modeInFlight = !isInitialHydration && settledModeGeneration < modeMutationGeneration

        if let modelOption = configuration.configOption(category: "model", fallbackIDs: ["model"]) {
            modelConfigID = modelOption.id
            if !modelOption.options.isEmpty {
                availableModels = modelOption.options.map { AgentModel(id: $0.value, label: $0.name) }
            }
            if let current = modelOption.currentValue {
                let resolved = availableModels.first(where: { $0.id == current })
                    ?? AgentModel.recognizing(current, provider: .antigravity)
                confirmedModel = resolved
                if !modelInFlight && desiredModel == nil {
                    model = resolved
                }
            }
        } else if let modelsState = configuration.models {
            if !modelsState.availableModels.isEmpty {
                availableModels = modelsState.availableModels.map { AgentModel(id: $0.modelID, label: $0.name) }
            }
            if let current = modelsState.currentModelID {
                let resolved = availableModels.first(where: { $0.id == current })
                    ?? AgentModel.recognizing(current, provider: .antigravity)
                confirmedModel = resolved
                if !modelInFlight && desiredModel == nil {
                    model = resolved
                }
            }
        }

        if let effortOption = configuration.configOption(
            category: "thought_level",
            fallbackIDs: ["thought_level", "effort", "reasoning_effort"]
        ) {
            effortConfigID = effortOption.id
            let mapped = effortOption.options.compactMap { AgentEffort.recognizing($0.value) }
            if !mapped.isEmpty {
                availableEfforts = mapped
            }
            if let current = effortOption.currentValue {
                let resolved = AgentEffort.recognizing(current)
                confirmedEffort = resolved
                if !effortInFlight && desiredEffort == nil {
                    effort = resolved
                }
            }
        }

        if let modeOption = configuration.configOption(category: "mode", fallbackIDs: ["mode"]) {
            modeConfigID = modeOption.id
            if !modeOption.options.isEmpty {
                availableModes = modeOption.options.map { AgentPermissionPreset(id: $0.value, label: $0.name) }
            }
            if let current = modeOption.currentValue {
                recordConfirmedMode(current)
                if !modeInFlight && desiredModeID == nil {
                    updateCurrentMode(current)
                }
            }
        } else if let modesState = configuration.modes {
            if !modesState.availableModes.isEmpty {
                availableModes = modesState.availableModes.map { AgentPermissionPreset(id: $0.id, label: $0.name) }
            }
            if let current = modesState.currentModeID {
                recordConfirmedMode(current)
                if !modeInFlight && desiredModeID == nil {
                    updateCurrentMode(current)
                }
            }
        }
    }

    private func recordConfirmedMode(_ modeID: String) {
        let preset = resolvedModePreset(for: modeID)
        confirmedModePreset = preset
        if Self.permissionMode(forModeID: modeID) != .plan {
            lastNonPlanModePreset = preset
        }
    }

    /// The server's own mode reports during the handshake overwrite what the
    /// launch or the user asked for.
    private func settleModeToReturnToAfterPlan() {
        if let requested = availableModes.first(where: { $0.id == requestedNonPlanModeID }) {
            lastNonPlanModePreset = requested
        } else if !availableModes.contains(where: { $0.id == lastNonPlanModePreset?.id }) {
            lastNonPlanModePreset = nil
        }
    }

    private func resolvedModePreset(for modeID: String) -> AgentPermissionPreset {
        availableModes.first(where: { $0.id == modeID })
            ?? AgentPermissionPreset(id: modeID, label: modeID)
    }

    private func revertToConfirmedMode() {
        currentModePreset = confirmedModePreset
        permissionMode = confirmedPermissionMode
    }

    private func updateCurrentMode(_ modeID: String) {
        let preset = resolvedModePreset(for: modeID)
        currentModePreset = preset
        let resolvedMode = Self.permissionMode(forModeID: modeID)
        permissionMode = resolvedMode
        if resolvedMode != .plan {
            lastNonPlanModePreset = preset
        }
    }

    // MARK: - Permissions

    func resolve(_ permission: PendingPermission, with option: PermissionDecisionOption) {
        _ = resolvePermission(permission, with: option)
    }

    private func resolvePermission(_ permission: PendingPermission, with option: PermissionDecisionOption) -> Bool {
        guard let requestID = permissionRequestIDs.removeValue(forKey: permission.id) else { return false }
        permissionOptionsByID.removeValue(forKey: permission.id)
        pendingPermissions.removeAll { $0.id == permission.id }
        client.respond(to: requestID, result: ACPRPC.permissionSelectedResponse(optionID: option.id))
        reportPendingPermissions()
        return true
    }

    func resolve(_ permission: PendingPermission, with decision: PermissionDecision) {
        _ = resolvePermission(permission, with: decision)
    }

    private func resolvePermission(_ permission: PendingPermission, with decision: PermissionDecision) -> Bool {
        if StartApprovals.raised(permission) {
            pendingPermissions.removeAll { $0.id == permission.id }
            startApprovals.settle(permission.id, decision)
            reportPendingPermissions()
            return true
        }
        if let entry = elicitationRequests.removeValue(forKey: permission.id) {
            pendingPermissions.removeAll { $0.id == permission.id }
            switch decision {
            case .deny:
                client.respond(to: entry.requestID, result: ACPRPC.elicitationDeclineResult(cancelled: false))
            case .allow:
                client.respond(to: entry.requestID, result: ACPRPC.elicitationAcceptResult(content: [:]))
            }
            reportPendingPermissions()
            return true
        }

        let planRejectionReason: String?
        if case .plan = permission.interactive, case .deny(let message) = decision {
            planRejectionReason = PlanResolution.rejectionReason(from: message)
        } else {
            planRejectionReason = nil
        }

        let options = permissionOptionsByID[permission.id] ?? []
        var didResolve = false
        switch decision {
        case .allow:
            if let chosen = options.first(where: { $0.kind == "allow_once" })
                ?? options.first(where: \.allowsAction) {
                didResolve = resolvePermission(permission, with: PermissionDecisionOption(
                    id: chosen.optionID,
                    label: chosen.name,
                    allowsAction: true
                ))
            } else if let fallback = permission.decisions.first(where: \.allowsAction) {
                didResolve = resolvePermission(permission, with: fallback)
            }
        case .deny:
            if let chosen = options.first(where: { $0.kind == "reject_once" })
                ?? options.first(where: { !$0.allowsAction }) {
                didResolve = resolvePermission(permission, with: PermissionDecisionOption(
                    id: chosen.optionID,
                    label: chosen.name,
                    allowsAction: false
                ))
            } else if let fallback = permission.decisions.first(where: { !$0.allowsAction }) {
                didResolve = resolvePermission(permission, with: fallback)
            }
        }

        if !didResolve, let requestID = permissionRequestIDs.removeValue(forKey: permission.id) {
            permissionOptionsByID.removeValue(forKey: permission.id)
            pendingPermissions.removeAll { $0.id == permission.id }
            client.respond(to: requestID, result: ACPRPC.permissionCancelledResponse())
            reportPendingPermissions()
            didResolve = true
        }

        if didResolve, let reason = planRejectionReason {
            submitPlanFeedback("Revise the proposed plan with this feedback:\n\n\(reason)")
        }
        return didResolve
    }

    func approvePlan(_ permission: PendingPermission) {
        _ = approvePlanIfPending(permission)
    }

    private func approvePlanIfPending(_ permission: PendingPermission) -> Bool {
        guard resolvePermission(permission, with: .allow(updatedInput: permission.input)) else {
            return false
        }
        if permissionMode == .plan {
            let targetPreset = lastNonPlanModePreset
                ?? availableModes.first(where: { Self.permissionMode(forModeID: $0.id) != .plan })
                ?? .antigravityDefault
            setPermissionPreset(targetPreset)
        }
        return true
    }

    func approvePlan(_ permission: PendingPermission, feedback: String) {
        guard approvePlanIfPending(permission) else { return }
        let trimmed = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submitPlanFeedback(trimmed)
    }

    private func submitPlanFeedback(_ text: String) {
        let blocks: [UserContentBlock] = [.text(text)]
        hasUserSubmitted = true
        guard isReady, !isWorking, !hasExited, let sessionID else {
            queue.insert(QueuedMessage(parts: [.user(blocks)]), at: 0)
            hasPendingPlanFeedback = true
            return
        }
        pausedMessageIDs.removeAll()
        hasPendingPlanFeedback = false
        sendTurn(parts: [.user(blocks)], sessionID: sessionID)
    }

    func answer(_ permission: PendingPermission, answers: [String: String]) {
        if let entry = elicitationRequests.removeValue(forKey: permission.id) {
            let content = entry.form.encodeAnswers(answers)
            pendingPermissions.removeAll { $0.id == permission.id }
            client.respond(to: entry.requestID, result: ACPRPC.elicitationAcceptResult(content: content))
            reportPendingPermissions()
            return
        }
        Log.agent.error("Antigravity ACP received unexpected non-elicitation question reply")
        resolve(permission, with: .deny(message: ""))
    }

    func askToStart(_ permission: PendingPermission) async -> StartApproval {
        let answer = await startApprovals.answer(to: permission.id) {
            pendingPermissions.append(permission)
            reportPendingPermissions()
        }
        if answer == .withdrawn, pendingPermissions.contains(permission) {
            pendingPermissions.removeAll { $0.id == permission.id }
            reportStartWithdrawn()
        }
        return answer
    }

    private func reportStartWithdrawn() {
        guard !hasExited else { return }
        if isWorking || !pendingPermissions.isEmpty { return reportPendingPermissions() }
        // A turn that ended meanwhile reported its own status, which stands.
        guard statusEngine.ownStatus(forTab: tabID) == .permissionNeeded else { return }
        statusEngine.setStatus(.awaitingReply, taskID: taskID, tabID: tabID, notifiable: false)
    }

    /// Withdraws every request, or at a turn's end only the agent's own: a
    /// start Plume asks about waits as long as its call does.
    private func cancelPendingPermissions(keepingStartApprovals: Bool = false) {
        if !keepingStartApprovals { startApprovals.withdrawAll() }
        let active = pendingPermissions
        pendingPermissions.removeAll { !keepingStartApprovals || !StartApprovals.raised($0) }
        let requestIDs = permissionRequestIDs
        permissionRequestIDs.removeAll()
        permissionOptionsByID.removeAll()
        let elicitations = elicitationRequests
        elicitationRequests.removeAll()
        for permission in active {
            if let requestID = requestIDs[permission.id] {
                client.respond(to: requestID, result: ACPRPC.permissionCancelledResponse())
            } else if let elicitation = elicitations[permission.id] {
                client.respond(to: elicitation.requestID, result: ACPRPC.elicitationDeclineResult(cancelled: true))
            }
        }
    }

    private func reportPendingPermissions() {
        guard !hasExited else { return }
        let status = HeadlessSession.attentionStatus(for: pendingPermissions)
            ?? (isWorking ? .working : .awaitingReply)
        statusEngine.setStatus(status, taskID: taskID, tabID: tabID)
    }

    // MARK: - Incoming Notifications & Requests

    private func handleNotification(method: String, params: JSONValue) {
        guard !hasExited else { return }
        guard method == "session/update" else { return }

        if let incomingSessionID = params["sessionId"]?.stringValue,
           let currentSessionID = sessionID,
           incomingSessionID != currentSessionID {
            return
        }

        let update = params["update"] ?? params
        guard let updateKind = update["sessionUpdate"]?.stringValue else { return }

        switch updateKind {
        case "agent_message_chunk",
             "agent_thought_chunk":
            itemStore.applySessionUpdate(tabID: tabID, update: update)

        case "plan":
            itemStore.applySessionUpdate(tabID: tabID, update: update)
            if isWorking && !isLoadingHistory {
                let progress = CodexTurnProgress(acpEntries: update["entries"]?.arrayValue ?? [])
                turnProgress = progress.steps.isEmpty ? nil : progress
            }

        case "user_message_chunk":
            itemStore.applySessionUpdate(tabID: tabID, update: update)
            let messageText = AntigravityBackgroundTaskTracker.extractText(from: update["content"] ?? update["text"])
            if !messageText.isEmpty {
                backgroundTaskTracker.receiveMessageText(tabID: tabID, text: messageText)
            }

        case "system_message_chunk":
            let messageText = AntigravityBackgroundTaskTracker.extractText(from: update["content"] ?? update["text"])
            if !messageText.isEmpty {
                backgroundTaskTracker.receiveMessageText(tabID: tabID, text: messageText)
            }

        case "tool_call",
             "tool_call_update":
            itemStore.applySessionUpdate(tabID: tabID, update: update)
            if let detectedPlanPath = itemStore.planFilePath(forTab: tabID),
               detectedPlanPath != latestPlanFilePath {
                latestPlanFilePath = detectedPlanPath
            }
            subagentStore.receiveToolCall(tabID: tabID, update: update)
            backgroundTaskTracker.receiveToolCall(tabID: tabID, update: update)

        case "available_commands_update":
            let commands = (update["availableCommands"]?.arrayValue ?? []).compactMap { entry -> SlashCommand? in
                guard let name = entry["name"]?.stringValue, !name.isEmpty else { return nil }
                let description = entry["description"]?.stringValue ?? ""
                let hint = entry["input"]?["hint"]?.stringValue
                    ?? entry["argumentHint"]?.stringValue
                    ?? ""
                return SlashCommand(name: name, description: description, argumentHint: hint)
            }
            slashCommands = commands

        case "current_mode_update":
            if let modeID = update["currentModeId"]?.stringValue ?? update["modeId"]?.stringValue, !modeID.isEmpty {
                recordConfirmedMode(modeID)
                if settledModeGeneration == modeMutationGeneration && desiredModeID == nil {
                    updateCurrentMode(modeID)
                }
            }

        case "config_option_update", "config_options_update":
            applyConfiguration(ACPRPC.SessionConfiguration(json: update), capturesDefaults: false)

        case "session_info_update":
            if let title = update["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                TitleStore.shared.setTitle(title, forTab: tabID, source: .reply)
            }

        case "usage_update":
            if let used = update["used"]?.intValue
                ?? update["contextUsedTokens"]?.intValue {
                contextUsedTokens = used
            }
            if let size = update["size"]?.intValue
                ?? update["contextWindow"]?.intValue
                ?? update["maxTokens"]?.intValue {
                contextWindow = size
            }
            if let cost = update["cost"], let amount = cost["amount"]?.doubleValue {
                let currency = cost["currency"]?.stringValue
                if currency == nil || currency == "USD" {
                    sessionCostUSD = amount
                }
            } else if let costUSD = update["costUSD"]?.doubleValue {
                sessionCostUSD = costUSD
            }

        default:
            break
        }
    }

    private func handleServerRequest(
        id: ACPRPC.RequestID,
        method: String,
        params: JSONValue
    ) -> Bool {
        guard !hasExited else { return false }
        switch method {
        case "elicitation/create":
            return handleElicitationRequest(id: id, params: params)
        case "session/request_permission":
            return handlePermissionRequest(id: id, params: params)
        default:
            return false
        }
    }

    private func handleElicitationRequest(
        id: ACPRPC.RequestID,
        params: JSONValue
    ) -> Bool {
        if let incomingSessionID = params["sessionId"]?.stringValue,
           let activeSessionID = sessionID,
           incomingSessionID != activeSessionID {
            client.respondError(to: id, code: -32602, message: "Unknown session")
            return true
        }
        let key = id.stableKey
        guard elicitationRequests[key] == nil, permissionRequestIDs[key] == nil else { return true }

        guard let form = ACPRPC.ElicitationForm(params: params) else {
            client.respondError(to: id, code: -32602, message: "Invalid elicitation schema")
            return true
        }

        let permission = PendingPermission(
            id: key,
            toolName: "AskUserQuestion",
            displayName: "AskUserQuestion",
            input: [:],
            description: form.message,
            decisionReason: nil,
            toolUseID: form.toolCallID,
            agentID: nil,
            interactive: .questions(form.questions),
            decisions: []
        )

        elicitationRequests[key] = (requestID: id, form: form)
        pendingPermissions.append(permission)
        reportPendingPermissions()
        return true
    }

    private func handlePermissionRequest(
        id: ACPRPC.RequestID,
        params: JSONValue
    ) -> Bool {
        if let incomingSessionID = params["sessionId"]?.stringValue,
           let activeSessionID = sessionID,
           incomingSessionID != activeSessionID {
            client.respondError(to: id, code: -32602, message: "Unknown session")
            return true
        }
        let key = id.stableKey
        guard permissionRequestIDs[key] == nil, elicitationRequests[key] == nil else { return true }

        let toolCall = params["toolCall"] ?? .null
        let toolCallID = toolCall["toolCallId"]?.stringValue
        let cachedToolCall = toolCallID.flatMap { itemStore.toolCall(forTab: tabID, id: $0) }

        let title = toolCall["title"]?.stringValue ?? cachedToolCall?.title
        let rawName = toolCall["name"]?.stringValue ?? cachedToolCall?.rawToolName
        let kind = toolCall["kind"]?.stringValue ?? cachedToolCall?.kind
        let rawInput = (toolCall["rawInput"].flatMap { $0 == .null ? nil : $0 }) ?? cachedToolCall?.rawInput
        let content = toolCall["content"]?.arrayValue ?? cachedToolCall?.content ?? []
        let locations = toolCall["locations"]?.arrayValue ?? cachedToolCall?.locations ?? []

        let parsedOptions = (params["options"]?.arrayValue ?? []).compactMap(ACPRPC.PermissionOption.init(json:))
        let isPlanTool = AntigravityItemStore.isExitPlanMode(rawToolName: rawName, title: title)
        let extractedPlan = AntigravityItemStore.extractPlanProposal(
            rawInput: rawInput,
            content: content,
            locations: locations
        )
        let isPlanApproval = (isPlanTool || (kind?.lowercased() == "switch_mode" && extractedPlan.markdown != nil))
            && (extractedPlan.markdown != nil || extractedPlan.filePath != nil)

        var inputDict: [String: JSONValue]
        if let object = rawInput?.objectValue {
            inputDict = object
        } else if let rawInput {
            inputDict = ["input": rawInput]
        } else {
            inputDict = [:]
        }

        let toolName: String
        let displayName: String
        let description: String?
        let interactive: InteractiveToolPayload?
        let decisions: [PermissionDecisionOption]

        if isPlanApproval {
            toolName = "ExitPlanMode"
            displayName = "ExitPlanMode"
            description = nil
            latestPlanMarkdown = extractedPlan.markdown
            latestPlanFilePath = extractedPlan.filePath
            if let markdown = extractedPlan.markdown, inputDict["plan"]?.stringValue == nil {
                inputDict["plan"] = .string(markdown)
            }
            if let filePath = extractedPlan.filePath, inputDict["planFilePath"]?.stringValue == nil {
                inputDict["planFilePath"] = .string(filePath)
            }
            let displayMarkdown = extractedPlan.markdown
                ?? extractedPlan.filePath.map { ($0 as NSString).lastPathComponent }
                ?? ""
            interactive = .plan(markdown: displayMarkdown, filePath: extractedPlan.filePath)
            decisions = []
        } else {
            toolName = AntigravityItemStore.displayToolName(kind: kind, title: title)
            displayName = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
                : toolName
            description = rawInput?["command"]?.stringValue
                ?? rawInput?["CommandLine"]?.stringValue
                ?? title
            interactive = nil
            decisions = parsedOptions.map { option in
                PermissionDecisionOption(
                    id: option.optionID,
                    label: option.name,
                    allowsAction: option.allowsAction
                )
            }
        }

        let permission = PendingPermission(
            id: key,
            toolName: toolName,
            displayName: displayName,
            input: inputDict,
            description: description,
            decisionReason: params["reason"]?.stringValue,
            toolUseID: toolCallID,
            agentID: nil,
            interactive: interactive,
            decisions: decisions
        )

        permissionRequestIDs[key] = id
        permissionOptionsByID[key] = parsedOptions
        pendingPermissions.append(permission)
        reportPendingPermissions()
        return true
    }

    private func handleExit(status: Int32, stderr: String?) {
        guard !hasExited else { return }
        handshakeTask?.cancel()
        handshakeTask = nil
        activePromptTask?.cancel()
        activePromptTask = nil
        brainPlanDiscoveryTask?.cancel()
        brainPlanDiscoveryTask = nil
        promptSequence += 1

        mcpServer?.cancelAllCalls()
        startApprovals.withdrawAll()
        stopMCPBridge()

        let wasWorking = isWorking
        let wasReady = isReady
        itemStore.restoreReplay(tabID: tabID)
        itemStore.finishAssistantTurn(tabID: tabID)
        Task { [itemStore, tabID] in
            await itemStore.flush(tabID: tabID)
        }
        subagentStore.restoreReplay(tabID: tabID)
        subagentStore.connectionClosed(tabID: tabID)
        backgroundTaskTracker.connectionClosed(tabID: tabID)
        pendingPermissions.removeAll()
        permissionRequestIDs.removeAll()
        permissionOptionsByID.removeAll()
        elicitationRequests.removeAll()
        isLoadingHistory = false

        clearPendingRestart()
        hasExited = true
        exitStatus = status
        turnProgress = nil
        isWorking = false
        workingSince = nil
        isReady = false
        if wasReady {
            sendsQueueAsOneTurn = false
        }
        desiredModel = nil
        desiredModeID = nil
        desiredEffort = nil

        if let stderr, !stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lastError = stderr
        }
        if lastError == nil {
            lastError = "Antigravity disconnected. Reconnect to resume this conversation."
        }
        startFailure = ChatStartFailure.classify(
            error: lastError,
            exitStatus: status == 0 ? nil : status,
            provider: .antigravity
        )
        let midTurnOutcome: AgentTurnOutcome?
        if wasWorking, activeHostsDelivered, !activeHosts.isEmpty {
            midTurnOutcome = AgentTurnOutcome(
                text: lastError,
                isError: true,
                wasInterrupted: false,
                isHostDriven: true,
                isParentDriven: activeHosts.contains(where: \.isFromParent),
                exitedMidTurn: true,
                askedTurnFollows: false,
                replyID: nil
            )
            activeHosts = []
            activePreamble = []
            activeHostsDelivered = false
            turnBaselineMessageIDs = []
        } else {
            midTurnOutcome = nil
        }
        returnUndeliveredHostMessages(includeQueue: true)
        statusEngine.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
        if let midTurnOutcome {
            onTurnFinished?(midTurnOutcome)
        }
    }

    // MARK: - Child-Session Helpers

    private func stopMCPBridge() {
        mcpBridge?.stop()
        mcpBridge = nil
    }

    private func lastAssistantReplySinceTurnStart() -> (text: String?, id: String?) {
        let messages = itemStore.transcript(forTab: tabID)?.messages ?? []
        for message in messages.reversed() {
            guard message.role == .assistant,
                  !turnBaselineMessageIDs.contains(message.id)
            else { continue }
            let markdownParts = message.blocks.compactMap { block -> String? in
                guard case .markdown(let text) = block else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : text
            }
            if !markdownParts.isEmpty {
                return (markdownParts.joined(separator: "\n\n"), message.id)
            }
        }
        return (nil, nil)
    }

    private func takeTurnOutcome(
        text: String?,
        isError: Bool,
        wasInterrupted: Bool,
        askedTurnFollows: Bool,
        replyID: String?
    ) -> AgentTurnOutcome {
        let hasText = text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let outcome = AgentTurnOutcome(
            text: text,
            isError: isError,
            wasInterrupted: wasInterrupted,
            isHostDriven: !activeHosts.isEmpty,
            isParentDriven: activeHosts.contains(where: \.isFromParent),
            exitedMidTurn: false,
            askedTurnFollows: askedTurnFollows,
            replyID: (!isError && hasText) ? replyID : nil
        )
        activeHosts = []
        activePreamble = []
        activeHostsDelivered = false
        turnBaselineMessageIDs = []
        return outcome
    }

    private func returnUndeliveredHostMessages(includeQueue: Bool) {
        var returned: [HostMessage] = []
        if !activeHostsDelivered {
            returned.append(contentsOf: activePreamble)
            returned.append(contentsOf: activeHosts)
            activePreamble = []
            activeHosts = []
            activeHostsDelivered = true
        }
        if includeQueue, !queue.isEmpty {
            let queuedHosts = queue.flatMap { $0.parts.hosts }
            if !queuedHosts.isEmpty {
                returned.append(contentsOf: queuedHosts)
                queue = queue.compactMap { message in
                    let remaining = message.parts.filter {
                        if case .host = $0 { return false }
                        return true
                    }
                    return remaining.isEmpty
                        ? nil : QueuedMessage(id: message.id, parts: remaining, opensChat: message.opensChat)
                }
            }
        }
        if !returned.isEmpty {
            onHostMessagesReturned?(returned, .undelivered)
        }
    }

    // MARK: - Helpers

    func waitForBrainPlanDiscovery() async {
        await brainPlanDiscoveryTask?.value
    }

    private func scheduleBrainPlanDiscoveryIfNeeded(for sessionID: String) {
        guard latestPlanFilePath == nil, itemStore.planFilePath(forTab: tabID) == nil else {
            return
        }
        brainPlanDiscoveryTask?.cancel()
        let baseDirectory = brainBaseDirectory
        brainPlanDiscoveryTask = Task { [weak self] in
            let discovered = await Task.detached(priority: .utility) {
                Self.discoverBrainPlanFile(sessionID: sessionID, in: baseDirectory)
            }.value
            guard let self, !Task.isCancelled, !self.hasExited, self.sessionID == sessionID else {
                return
            }
            self.brainPlanDiscoveryTask = nil
            guard let discovered else { return }
            guard self.latestPlanFilePath == nil,
                  self.itemStore.planFilePath(forTab: self.tabID) == nil
            else { return }
            self.latestPlanFilePath = discovered
            self.itemStore.setPlanFilePathIfUnset(discovered, forTab: self.tabID)
        }
    }

    /// Scans `<brainBaseDirectory>/<sessionID>/` for a plan markdown artifact.
    /// Runs off the main actor. Ignores subdirectories (`scratch/`, `.system_generated/`),
    /// hidden files, non-`.md` files, and `walkthrough.md`. Prefers filenames containing
    /// `"plan"` (case-insensitive), breaking ties by most recent modification date.
    nonisolated static func discoverBrainPlanFile(
        sessionID: String,
        in brainBaseDirectory: URL
    ) -> String? {
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\")
        else { return nil }

        let sessionDirectory = brainBaseDirectory.appendingPathComponent(trimmed, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: sessionDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        struct Candidate {
            let path: String
            let fileName: String
            let hasPlanName: Bool
            let modifiedAt: Date
        }

        let candidates: [Candidate] = urls.compactMap { url in
            let fileName = url.lastPathComponent
            guard !fileName.isEmpty, !fileName.hasPrefix(".") else { return nil }
            let lowered = fileName.lowercased()
            guard lowered.hasSuffix(".md"), lowered != "walkthrough.md" else { return nil }
            guard let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey]
            ),
                  values.isDirectory != true,
                  values.isRegularFile == true
            else { return nil }
            return Candidate(
                path: url.path,
                fileName: fileName,
                hasPlanName: lowered.contains("plan"),
                modifiedAt: values.contentModificationDate ?? .distantPast
            )
        }

        return candidates.max { lhs, rhs in
            if lhs.hasPlanName != rhs.hasPlanName {
                return !lhs.hasPlanName && rhs.hasPlanName
            }
            if lhs.modifiedAt != rhs.modifiedAt {
                return lhs.modifiedAt < rhs.modifiedAt
            }
            return lhs.fileName > rhs.fileName
        }?.path
    }

    private func recordFallbackTitleIfNeeded(from text: String) {
        guard TitleStore.shared.title(forTab: tabID) == nil else { return }
        if let context = titleContextProvider?(tabID),
           let userTaskName = context.userTaskName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !userTaskName.isEmpty {
            return
        }
        guard let preview = Self.fallbackTitle(from: text) else { return }
        TitleStore.shared.setTitle(preview, forTab: tabID, source: .fallback)
    }

    nonisolated static func fallbackTitle(from text: String) -> String? {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let firstLine else { return nil }
        guard firstLine.count > 60 else { return firstLine }
        return String(firstLine.prefix(60)).trimmingCharacters(in: .whitespaces) + "…"
    }

    nonisolated static func permissionMode(forModeID modeID: String) -> PermissionMode? {
        switch modeID.lowercased() {
        case "default", "manual", "ask":
            return .manual
        case "accept-edits", "acceptedits", "code":
            return .acceptEdits
        case "plan", "architect":
            return .plan
        case "auto":
            return .auto
        case "bypasspermissions", "bypass", "full-access":
            return .bypassPermissions
        default:
            return nil
        }
    }

    nonisolated static func modeID(for permissionMode: PermissionMode) -> String {
        switch permissionMode {
        case .manual: return AgentPermissionPreset.antigravityDefault.id
        case .acceptEdits: return AgentPermissionPreset.antigravityAcceptEdits.id
        case .plan: return AgentPermissionPreset.antigravityPlan.id
        case .auto: return AgentPermissionPreset.antigravityAuto.id
        case .bypassPermissions: return "bypassPermissions"
        }
    }

    private func errorMessage(_ error: Error) -> String {
        if let failure = error as? ACPClient.Failure {
            return failure.errorDescription ?? String(describing: failure)
        }
        return error.localizedDescription
    }

    private enum SessionFailure: LocalizedError {
        case missingSessionID
        case cannotReopenConversation

        var errorDescription: String? {
            switch self {
            case .missingSessionID:
                return "Antigravity did not return a session ID."
            case .cannotReopenConversation:
                return "This version of Antigravity cannot reopen a conversation."
            }
        }
    }
}
