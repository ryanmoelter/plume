import Foundation
import Observation
import os

/// One headless Antigravity ACP conversation driving a Plume tab.
@MainActor
@Observable
final class AntigravitySession: AgentSession {
    let tabID: UUID
    var taskID: UUID
    let client: ACPClient
    let itemStore: AntigravityItemStore
    let catalogStore: AntigravityCatalogStore
    let subagentStore: AntigravitySubagentStore

    @ObservationIgnored var titleContextProvider: ((UUID) -> (transport: AgentTransport, userTaskName: String?)?)?

    var processIdentifier: Int32? { client.processIdentifier }

    private(set) var sessionID: String?
    private(set) var isReady = false
    private(set) var isLoadingHistory = false
    private(set) var isWorking = false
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
    private(set) var withdrawnQueuedMessages: [[UserContentBlock]] = []

    /// `sendPrompt` records each user turn into `AntigravityItemStore` synchronously
    /// before issuing `session/prompt`, so the transcript already contains every sent message.
    var sentMessages: [OptimisticSentMessage] { [] }
    func settleSentMessages(against transcript: [ChatMessage]) {}

    let supportsPlanApproval = false

    private(set) var supportsImages = false
    private(set) var agentCapabilities = ACPRPC.AgentCapabilities()

    private var hasStartedHandshake = false
    private var activeWorkingDirectory: String?
    private var hasUserSubmitted = false
    private var queuePaused = false
    private var sendsQueueAsOneTurn = false
    private var promptSequence = 0

    private var modelConfigID: String?
    private var effortConfigID: String?
    private var modeConfigID: String?

    private var desiredModel: AgentModel?
    private var desiredModeID: String?
    private var desiredEffort: AgentEffort?

    private var confirmedModel: AgentModel?
    private var confirmedEffort: AgentEffort?
    private var confirmedModePreset: AgentPermissionPreset?

    private var modelMutationGeneration = 0
    private var settledModelGeneration = 0
    private var effortMutationGeneration = 0
    private var settledEffortGeneration = 0
    private var modeMutationGeneration = 0
    private var settledModeGeneration = 0

    private var permissionRequestIDs: [String: ACPRPC.RequestID] = [:]
    private var permissionOptionsByID: [String: [ACPRPC.PermissionOption]] = [:]

    @ObservationIgnored private var handshakeTask: Task<Void, Never>?
    @ObservationIgnored private var activePromptTask: Task<Void, Never>?

    init(
        tabID: UUID,
        taskID: UUID,
        client: ACPClient? = nil,
        itemStore: AntigravityItemStore = .shared,
        catalogStore: AntigravityCatalogStore = .shared,
        subagentStore: AntigravitySubagentStore = .shared
    ) {
        let resolvedClient = client ?? ACPClient.makeDefaultClient()
        self.tabID = tabID
        self.taskID = taskID
        self.client = resolvedClient
        self.itemStore = itemStore
        self.catalogStore = catalogStore
        self.subagentStore = subagentStore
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

    // MARK: - Lifecycle

    func start(
        workingDirectory: String,
        resumeSessionID: String? = nil,
        initialBlocks: [UserContentBlock] = [],
        model: AgentModel? = nil,
        modeID: String? = nil,
        effort: AgentEffort? = nil,
        onSessionID: @escaping (String) -> Void = { _ in }
    ) {
        guard !hasStartedHandshake else { return }
        hasStartedHandshake = true
        let normalizedDirectory = workingDirectory.isEmpty ? nil : workingDirectory
        activeWorkingDirectory = normalizedDirectory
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
            queue.append(QueuedMessage(parts: [.user(normalizedInitial)]))
        }
        if desiredModel == nil { desiredModel = model }
        if desiredModeID == nil { desiredModeID = modeID }
        if desiredEffort == nil { desiredEffort = effort }

        do {
            try client.start(
                workingDirectory: workingDirectory,
                environment: ACPCommand.environment(taskID: taskID, tabID: tabID)
            )
        } catch {
            Log.agent.error("Antigravity launch failed: \(error.localizedDescription, privacy: .public)")
            lastError = error.localizedDescription
            startFailure = ChatStartFailure.classify(error: lastError, exitStatus: nil, provider: .antigravity)
            hasExited = true
            isLoadingHistory = false
            isWorking = false
            StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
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
            queue.append(QueuedMessage(parts: [.user(normalized)]))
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

            let (resolvedID, sessionResult, isFreshSession) = try await openOrResumeSession(
                workingDirectory: workingDirectory,
                resumeSessionID: resumeSessionID,
                capabilities: capabilities
            )
            isLoadingHistory = false
            guard !hasExited, !Task.isCancelled else { return }

            sessionID = resolvedID
            onSessionID(resolvedID)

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
                    if !targetModeID.isEmpty, targetModeID != confirmedModePreset?.id {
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
            isReady = true
            if !isWorking && queue.isEmpty {
                StatusEngine.shared.setStatus(.awaitingReply, taskID: taskID, tabID: tabID)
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
            isWorking = false
            workingSince = nil
            isReady = false
            hasExited = true
            StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
            client.stop()
        }
    }

    private func openOrResumeSession(
        workingDirectory: String,
        resumeSessionID: String?,
        capabilities: ACPRPC.AgentCapabilities
    ) async throws -> (sessionID: String, result: JSONValue, isFreshSession: Bool) {
        let trimmedResume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let resumeID = trimmedResume, !resumeID.isEmpty {
            if capabilities.loadSession {
                itemStore.beginReplay(tabID: tabID)
                subagentStore.beginReplay(tabID: tabID)
                do {
                    let result = try await client.request(
                        "session/load",
                        params: ACPRPC.sessionLoadParams(sessionID: resumeID, cwd: workingDirectory)
                    )
                    guard !hasExited, !Task.isCancelled else {
                        itemStore.restoreReplay(tabID: tabID)
                        subagentStore.restoreReplay(tabID: tabID)
                        throw CancellationError()
                    }
                    itemStore.commitReplay(tabID: tabID)
                    itemStore.finishAssistantTurn(tabID: tabID)
                    subagentStore.commitReplay(tabID: tabID)
                    let resolvedID = result["sessionId"]?.stringValue ?? resumeID
                    return (resolvedID, result, false)
                } catch let failure as ACPClient.Failure {
                    if case .server = failure {
                        itemStore.discardReplayAndClear(tabID: tabID)
                        subagentStore.discardReplayAndClear(tabID: tabID)
                        Log.agent.error("Antigravity session/load failed (\(failure.localizedDescription, privacy: .public)); falling back to session/new")
                    } else {
                        itemStore.restoreReplay(tabID: tabID)
                        subagentStore.restoreReplay(tabID: tabID)
                        throw failure
                    }
                } catch {
                    itemStore.restoreReplay(tabID: tabID)
                    subagentStore.restoreReplay(tabID: tabID)
                    throw error
                }
            } else if capabilities.supportsResume {
                do {
                    let result = try await client.request(
                        "session/resume",
                        params: ACPRPC.sessionResumeParams(sessionID: resumeID, cwd: workingDirectory)
                    )
                    let resolvedID = result["sessionId"]?.stringValue ?? resumeID
                    return (resolvedID, result, false)
                } catch let failure as ACPClient.Failure {
                    guard case .server = failure else { throw failure }
                    itemStore.discardReplayAndClear(tabID: tabID)
                    subagentStore.discardReplayAndClear(tabID: tabID)
                    Log.agent.error("Antigravity session/resume failed (\(failure.localizedDescription, privacy: .public)); falling back to session/new")
                }
            } else {
                itemStore.discardReplayAndClear(tabID: tabID)
                subagentStore.discardReplayAndClear(tabID: tabID)
            }
        }

        let result = try await client.request(
            "session/new",
            params: ACPRPC.sessionNewParams(
                cwd: workingDirectory,
                systemPromptAppend: ACPCommand.systemPromptAppend()
            )
        )
        guard let newID = result["sessionId"]?.stringValue, !newID.isEmpty else {
            throw SessionFailure.missingSessionID
        }
        return (newID, result, true)
    }

    func stop() {
        handshakeTask?.cancel()
        handshakeTask = nil
        activePromptTask?.cancel()
        activePromptTask = nil
        promptSequence += 1

        cancelPendingPermissions()
        itemStore.restoreReplay(tabID: tabID)
        itemStore.finishAssistantTurn(tabID: tabID)
        subagentStore.restoreReplay(tabID: tabID)
        subagentStore.connectionClosed(tabID: tabID)

        isReady = false
        isLoadingHistory = false
        isWorking = false
        workingSince = nil
        sendsQueueAsOneTurn = false
        desiredModel = nil
        desiredModeID = nil
        desiredEffort = nil
        hasExited = true
        client.stop()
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

        guard isReady, !isWorking, !hasExited, let sessionID else {
            queue.append(QueuedMessage(parts: [.user(normalized)]))
            return .queued
        }

        queuePaused = false
        sendPrompt(blocks: normalized, sessionID: sessionID)
        return .sent
    }

    func requeue(_ messages: [QueuedMessage]) {
        queue.append(contentsOf: messages)
    }

    @discardableResult
    func removeQueuedMessage(at index: Int) -> [UserContentBlock]? {
        guard queue.indices.contains(index) else { return nil }
        let removed = queue.remove(at: index)
        if queue.isEmpty {
            sendsQueueAsOneTurn = false
        }
        withdrawnQueuedMessages.append(removed.display)
        return removed.parts.userBlocks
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
        sendsQueueAsOneTurn = true
        queuePaused = false
        if isWorking {
            interrupt()
        } else {
            flushQueue()
        }
    }

    func interrupt() {
        guard isWorking, !hasExited, let sessionID else { return }
        client.notify("session/cancel", params: ACPRPC.sessionCancelParams(sessionID: sessionID))
        cancelPendingPermissions()
        reportPendingPermissions()
    }

    private func sendPrompt(blocks: [UserContentBlock], sessionID: String) {
        itemStore.recordUserMessage(tabID: tabID, blocks: blocks)
        recordFallbackTitleIfNeeded(from: blocks.plainText)

        lastError = nil
        isWorking = true
        if workingSince == nil { workingSince = .now }
        StatusEngine.shared.setStatus(.working, taskID: taskID, tabID: tabID)

        var promptBlocks = ACPRPC.promptBlocks(from: blocks, supportsImages: supportsImages)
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
                    params: ACPRPC.sessionPromptParams(sessionID: sessionID, prompt: promptBlocks)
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
        if let total = response.totalTokens ?? response.inputTokens {
            contextUsedTokens = total
        }
        if let cost = response.costUSD {
            sessionCostUSD = cost
        }

        itemStore.finishAssistantTurn(tabID: tabID)
        isWorking = false
        workingSince = nil
        cancelPendingPermissions()

        let stopReason = response.stopReason ?? "end_turn"
        switch stopReason {
        case "end_turn":
            StatusEngine.shared.setStatus(.awaitingReply, taskID: taskID, tabID: tabID)
            queuePaused = false
            flushQueue()
        case "cancelled":
            StatusEngine.shared.setStatus(.interrupted, taskID: taskID, tabID: tabID)
            if sendsQueueAsOneTurn {
                queuePaused = false
                flushQueue()
            } else {
                queuePaused = true
            }
        case "error":
            lastError = response.errorMessage ?? "Antigravity stopped with an error."
            queuePaused = true
            sendsQueueAsOneTurn = false
            StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
        default:
            queuePaused = true
            sendsQueueAsOneTurn = false
            StatusEngine.shared.setStatus(.awaitingReply, taskID: taskID, tabID: tabID)
        }
    }

    private func failPrompt(error: Error) {
        activePromptTask = nil
        itemStore.finishAssistantTurn(tabID: tabID)
        isWorking = false
        workingSince = nil
        cancelPendingPermissions()

        queuePaused = true
        sendsQueueAsOneTurn = false
        if error is CancellationError {
            StatusEngine.shared.setStatus(.interrupted, taskID: taskID, tabID: tabID)
        } else {
            lastError = errorMessage(error)
            StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
        }
    }

    private func flushQueue() {
        if queue.isEmpty {
            sendsQueueAsOneTurn = false
            return
        }
        guard isReady, !queuePaused, !hasExited, !isWorking, let sessionID else {
            return
        }
        let nextBlocks: [UserContentBlock]
        if sendsQueueAsOneTurn {
            sendsQueueAsOneTurn = false
            nextBlocks = queue.map(\.display).mergedIntoOneTurn
            queue.removeAll()
        } else {
            nextBlocks = queue.removeFirst().display
        }
        guard nextBlocks.hasContent else {
            flushQueue()
            return
        }
        sendPrompt(blocks: nextBlocks, sessionID: sessionID)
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
        permissionMode = Self.permissionMode(forModeID: preset.id)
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
                    confirmedModePreset = resolvedModePreset(for: targetModeID)
                    if generation == modeMutationGeneration {
                        updateCurrentMode(targetModeID)
                    }
                    applyConfigOptionResponse(response)
                }
                return
            } catch {
                guard !hasExited, !Task.isCancelled, generation == modeMutationGeneration else { return }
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
                confirmedModePreset = resolvedModePreset(for: targetModeID)
                if generation == modeMutationGeneration {
                    updateCurrentMode(targetModeID)
                }
                applyConfigOptionResponse(response)
            }
        } catch {
            guard !hasExited, !Task.isCancelled, generation == modeMutationGeneration else { return }
            settledModeGeneration = generation
            Log.agent.error("Antigravity session/set_mode failed: \(error.localizedDescription, privacy: .public)")
            revertToConfirmedMode()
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
            workingDirectory: activeWorkingDirectory,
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
                confirmedModePreset = resolvedModePreset(for: current)
                if !modeInFlight && desiredModeID == nil {
                    updateCurrentMode(current)
                }
            }
        } else if let modesState = configuration.modes {
            if !modesState.availableModes.isEmpty {
                availableModes = modesState.availableModes.map { AgentPermissionPreset(id: $0.id, label: $0.name) }
            }
            if let current = modesState.currentModeID {
                confirmedModePreset = resolvedModePreset(for: current)
                if !modeInFlight && desiredModeID == nil {
                    updateCurrentMode(current)
                }
            }
        }
    }

    private func resolvedModePreset(for modeID: String) -> AgentPermissionPreset {
        availableModes.first(where: { $0.id == modeID })
            ?? AgentPermissionPreset(id: modeID, label: modeID)
    }

    private func revertToConfirmedMode() {
        currentModePreset = confirmedModePreset
        permissionMode = confirmedModePreset.flatMap { Self.permissionMode(forModeID: $0.id) }
    }

    private func updateCurrentMode(_ modeID: String) {
        currentModePreset = resolvedModePreset(for: modeID)
        permissionMode = Self.permissionMode(forModeID: modeID)
    }

    // MARK: - Permissions

    func resolve(_ permission: PendingPermission, with option: PermissionDecisionOption) {
        guard let requestID = permissionRequestIDs.removeValue(forKey: permission.id) else { return }
        permissionOptionsByID.removeValue(forKey: permission.id)
        pendingPermissions.removeAll { $0.id == permission.id }
        client.respond(to: requestID, result: ACPRPC.permissionSelectedResponse(optionID: option.id))
        reportPendingPermissions()
    }

    func resolve(_ permission: PendingPermission, with decision: PermissionDecision) {
        let options = permissionOptionsByID[permission.id] ?? []
        switch decision {
        case .allow:
            if let chosen = options.first(where: { $0.kind == "allow_once" })
                ?? options.first(where: \.allowsAction) {
                resolve(permission, with: PermissionDecisionOption(
                    id: chosen.optionID,
                    label: chosen.name,
                    allowsAction: true
                ))
                return
            }
            if let fallback = permission.decisions.first(where: \.allowsAction) {
                resolve(permission, with: fallback)
                return
            }
        case .deny:
            if let chosen = options.first(where: { $0.kind == "reject_once" })
                ?? options.first(where: { !$0.allowsAction }) {
                resolve(permission, with: PermissionDecisionOption(
                    id: chosen.optionID,
                    label: chosen.name,
                    allowsAction: false
                ))
                return
            }
            if let fallback = permission.decisions.first(where: { !$0.allowsAction }) {
                resolve(permission, with: fallback)
                return
            }
        }

        guard let requestID = permissionRequestIDs.removeValue(forKey: permission.id) else { return }
        permissionOptionsByID.removeValue(forKey: permission.id)
        pendingPermissions.removeAll { $0.id == permission.id }
        client.respond(to: requestID, result: ACPRPC.permissionCancelledResponse())
        reportPendingPermissions()
    }

    func approvePlan(_ permission: PendingPermission) {
        resolve(permission, with: .allow(updatedInput: permission.input))
    }

    func approvePlan(_ permission: PendingPermission, feedback: String) {
        resolve(permission, with: .allow(updatedInput: permission.input))
    }

    func answer(_ permission: PendingPermission, answers: [String: String]) {
        Log.agent.error("Antigravity ACP does not use interactive question permission replies")
        resolve(permission, with: .deny(message: ""))
    }

    private func cancelPendingPermissions() {
        let active = pendingPermissions
        pendingPermissions.removeAll()
        let requestIDs = permissionRequestIDs
        permissionRequestIDs.removeAll()
        permissionOptionsByID.removeAll()
        for permission in active {
            if let requestID = requestIDs[permission.id] {
                client.respond(to: requestID, result: ACPRPC.permissionCancelledResponse())
            }
        }
    }

    private func reportPendingPermissions() {
        guard !hasExited else { return }
        if !pendingPermissions.isEmpty {
            StatusEngine.shared.setStatus(.permissionNeeded, taskID: taskID, tabID: tabID)
        } else {
            StatusEngine.shared.setStatus(isWorking ? .working : .awaitingReply, taskID: taskID, tabID: tabID)
        }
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
             "agent_thought_chunk",
             "user_message_chunk",
             "plan":
            itemStore.applySessionUpdate(tabID: tabID, update: update)

        case "tool_call",
             "tool_call_update":
            itemStore.applySessionUpdate(tabID: tabID, update: update)
            subagentStore.receiveToolCall(tabID: tabID, update: update)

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
                confirmedModePreset = resolvedModePreset(for: modeID)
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
                ?? update["contextUsedTokens"]?.intValue
                ?? update["totalTokens"]?.intValue {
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
        guard method == "session/request_permission" else { return false }

        let key = id.stableKey
        guard permissionRequestIDs[key] == nil else { return true }

        let toolCall = params["toolCall"] ?? .null
        let toolCallID = toolCall["toolCallId"]?.stringValue
        let cachedToolCall = toolCallID.flatMap { itemStore.toolCall(forTab: tabID, id: $0) }

        let title = toolCall["title"]?.stringValue ?? cachedToolCall?.title
        let kind = toolCall["kind"]?.stringValue ?? cachedToolCall?.kind
        let rawInput = (toolCall["rawInput"].flatMap { $0 == .null ? nil : $0 }) ?? cachedToolCall?.rawInput

        let toolName = AntigravityItemStore.displayToolName(kind: kind, title: title)
        let displayName = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : toolName

        let inputDict: [String: JSONValue]
        if let object = rawInput?.objectValue {
            inputDict = object
        } else if let rawInput {
            inputDict = ["input": rawInput]
        } else {
            inputDict = [:]
        }

        let description: String? = rawInput?["command"]?.stringValue
            ?? rawInput?["CommandLine"]?.stringValue
            ?? title

        let parsedOptions = (params["options"]?.arrayValue ?? []).compactMap(ACPRPC.PermissionOption.init(json:))
        let decisions = parsedOptions.map { option in
            PermissionDecisionOption(
                id: option.optionID,
                label: option.name,
                allowsAction: option.allowsAction
            )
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
            interactive: nil,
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
        promptSequence += 1

        itemStore.restoreReplay(tabID: tabID)
        itemStore.finishAssistantTurn(tabID: tabID)
        subagentStore.restoreReplay(tabID: tabID)
        subagentStore.connectionClosed(tabID: tabID)
        pendingPermissions.removeAll()
        permissionRequestIDs.removeAll()
        permissionOptionsByID.removeAll()
        isLoadingHistory = false

        hasExited = true
        exitStatus = status
        isWorking = false
        workingSince = nil
        isReady = false
        queuePaused = true
        sendsQueueAsOneTurn = false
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
        StatusEngine.shared.setStatus(.error, taskID: taskID, tabID: tabID, notifiable: hasUserSubmitted)
    }

    // MARK: - Helpers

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
        case .auto: return "auto"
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

        var errorDescription: String? {
            switch self {
            case .missingSessionID:
                return "Antigravity did not return a session ID."
            }
        }
    }
}
