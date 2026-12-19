import Foundation
import Observation

/// Tracks Antigravity subagents and workflows spawned through a tab's ACP
/// tool calls, watching their `.system_generated/logs/transcript.jsonl` files
/// and publishing Plume's provider-neutral `SubagentTranscript` and
/// `WorkflowRun` models.
@MainActor
@Observable
final class AntigravitySubagentStore {
    static let shared = AntigravitySubagentStore()

    private static let maxNestedDepth = 4

    private struct Child {
        var id: String
        var conversationID: String?
        var toolCallID: String?
        var logPath: String?
        var descriptor: SubagentDescriptor
        var status: TaskStatus
        var transcript: Transcript
        var liveWork: SubagentLiveWork
        var modifiedAt: Date?
        var lastFingerprint: FileFingerprint?
        var depth: Int
        var parentAgentID: String?
        var isKilled = false
        /// Set when `send_message` wakes a settled subagent: keeps status at
        /// `.working` until its transcript file changes from this snapshot.
        var awaitingChangeAfterFingerprint: FileFingerprint?
        var awaitingChangeWithoutFile = false
        var hasParsedTranscriptFile = false
        var syntheticPrompt: String?
        var syntheticOutput: String?
        /// True for agents spawned by `run_workflow`; kept out of top-level
        /// `subagents(forTab:)` so they appear under their workflow run.
        var isWorkflowAgent = false
        /// Most recent tool-call status mapped from ACP frames (used to settle
        /// replayed entries whose log file is missing on disk).
        var lastToolStatus: TaskStatus?
    }

    private struct WorkflowState {
        var runID: String
        var toolCallID: String
        var name: String?
        var description: String?
        var phaseTitles: [String]
        var scriptPath: String?
        var loadedScriptPath: String?
        var status: TaskStatus
        var agentIDs: [String]
        var modifiedAt: Date?
    }

    private struct TabState {
        var children: [String: Child] = [:]
        var idByToolCallID: [String: String] = [:]
        var workflows: [String: WorkflowState] = [:]
        var workflowIDByToolCallID: [String: String] = [:]
        var handledSendMessageToolCallIDs: Set<String> = []
    }

    private struct ReplaySnapshot {
        let state: TabState?
    }

    private struct PendingWorkflowScript: Sendable {
        let runID: String
        let path: String
    }

    private struct PollTarget: Sendable {
        let id: String
        let path: String
        let previousFingerprint: FileFingerprint?
    }

    private struct PollResult: Sendable {
        let id: String
        let fingerprint: FileFingerprint
        let parsed: ParsedTranscript
    }

    private let statusEngine: StatusEngine
    private let overrides: SubagentStatusOverrides
    private let completionTracker: SubagentCompletionTracker
    private let pollInterval: Duration

    private var tabs: [UUID: TabState] = [:]
    private(set) var publishedSubagents: [UUID: [SubagentTranscript]] = [:]
    private(set) var publishedWorkflows: [UUID: [String: WorkflowRun]] = [:]
    @ObservationIgnored private var pollTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var refreshTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingRefreshTabs: Set<UUID> = []
    @ObservationIgnored private var replaySnapshots: [UUID: ReplaySnapshot] = [:]
    @ObservationIgnored private var replayingTabs: Set<UUID> = []

    init(
        statusEngine: StatusEngine = .shared,
        overrides: SubagentStatusOverrides = .shared,
        completionTracker: SubagentCompletionTracker = .shared,
        pollInterval: Duration = .milliseconds(800)
    ) {
        self.statusEngine = statusEngine
        self.overrides = overrides
        self.completionTracker = completionTracker
        self.pollInterval = pollInterval
    }

    // MARK: - Reading

    func subagents(forTab tabID: UUID) -> [SubagentTranscript] {
        let native = publishedSubagents[tabID] ?? []
        guard self === Self.shared else { return native }
        return native + PlumeSubagentPresentation.transcripts(for: tabID)
    }

    func hasWorkingNativeSubagents(forTab tabID: UUID) -> Bool {
        let nativeWorking = (publishedSubagents[tabID] ?? []).contains { $0.status == .working }
        if nativeWorking { return true }
        return (publishedWorkflows[tabID] ?? [:]).values.contains { $0.status == .working }
    }

    func workflowRuns(forTab tabID: UUID) -> [String: WorkflowRun] {
        publishedWorkflows[tabID] ?? [:]
    }

    // MARK: - Tool Call Ingestion

    /// Handles an ACP `tool_call` or `tool_call_update` payload for `tabID`.
    /// Recognizes `invoke_subagent`, `send_message`, `manage_subagents`, and
    /// `run_workflow`.
    func receiveToolCall(tabID: UUID, update: JSONValue) {
        let rawName = update["name"]?.stringValue?.trimmedNonEmpty?.lowercased()
        let title = update["title"]?.stringValue?.trimmedNonEmpty?.lowercased()

        if rawName == "invoke_subagent"
            || title?.contains("invoke_subagent") == true
            || title?.hasPrefix("subagent:") == true {
            handleInvokeSubagent(tabID: tabID, update: update)
            return
        }
        if rawName == "send_message" || title?.contains("send_message") == true {
            handleSendMessage(tabID: tabID, update: update)
            return
        }
        if rawName == "manage_subagents" || title?.contains("manage_subagents") == true {
            handleManageSubagents(tabID: tabID, update: update)
            return
        }
        if rawName == "run_workflow"
            || title?.contains("run_workflow") == true
            || title?.hasPrefix("workflow:") == true {
            handleRunWorkflow(tabID: tabID, update: update)
            return
        }
        // Handle bare ACP `tool_call_update` frames that omit name/title and
        // carry only `toolCallId`, `status`, and `rawOutput`/`content`.
        if let toolCallID = update["toolCallId"]?.stringValue?.trimmedNonEmpty,
           let state = tabs[tabID] {
            if state.idByToolCallID[toolCallID] != nil {
                handleInvokeSubagent(tabID: tabID, update: update)
            } else if state.workflowIDByToolCallID[toolCallID] != nil {
                handleRunWorkflow(tabID: tabID, update: update)
            }
        }
    }

    // MARK: - Manual Overrides & Lifecycle

    /// Sets or clears a manual status override (`.done` or `.interrupted`) for
    /// a subagent and re-publishes immediately.
    func setOverride(tabID: UUID, subagentID: String, status: TaskStatus?) {
        let override: SubagentStatusOverrides.Override? = switch status {
        case .done: .done
        case .interrupted: .interrupted
        default: nil
        }
        overrides.set(override, tabID: tabID, subagentID: subagentID)
        publish(tabID: tabID)
    }

    /// Marks any still-working subagents and workflows for `tabID` as
    /// `.interrupted` and cancels background polling.
    func connectionClosed(tabID: UUID) {
        stopPolling(tabID: tabID)
        guard var state = tabs[tabID] else { return }

        for id in state.children.keys {
            if state.children[id]?.status == .working {
                state.children[id]?.status = .interrupted
                state.children[id]?.awaitingChangeAfterFingerprint = nil
                state.children[id]?.awaitingChangeWithoutFile = false
            }
        }
        for runID in state.workflows.keys {
            if state.workflows[runID]?.status == .working {
                state.workflows[runID]?.status = .interrupted
            }
        }
        tabs[tabID] = state
        publish(tabID: tabID)
    }

    // MARK: - Replay Lifecycle

    /// Snapshots current state and suppresses publishing, `send_message`
    /// re-awakening, and polling until `commitReplay`, `restoreReplay`, or
    /// `discardReplayAndClear` is called.
    func beginReplay(tabID: UUID) {
        if replaySnapshots[tabID] == nil {
            replaySnapshots[tabID] = ReplaySnapshot(state: tabs[tabID])
        }
        replayingTabs.insert(tabID)
        stopPolling(tabID: tabID)
        tabs.removeValue(forKey: tabID)
    }

    /// Commits replayed subagent/workflow state, settles any replayed entry
    /// whose transcript file is missing on disk, publishes once cleanly, and
    /// starts polling only if something is genuinely still live.
    func commitReplay(tabID: UUID) {
        replaySnapshots.removeValue(forKey: tabID)
        replayingTabs.remove(tabID)

        if var state = tabs[tabID] {
            for id in state.children.keys {
                guard var child = state.children[id], child.status == .working else { continue }
                let hasLogOnDisk = child.logPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
                if !hasLogOnDisk {
                    child.status = Self.settledReplayStatus(for: child)
                    child.awaitingChangeAfterFingerprint = nil
                    child.awaitingChangeWithoutFile = false
                    state.children[id] = child
                }
            }
            tabs[tabID] = state
        }

        publish(tabID: tabID)
        if let state = tabs[tabID],
           shouldContinuePolling(tabID: tabID, state: state) || !pendingWorkflowScripts(tabID: tabID).isEmpty {
            scheduleImmediateRefresh(tabID: tabID)
        }
    }

    /// Restores the pre-replay snapshot and resumes normal publishing.
    func restoreReplay(tabID: UUID) {
        guard let snapshot = replaySnapshots.removeValue(forKey: tabID) else { return }
        replayingTabs.remove(tabID)
        if let state = snapshot.state {
            tabs[tabID] = state
        } else {
            tabs.removeValue(forKey: tabID)
        }
        publish(tabID: tabID)
    }

    /// Drops the replay snapshot and clears all tracked state for `tabID`
    /// (used when falling back from a failed resume to a fresh session).
    func discardReplayAndClear(tabID: UUID) {
        replaySnapshots.removeValue(forKey: tabID)
        replayingTabs.remove(tabID)
        stopPolling(tabID: tabID)
        tabs.removeValue(forKey: tabID)
        publish(tabID: tabID)
    }

    /// Removes all tracked state and cancels polling for `tabID`.
    func forget(tabID: UUID) {
        stopPolling(tabID: tabID)
        replaySnapshots.removeValue(forKey: tabID)
        replayingTabs.remove(tabID)
        tabs.removeValue(forKey: tabID)
        publishedSubagents.removeValue(forKey: tabID)
        publishedWorkflows.removeValue(forKey: tabID)
        ChatActivityPacing.keepSubagentPacers(tabID: tabID, working: [])
        publishActivity(tabID: tabID, nativeWorking: false)
    }

    /// Forces an immediate off-main-actor re-read of all active subagent
    /// transcripts and pending workflow scripts for `tabID` (including newly
    /// discovered nested spawns).
    func refreshNow(tabID: UUID) async {
        guard !replayingTabs.contains(tabID) else { return }
        var visited: Set<String> = []
        var changed = false

        let pendingScripts = pendingWorkflowScripts(tabID: tabID)
        if !pendingScripts.isEmpty {
            let loadedScripts = await Task.detached(priority: .utility) {
                pendingScripts.compactMap { item -> (runID: String, path: String, titles: [String])? in
                    guard let data = FileManager.default.contents(atPath: item.path),
                          let script = String(data: data, encoding: .utf8)?.trimmedNonEmpty
                    else { return nil }
                    return (item.runID, item.path, AntigravitySubagentStore.extractPhaseTitles(from: script))
                }
            }.value

            guard !Task.isCancelled, !replayingTabs.contains(tabID), var state = tabs[tabID] else { return }
            for item in pendingScripts {
                if state.workflows[item.runID]?.scriptPath == item.path {
                    state.workflows[item.runID]?.loadedScriptPath = item.path
                }
            }
            for loaded in loadedScripts {
                if state.workflows[loaded.runID]?.scriptPath == loaded.path,
                   !loaded.titles.isEmpty,
                   state.workflows[loaded.runID]?.phaseTitles.isEmpty == true {
                    state.workflows[loaded.runID]?.phaseTitles = loaded.titles
                    changed = true
                }
            }
            tabs[tabID] = state
        }

        // Repeat so nested subagents discovered in a pass are also read right away.
        while let targets = nextPollTargets(tabID: tabID, excluding: visited), !targets.isEmpty {
            visited.formUnion(targets.map(\.id))
            let results = await Task.detached(priority: .utility) {
                targets.compactMap { target -> PollResult? in
                    guard let fingerprint = FileFingerprint(path: target.path),
                          fingerprint != target.previousFingerprint,
                          let parsed = AntigravityTranscriptParser.parse(path: target.path)
                    else { return nil }
                    return PollResult(id: target.id, fingerprint: fingerprint, parsed: parsed)
                }
            }.value

            guard !Task.isCancelled, !replayingTabs.contains(tabID), var state = tabs[tabID] else { return }
            for result in results {
                if applyParsedTranscript(result.parsed, fingerprint: result.fingerprint, toChildID: result.id, in: &state) {
                    changed = true
                }
            }
            tabs[tabID] = state
            if results.isEmpty { break }
        }

        if changed {
            publish(tabID: tabID)
        } else if let state = tabs[tabID], !shouldContinuePolling(tabID: tabID, state: state) {
            stopPolling(tabID: tabID)
        }
    }

    // MARK: - Tool Call Handlers

    private func handleInvokeSubagent(tabID: UUID, update: JSONValue) {
        let input = Self.inputObject(from: update)
        let toolCallID = update["toolCallId"]?.stringValue?.trimmedNonEmpty
        let outputText = Self.outputText(from: update)
        let launch = Self.subagentLaunchResults(from: update).first
        let mappedStatus = Self.taskStatus(fromToolStatus: update["status"]?.stringValue)

        var state = tabs[tabID] ?? TabState()
        let oldID = toolCallID.flatMap { state.idByToolCallID[$0] }
        let targetID = launch?.conversationID ?? oldID ?? toolCallID
        guard let targetID else { return }

        // Promote existing toolCallID-keyed entry to conversationID even if
        // state.children[targetID] already exists (e.g. from nested discovery).
        if let oldID, oldID != targetID {
            promoteChild(from: oldID, to: targetID, tabID: tabID, in: &state)
        }

        var child = state.children[targetID] ?? makeEmptyChild(id: targetID, depth: 0, parentAgentID: nil)
        if let toolCallID {
            child.toolCallID = toolCallID
            child.descriptor.toolUseID = child.descriptor.toolUseID ?? toolCallID
            state.idByToolCallID[toolCallID] = targetID
        }
        if let conversationID = launch?.conversationID {
            child.conversationID = conversationID
        }
        if let mappedStatus {
            child.lastToolStatus = mappedStatus
        }
        if let role = Self.stringArg(input["Role"]) {
            child.descriptor.name = role
        }
        if let typeName = Self.stringArg(input["TypeName"]) {
            child.descriptor.agentType = typeName
        }
        if let prompt = Self.stringArg(input["Prompt"]) {
            child.descriptor.description = child.descriptor.description ?? prompt
            child.syntheticPrompt = prompt
        }
        if let model = Self.stringArg(input["Model"]), model != "inherit" {
            child.descriptor.model = model
        }
        if let logPath = launch?.logPath {
            child.logPath = logPath
        }
        if let outputText, !outputText.isEmpty {
            child.syntheticOutput = outputText
        }

        child.modifiedAt = .now

        var shouldRefresh = false
        if child.logPath != nil, !child.isKilled {
            if !child.hasParsedTranscriptFile {
                if mappedStatus == .error || mappedStatus == .interrupted {
                    child.status = mappedStatus!
                } else if child.status == .notStarted || child.status == .done {
                    // An async invoke_subagent returns "completed" as soon as
                    // the child is launched; stay `.working` until its log file
                    // appears and reports a real terminal status.
                    child.status = .working
                }
                applySyntheticTranscript(to: &child)
            }
            state.children[targetID] = child
            shouldRefresh = (child.status == .working)
        } else if !child.isKilled {
            if let mappedStatus {
                child.status = mappedStatus
            } else if child.status == .notStarted {
                child.status = .working
            }
            applySyntheticTranscript(to: &child)
            state.children[targetID] = child
        } else {
            state.children[targetID] = child
        }

        tabs[tabID] = state
        publish(tabID: tabID)
        if shouldRefresh, !replayingTabs.contains(tabID) {
            scheduleImmediateRefresh(tabID: tabID)
        }
    }

    private func handleSendMessage(tabID: UUID, update: JSONValue) {
        guard !replayingTabs.contains(tabID) else { return }
        let mappedStatus = Self.taskStatus(fromToolStatus: update["status"]?.stringValue)
        if mappedStatus == .error || mappedStatus == .interrupted {
            return
        }

        let input = Self.inputObject(from: update)
        guard let recipient = Self.stringArg(input["Recipient"]) else { return }
        guard var state = tabs[tabID], var child = state.children[recipient] else { return }
        guard let logPath = child.logPath else { return }

        if let toolCallID = update["toolCallId"]?.stringValue?.trimmedNonEmpty {
            guard state.handledSendMessageToolCallIDs.insert(toolCallID).inserted else { return }
        }

        child.isKilled = false
        child.status = .working
        child.modifiedAt = .now
        child.awaitingChangeAfterFingerprint = child.lastFingerprint ?? FileFingerprint(path: logPath)
        child.awaitingChangeWithoutFile = (child.awaitingChangeAfterFingerprint == nil)
        state.children[recipient] = child
        tabs[tabID] = state
        publish(tabID: tabID)
    }

    private func handleManageSubagents(tabID: UUID, update: JSONValue) {
        guard Self.taskStatus(fromToolStatus: update["status"]?.stringValue) == .done else { return }
        let input = Self.inputObject(from: update)
        guard let action = Self.stringArg(input["Action"])?.lowercased() else { return }
        guard var state = tabs[tabID] else { return }

        var changed = false
        switch action {
        case "kill_all":
            for id in state.children.keys {
                state.children[id]?.isKilled = true
                state.children[id]?.status = .interrupted
                state.children[id]?.awaitingChangeAfterFingerprint = nil
                state.children[id]?.awaitingChangeWithoutFile = false
                state.children[id]?.modifiedAt = .now
                changed = true
            }
        case "kill":
            let ids = Self.stringArrayArg(input["ConversationIds"])
            for id in ids where state.children[id] != nil {
                state.children[id]?.isKilled = true
                state.children[id]?.status = .interrupted
                state.children[id]?.awaitingChangeAfterFingerprint = nil
                state.children[id]?.awaitingChangeWithoutFile = false
                state.children[id]?.modifiedAt = .now
                changed = true
            }
        default:
            break
        }

        if changed {
            tabs[tabID] = state
            publish(tabID: tabID)
        }
    }

    private func handleRunWorkflow(tabID: UUID, update: JSONValue) {
        let input = Self.inputObject(from: update)
        let toolCallID = update["toolCallId"]?.stringValue?.trimmedNonEmpty
        let explicitRunID = Self.workflowRunID(from: update)

        var state = tabs[tabID] ?? TabState()
        let oldRunID = toolCallID.flatMap { state.workflowIDByToolCallID[$0] }
        let runID = explicitRunID ?? oldRunID ?? toolCallID
        guard let runID else { return }

        if let oldRunID, oldRunID != runID {
            promoteWorkflow(from: oldRunID, to: runID, in: &state)
        }

        var workflow = state.workflows[runID] ?? WorkflowState(
            runID: runID,
            toolCallID: toolCallID ?? runID,
            name: nil,
            description: nil,
            phaseTitles: [],
            scriptPath: nil,
            loadedScriptPath: nil,
            status: .working,
            agentIDs: [],
            modifiedAt: nil
        )

        if let toolCallID {
            workflow.toolCallID = toolCallID
            state.workflowIDByToolCallID[toolCallID] = runID
        }
        if let description = Self.stringArg(input["Description"]) {
            workflow.name = description
            workflow.description = description
        }
        var shouldRefresh = false
        if let inlineScript = Self.stringArg(input["Script"]) ?? Self.stringArg(input["script"]) {
            let phases = Self.extractPhaseTitles(from: inlineScript)
            if !phases.isEmpty {
                workflow.phaseTitles = phases
            }
        } else if let rawPath = Self.stringArg(input["ScriptPath"]) ?? Self.stringArg(input["scriptPath"]),
                  let localPath = AntigravityTranscriptParser.localPath(fromURIOrPath: rawPath) {
            if workflow.scriptPath != localPath {
                workflow.scriptPath = localPath
                workflow.loadedScriptPath = nil
            }
            if workflow.phaseTitles.isEmpty, workflow.loadedScriptPath != localPath {
                shouldRefresh = true
            }
        }
        if let mapped = Self.taskStatus(fromToolStatus: update["status"]?.stringValue) {
            workflow.status = mapped
        }

        let launches = Self.subagentLaunchResults(from: update)
        for launch in launches {
            if !workflow.agentIDs.contains(launch.conversationID) {
                workflow.agentIDs.append(launch.conversationID)
            }
            var agent = state.children[launch.conversationID]
                ?? makeEmptyChild(id: launch.conversationID, depth: 0, parentAgentID: nil)
            agent.conversationID = launch.conversationID
            agent.isWorkflowAgent = true
            agent.logPath = launch.logPath ?? agent.logPath
            agent.lastToolStatus = workflow.status
            agent.modifiedAt = .now
            if agent.status == .notStarted {
                agent.status = workflow.status == .working ? .working : workflow.status
            }
            state.children[launch.conversationID] = agent
            if agent.logPath != nil, !agent.isKilled, agent.status == .working {
                shouldRefresh = true
            }
        }

        if workflow.status != .working {
            for agentID in workflow.agentIDs {
                guard var agent = state.children[agentID],
                      agent.logPath == nil,
                      agent.status == .working
                else { continue }
                agent.status = workflow.status
                agent.lastToolStatus = workflow.status
                agent.awaitingChangeAfterFingerprint = nil
                agent.awaitingChangeWithoutFile = false
                agent.modifiedAt = .now
                state.children[agentID] = agent
            }
        }

        workflow.modifiedAt = .now
        state.workflows[runID] = workflow
        tabs[tabID] = state
        publish(tabID: tabID)
        if shouldRefresh, !replayingTabs.contains(tabID) {
            scheduleImmediateRefresh(tabID: tabID)
        }
    }

    // MARK: - Transcript Application & Nested Discovery

    private func makeEmptyChild(id: String, depth: Int, parentAgentID: String?) -> Child {
        var descriptor = SubagentDescriptor()
        descriptor.parentAgentID = parentAgentID
        return Child(
            id: id,
            conversationID: nil,
            toolCallID: nil,
            logPath: nil,
            descriptor: descriptor,
            status: .notStarted,
            transcript: Transcript(sessionID: id),
            liveWork: SubagentLiveWork(messages: []),
            modifiedAt: nil,
            lastFingerprint: nil,
            depth: depth,
            parentAgentID: parentAgentID
        )
    }

    private func promoteChild(from oldID: String, to newID: String, tabID: UUID, in state: inout TabState) {
        guard let old = state.children.removeValue(forKey: oldID) else { return }
        if var existing = state.children[newID] {
            existing.toolCallID = existing.toolCallID ?? old.toolCallID
            existing.conversationID = newID
            existing.logPath = existing.logPath ?? old.logPath
            existing.descriptor.name = existing.descriptor.name ?? old.descriptor.name
            existing.descriptor.agentType = existing.descriptor.agentType ?? old.descriptor.agentType
            existing.descriptor.description = existing.descriptor.description ?? old.descriptor.description
            existing.descriptor.model = existing.descriptor.model ?? old.descriptor.model
            existing.descriptor.toolUseID = existing.descriptor.toolUseID ?? old.descriptor.toolUseID
            existing.descriptor.parentAgentID = existing.descriptor.parentAgentID ?? old.descriptor.parentAgentID
            existing.syntheticPrompt = existing.syntheticPrompt ?? old.syntheticPrompt
            existing.syntheticOutput = existing.syntheticOutput ?? old.syntheticOutput
            existing.isWorkflowAgent = existing.isWorkflowAgent || old.isWorkflowAgent
            existing.lastToolStatus = existing.lastToolStatus ?? old.lastToolStatus
            state.children[newID] = existing
        } else {
            var promoted = old
            promoted.id = newID
            promoted.conversationID = newID
            state.children[newID] = promoted
        }
        if let oldOverride = overrides.override(tabID: tabID, subagentID: oldID) {
            if overrides.override(tabID: tabID, subagentID: newID) == nil {
                overrides.set(oldOverride, tabID: tabID, subagentID: newID)
            }
            overrides.set(nil, tabID: tabID, subagentID: oldID)
        }
        if let toolCallID = old.toolCallID {
            state.idByToolCallID[toolCallID] = newID
        }
        for key in state.idByToolCallID.keys where state.idByToolCallID[key] == oldID {
            state.idByToolCallID[key] = newID
        }
        for id in state.children.keys where state.children[id]?.parentAgentID == oldID {
            state.children[id]?.parentAgentID = newID
            state.children[id]?.descriptor.parentAgentID = newID
        }
    }

    private func promoteWorkflow(from oldRunID: String, to newRunID: String, in state: inout TabState) {
        guard let old = state.workflows.removeValue(forKey: oldRunID) else { return }
        if var existing = state.workflows[newRunID] {
            existing.name = existing.name ?? old.name
            existing.description = existing.description ?? old.description
            if existing.phaseTitles.isEmpty {
                existing.phaseTitles = old.phaseTitles
            }
            existing.scriptPath = existing.scriptPath ?? old.scriptPath
            existing.loadedScriptPath = existing.loadedScriptPath ?? old.loadedScriptPath
            for agentID in old.agentIDs where !existing.agentIDs.contains(agentID) {
                existing.agentIDs.append(agentID)
            }
            if existing.modifiedAt == nil {
                existing.modifiedAt = old.modifiedAt
            }
            state.workflows[newRunID] = existing
        } else {
            var promoted = old
            promoted.runID = newRunID
            state.workflows[newRunID] = promoted
        }
        for key in state.workflowIDByToolCallID.keys where state.workflowIDByToolCallID[key] == oldRunID {
            state.workflowIDByToolCallID[key] = newRunID
        }
    }

    @discardableResult
    private func applyParsedTranscript(
        _ parsed: ParsedTranscript,
        fingerprint: FileFingerprint?,
        toChildID id: String,
        in state: inout TabState
    ) -> Bool {
        guard var child = state.children[id], !child.isKilled else { return false }

        var transcript = parsed.transcript
        transcript.sessionID = child.conversationID ?? child.id
        if transcript.model == nil {
            transcript.model = child.descriptor.model
        }

        child.transcript = transcript
        child.liveWork = parsed.liveWork
        child.modifiedAt = parsed.lastModified ?? child.modifiedAt
        child.hasParsedTranscriptFile = true

        if let model = parsed.model, child.descriptor.model == nil {
            child.descriptor.model = model
        }

        let fileChangedSinceWake: Bool
        if child.awaitingChangeWithoutFile {
            fileChangedSinceWake = true
        } else if let wakeFingerprint = child.awaitingChangeAfterFingerprint {
            fileChangedSinceWake = (fingerprint != wakeFingerprint)
        } else {
            fileChangedSinceWake = true
        }

        if fileChangedSinceWake {
            child.awaitingChangeAfterFingerprint = nil
            child.awaitingChangeWithoutFile = false
            child.status = parsed.derivedStatus
        } else {
            child.status = .working
        }
        child.lastFingerprint = fingerprint
        state.children[id] = child

        // Register nested subagents up to maxNestedDepth, cycle-safe. Their
        // transcript files are parsed off MainActor by refreshNow's loop.
        if child.depth < Self.maxNestedDepth {
            for spawn in parsed.nestedSpawns {
                guard spawn.conversationID != id,
                      !isAncestor(spawn.conversationID, of: id, in: state)
                else { continue }

                var nested = state.children[spawn.conversationID]
                    ?? makeEmptyChild(id: spawn.conversationID, depth: child.depth + 1, parentAgentID: id)
                nested.conversationID = spawn.conversationID
                nested.toolCallID = nested.toolCallID ?? spawn.toolUseID
                nested.parentAgentID = nested.parentAgentID ?? id
                nested.descriptor.parentAgentID = nested.descriptor.parentAgentID ?? id
                nested.descriptor.toolUseID = nested.descriptor.toolUseID ?? spawn.toolUseID
                nested.descriptor.name = nested.descriptor.name ?? spawn.role
                nested.descriptor.agentType = nested.descriptor.agentType ?? spawn.typeName
                nested.descriptor.description = nested.descriptor.description ?? spawn.prompt
                nested.descriptor.model = nested.descriptor.model ?? spawn.model
                nested.logPath = nested.logPath ?? spawn.logPath
                nested.depth = min(nested.depth, child.depth + 1)
                if nested.modifiedAt == nil {
                    nested.modifiedAt = parsed.lastModified ?? .now
                }
                if nested.status == .notStarted {
                    nested.status = .working
                }
                state.children[spawn.conversationID] = nested
            }
        }

        return true
    }

    private func isAncestor(_ candidateID: String, of startID: String, in state: TabState) -> Bool {
        var current = state.children[startID]?.parentAgentID
        var seen: Set<String> = [startID]
        while let parent = current, seen.insert(parent).inserted {
            if parent == candidateID { return true }
            current = state.children[parent]?.parentAgentID
        }
        return false
    }

    private func applySyntheticTranscript(to child: inout Child) {
        guard !child.hasParsedTranscriptFile else { return }
        var messages: [ChatMessage] = []
        if let prompt = child.syntheticPrompt?.trimmedNonEmpty {
            messages.append(ChatMessage(
                id: "\(child.id)-prompt",
                role: .user,
                blocks: [.markdown(prompt)],
                timestamp: nil
            ))
        }
        if let output = child.syntheticOutput?.trimmedNonEmpty {
            messages.append(ChatMessage(
                id: "\(child.id)-output",
                role: .assistant,
                blocks: [.markdown(output)],
                timestamp: nil
            ))
        }
        child.transcript = Transcript(
            messages: messages,
            model: child.descriptor.model,
            sessionID: child.conversationID ?? child.id
        )
        child.liveWork = SubagentLiveWork(messages: messages)
    }

    // MARK: - Publishing & Polling

    private func publish(tabID: UUID) {
        if replayingTabs.contains(tabID) {
            return
        }
        guard let state = tabs[tabID] else {
            publishedSubagents.removeValue(forKey: tabID)
            publishedWorkflows.removeValue(forKey: tabID)
            stopPolling(tabID: tabID)
            ChatActivityPacing.keepSubagentPacers(tabID: tabID, working: [])
            publishActivity(tabID: tabID, nativeWorking: false)
            return
        }

        let topLevel = state.children.values
            .filter { !$0.isWorkflowAgent }
            .map { makeSubagentTranscript($0) }
        let applied = overrides.applying(topLevel, tabID: tabID).sorted {
            if $0.modifiedAt == $1.modifiedAt { return $0.id < $1.id }
            return ($0.modifiedAt ?? .distantPast) < ($1.modifiedAt ?? .distantPast)
        }
        publishedSubagents[tabID] = applied

        let workflows = buildWorkflowRuns(from: state, tabID: tabID)
        publishedWorkflows[tabID] = workflows

        let topLevelWorkingIDs = applied.filter { $0.status == .working }.map(\.id)
        let workflowWorkingIDs = state.children.values
            .filter { $0.isWorkflowAgent && effectiveStatus(of: $0, tabID: tabID) == .working }
            .map(\.id)
        let workingIDs = Set(topLevelWorkingIDs + workflowWorkingIDs)
        ChatActivityPacing.keepSubagentPacers(tabID: tabID, working: workingIDs)
        completionTracker.observe(applied, tabID: tabID)

        let hasWorking = !workingIDs.isEmpty || workflows.values.contains { $0.status == .working }
        publishActivity(tabID: tabID, nativeWorking: hasWorking)

        if shouldContinuePolling(tabID: tabID, state: state) {
            ensurePolling(tabID: tabID)
        } else {
            stopPolling(tabID: tabID)
        }
    }

    private func publishActivity(tabID: UUID, nativeWorking: Bool) {
        if self === Self.shared {
            PlumeSubagentStore.shared.publishActivity(
                tabID: tabID,
                nativeWorking: nativeWorking,
                statusEngine: statusEngine
            )
        } else {
            statusEngine.setSubagentActivity(tabID: tabID, working: nativeWorking)
        }
    }

    private func makeSubagentTranscript(_ child: Child) -> SubagentTranscript {
        var descriptor = child.descriptor
        if descriptor.description == nil {
            descriptor.description = descriptor.name
        }
        return SubagentTranscript(
            id: child.id,
            transcript: child.transcript,
            modifiedAt: child.modifiedAt,
            descriptor: descriptor.isEmpty ? nil : descriptor,
            status: child.status,
            provider: .antigravity,
            liveWork: child.liveWork
        )
    }

    private func effectiveStatus(of child: Child, tabID: UUID) -> TaskStatus {
        guard child.status == .working,
              let override = overrides.override(tabID: tabID, subagentID: child.id)
        else { return child.status }
        return override.status
    }

    private func buildWorkflowRuns(from state: TabState, tabID: UUID) -> [String: WorkflowRun] {
        var result: [String: WorkflowRun] = [:]
        for (runID, workflow) in state.workflows {
            let rawAgents = workflow.agentIDs.compactMap { state.children[$0] }.map { makeSubagentTranscript($0) }
            let agents = overrides.applying(rawAgents, tabID: tabID)

            let phases: [WorkflowRun.Phase]
            if workflow.phaseTitles.isEmpty {
                phases = agents.isEmpty ? [] : [WorkflowRun.Phase(title: nil, agents: agents)]
            } else {
                phases = workflow.phaseTitles.enumerated().map { index, title in
                    let isLast = index == workflow.phaseTitles.count - 1
                    return WorkflowRun.Phase(title: title, agents: isLast ? agents : [])
                }
            }

            result[runID] = WorkflowRun(
                id: runID,
                taskID: workflow.toolCallID,
                name: workflow.name,
                description: workflow.description,
                status: workflow.status,
                phases: phases,
                totalCount: agents.count
            )
        }
        return result
    }

    private func pendingWorkflowScripts(tabID: UUID) -> [PendingWorkflowScript] {
        guard let state = tabs[tabID] else { return [] }
        return state.workflows.values.compactMap { workflow in
            guard workflow.phaseTitles.isEmpty,
                  let scriptPath = workflow.scriptPath,
                  workflow.loadedScriptPath != scriptPath
            else { return nil }
            return PendingWorkflowScript(runID: workflow.runID, path: scriptPath)
        }
    }

    private func shouldContinuePolling(tabID: UUID, state: TabState) -> Bool {
        state.children.values.contains { child in
            !child.isKilled && child.logPath != nil && effectiveStatus(of: child, tabID: tabID) == .working
        }
    }

    private func nextPollTargets(tabID: UUID, excluding visited: Set<String>) -> [PollTarget]? {
        guard let state = tabs[tabID] else { return nil }
        return state.children.values.compactMap { child in
            guard !visited.contains(child.id),
                  !child.isKilled,
                  let logPath = child.logPath,
                  effectiveStatus(of: child, tabID: tabID) == .working
            else { return nil }
            return PollTarget(id: child.id, path: logPath, previousFingerprint: child.lastFingerprint)
        }
    }

    private func scheduleImmediateRefresh(tabID: UUID) {
        guard !replayingTabs.contains(tabID) else { return }
        if refreshTasks[tabID] != nil {
            pendingRefreshTabs.insert(tabID)
            return
        }
        refreshTasks[tabID] = Task { [weak self] in
            defer {
                self?.refreshTasks.removeValue(forKey: tabID)
                self?.pendingRefreshTabs.remove(tabID)
            }
            guard let self else { return }
            await self.refreshNow(tabID: tabID)
            while !Task.isCancelled, self.pendingRefreshTabs.remove(tabID) != nil {
                await self.refreshNow(tabID: tabID)
            }
        }
    }

    private func ensurePolling(tabID: UUID) {
        guard !replayingTabs.contains(tabID) else { return }
        guard pollTasks[tabID] == nil else { return }
        let interval = pollInterval
        pollTasks[tabID] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.refreshNow(tabID: tabID)
                guard let state = self.tabs[tabID],
                      self.shouldContinuePolling(tabID: tabID, state: state)
                else {
                    self.pollTasks.removeValue(forKey: tabID)
                    return
                }
            }
        }
    }

    private func stopPolling(tabID: UUID) {
        pollTasks.removeValue(forKey: tabID)?.cancel()
        refreshTasks.removeValue(forKey: tabID)?.cancel()
        pendingRefreshTabs.remove(tabID)
    }

    // MARK: - Payload Helpers

    private static func inputObject(from update: JSONValue) -> [String: JSONValue] {
        update["rawInput"]?.objectValue ?? update["args"]?.objectValue ?? [:]
    }

    private static func stringArg(_ value: JSONValue?) -> String? {
        value?.stringValue.map(AntigravityTranscriptParser.unquoteJSONString)?.trimmedNonEmpty
    }

    private static func stringArrayArg(_ value: JSONValue?) -> [String] {
        value?.arrayValue?.compactMap { stringArg($0) } ?? []
    }

    private static func outputText(from update: JSONValue) -> String? {
        var parts: [String] = []
        if let rawOutput = update["rawOutput"], rawOutput != .null {
            let extracted = extractText(from: rawOutput)
            if let text = extracted.trimmedNonEmpty {
                parts.append(text)
            }
        }
        if let content = update["content"] {
            let extracted = extractText(from: content)
            if let text = extracted.trimmedNonEmpty, !parts.contains(text) {
                parts.append(text)
            }
        }
        let joined = parts.joined(separator: "\n")
        return joined.trimmedNonEmpty
    }

    private static func extractText(from value: JSONValue) -> String {
        switch value {
        case .string(let text):
            return text
        case .array(let array):
            return array.map(extractText(from:)).filter { !$0.isEmpty }.joined(separator: "\n")
        case .object(let fields):
            if let inner = fields["content"] {
                let text = extractText(from: inner)
                if !text.isEmpty { return text }
            }
            if let text = fields["text"]?.stringValue {
                return text
            }
            if let text = fields["output"]?.stringValue {
                return text
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(value) else { return "" }
            return String(decoding: data, as: UTF8.self)
        case .number, .bool, .null:
            return ""
        }
    }

    private static func settledReplayStatus(for child: Child) -> TaskStatus {
        switch child.lastToolStatus {
        case .done: .done
        case .error: .error
        default: .interrupted
        }
    }

    private static func subagentLaunchResults(from update: JSONValue) -> [(conversationID: String, logPath: String?)] {
        var combined: [(conversationID: String, logPath: String?)] = []
        var indexByID: [String: Int] = [:]
        for source in [update["rawOutput"], update["content"]] {
            guard let source, source != .null else { continue }
            for entry in AntigravityTranscriptParser.parseSubagentLaunchResults(from: source) {
                if let existingIndex = indexByID[entry.conversationID] {
                    if combined[existingIndex].logPath == nil, let logPath = entry.logPath {
                        combined[existingIndex].logPath = logPath
                    }
                } else {
                    indexByID[entry.conversationID] = combined.count
                    combined.append(entry)
                }
            }
        }
        return combined
    }

    private static func workflowRunID(from update: JSONValue) -> String? {
        update["rawOutput"].flatMap(AntigravityTranscriptParser.extractWorkflowRunID(from:))
            ?? update["content"].flatMap(AntigravityTranscriptParser.extractWorkflowRunID(from:))
    }

    private static func taskStatus(fromToolStatus raw: String?) -> TaskStatus? {
        switch raw?.lowercased() {
        case "pending", "in_progress", "running": .working
        case "completed", "done", "success", "succeeded": .done
        case "failed", "error": .error
        case "cancelled", "canceled", "interrupted": .interrupted
        default: nil
        }
    }

    /// Extracts `phase("...")` / `phase('...')` titles from a Python workflow
    /// script in declaration order, deduplicating repeated names.
    nonisolated static func extractPhaseTitles(from script: String) -> [String] {
        let pattern = #"\bphase\s*\(\s*(?:"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(script.startIndex..., in: script)
        var titles: [String] = []
        var seen: Set<String> = []
        for match in regex.matches(in: script, range: range) {
            let groupRange = Range(match.range(at: 1), in: script) ?? Range(match.range(at: 2), in: script)
            guard let groupRange else { continue }
            let raw = String(script[groupRange])
            guard let title = raw.trimmedNonEmpty, seen.insert(title).inserted else { continue }
            titles.append(title)
        }
        return titles
    }
}
