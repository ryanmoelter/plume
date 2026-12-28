import Foundation

/// Tracks work that outlives a turn in headless Antigravity sessions
/// (backgrounded `run_command` tasks and `schedule` timers/crons) and reports
/// it wholesale to `BackgroundTaskTracker` so Stay Awake holds until the work
/// exits, expires, is killed, or the session/tab closes.
///
/// Native subagents (`invoke_subagent`) and workflows (`run_workflow`) are
/// intentionally excluded here — `AntigravitySubagentStore` already holds Stay
/// Awake for them through `StatusEngine` subagent activity.
@MainActor
final class AntigravityBackgroundTaskTracker {
    static let shared = AntigravityBackgroundTaskTracker()

    private struct PendingCall {
        enum Kind {
            case runCommand(commandLine: String?, summary: String?, isDaemon: Bool)
            case schedule(
                durationSeconds: Int?,
                cronExpression: String?,
                prompt: String?,
                maxIterations: Int?,
                isDaemon: Bool
            )
            case manageTask(action: String?, taskID: String?)
        }

        var kind: Kind
    }

    private struct TabState {
        var pendingCalls: [String: PendingCall] = [:]
        var entries: [String: BackgroundTaskTracker.Entry] = [:]
        /// Accumulates consecutive `user_message_chunk` fragments so a
        /// completion notification split across chunks is still recognized.
        var pendingMessageBuffer: String = ""
    }

    private struct ReplaySnapshot {
        let state: TabState?
    }

    private static let maxMessageBufferLength = 8_192

    private let tracker: BackgroundTaskTracker
    private let now: () -> Date

    private var tabs: [UUID: TabState] = [:]
    private var replaySnapshots: [UUID: ReplaySnapshot] = [:]
    private var replayingTabs: Set<UUID> = []

    init(
        tracker: BackgroundTaskTracker = .shared,
        now: @escaping () -> Date = Date.init
    ) {
        self.tracker = tracker
        self.now = now
    }

    // MARK: - Ingestion

    /// Handles an ACP `tool_call` or `tool_call_update` payload for `tabID`.
    func receiveToolCall(tabID: UUID, update: JSONValue) {
        let rawName = update["name"]?.stringValue?.trimmedNonEmpty?.lowercased()
        let title = update["title"]?.stringValue?.trimmedNonEmpty?.lowercased()
        let kind = update["kind"]?.stringValue?.trimmedNonEmpty?.lowercased()
        let toolCallID = update["toolCallId"]?.stringValue?.trimmedNonEmpty

        // Clear any trailing message chunk buffer once a tool boundary arrives
        // so an earlier completion notice cannot retire a reused task ID.
        if tabs[tabID]?.pendingMessageBuffer.isEmpty == false {
            tabs[tabID]?.pendingMessageBuffer = ""
        }

        // Subagents and workflows are tracked by AntigravitySubagentStore.
        if Self.isSubagentOrWorkflowTool(rawName: rawName, title: title) {
            return
        }

        if rawName == "run_command"
            || (rawName == nil && (title == "run_command" || title?.hasPrefix("run_command:") == true)) {
            handleRunCommand(tabID: tabID, toolCallID: toolCallID, update: update)
            return
        }
        if rawName == "schedule"
            || (rawName == nil && (title == "schedule" || title?.hasPrefix("schedule:") == true)) {
            handleSchedule(tabID: tabID, toolCallID: toolCallID, update: update)
            return
        }
        if rawName == "manage_task"
            || (rawName == nil && (title == "manage_task" || title?.hasPrefix("manage_task:") == true)) {
            handleManageTask(tabID: tabID, toolCallID: toolCallID, update: update)
            return
        }

        // Bare `tool_call_update` frames may omit name/title and identify the
        // call only by `toolCallId`.
        if let toolCallID, let existing = tabs[tabID]?.pendingCalls[toolCallID] {
            switch existing.kind {
            case .runCommand:
                handleRunCommand(tabID: tabID, toolCallID: toolCallID, update: update)
            case .schedule:
                handleSchedule(tabID: tabID, toolCallID: toolCallID, update: update)
            case .manageTask:
                handleManageTask(tabID: tabID, toolCallID: toolCallID, update: update)
            }
            return
        }

        if kind == "execute", rawName == nil || rawName == "execute" || rawName == "bash" {
            handleRunCommand(tabID: tabID, toolCallID: toolCallID, update: update)
        }
    }

    /// Inspects incoming user/system message text (for example from
    /// `user_message_chunk` completion notifications) and retires any matching
    /// tracked background task.
    func receiveMessageText(tabID: UUID, text: String) {
        guard !text.isEmpty else { return }
        guard var state = tabs[tabID], !state.entries.isEmpty else { return }

        state.pendingMessageBuffer.append(text)
        if state.pendingMessageBuffer.count > Self.maxMessageBufferLength {
            state.pendingMessageBuffer = String(state.pendingMessageBuffer.suffix(Self.maxMessageBufferLength))
        }

        let matches = Self.retiredTaskMatches(inMessageText: state.pendingMessageBuffer)
        var changed = false
        var lastConsumedEnd: String.Index?
        for match in matches {
            if state.entries.removeValue(forKey: match.id) != nil {
                changed = true
                lastConsumedEnd = match.endIndex
            }
        }
        if let lastConsumedEnd {
            state.pendingMessageBuffer = String(state.pendingMessageBuffer[lastConsumedEnd...])
        }
        tabs[tabID] = state
        if changed {
            publish(tabID: tabID)
        }
    }

    // MARK: - Replay & Lifecycle

    /// Snapshots current state and suppresses publishing to
    /// `BackgroundTaskTracker` until `commitReplay`, `restoreReplay`, or
    /// `discardReplayAndClear` is called.
    func beginReplay(tabID: UUID) {
        if replaySnapshots[tabID] == nil {
            replaySnapshots[tabID] = ReplaySnapshot(state: tabs[tabID])
        }
        replayingTabs.insert(tabID)
        tabs.removeValue(forKey: tabID)
    }

    /// Ends the replay with nothing running: background work ends with the
    /// process that ran it, whether or not the history says it finished.
    func commitReplay(tabID: UUID) {
        discardReplayAndClear(tabID: tabID)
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

    /// Drops the replay snapshot and clears all tracked state for `tabID`.
    func discardReplayAndClear(tabID: UUID) {
        replaySnapshots.removeValue(forKey: tabID)
        replayingTabs.remove(tabID)
        tabs.removeValue(forKey: tabID)
        publish(tabID: tabID)
    }

    /// Clears all tracked entries when the Antigravity ACP session stops or
    /// exits, releasing Stay Awake immediately.
    func connectionClosed(tabID: UUID) {
        replaySnapshots.removeValue(forKey: tabID)
        replayingTabs.remove(tabID)
        tabs.removeValue(forKey: tabID)
        tracker.replace(tabID: tabID, entries: [])
    }

    /// Removes all state for a closed/reset tab and forgets it in
    /// `BackgroundTaskTracker`.
    func forget(tabID: UUID) {
        replaySnapshots.removeValue(forKey: tabID)
        replayingTabs.remove(tabID)
        tabs.removeValue(forKey: tabID)
        tracker.forget(tabID: tabID)
    }

    // MARK: - Tool Handlers

    private func handleRunCommand(tabID: UUID, toolCallID: String?, update: JSONValue) {
        let input = Self.inputObject(from: update)
        let status = Self.taskStatus(fromToolStatus: update["status"]?.stringValue)

        var state = tabs[tabID] ?? TabState()
        var commandLine: String?
        var summary: String?
        var isDaemon = false

        if let toolCallID, case .runCommand(let prevCmd, let prevSummary, let prevDaemon)? = state.pendingCalls[toolCallID]?.kind {
            commandLine = prevCmd
            summary = prevSummary
            isDaemon = prevDaemon
        }

        if let nextCmd = Self.stringArg(input["CommandLine"])
            ?? Self.stringArg(input["command"])
            ?? Self.stringArg(input["cmd"]) {
            commandLine = nextCmd
        }
        if let nextSummary = Self.stringArg(input["toolSummary"])
            ?? Self.stringArg(input["description"]) {
            summary = nextSummary
        }
        if let nextDaemon = Self.boolArg(input["IsDaemon"])
            ?? Self.boolArg(input["isDaemon"])
            ?? Self.boolArg(input["is_daemon"]) {
            isDaemon = nextDaemon
        }

        if let toolCallID {
            state.pendingCalls[toolCallID] = PendingCall(
                kind: .runCommand(commandLine: commandLine, summary: summary, isDaemon: isDaemon)
            )
        }

        if status == .error || status == .interrupted {
            tabs[tabID] = state
            return
        }

        let outputText = Self.outputText(from: update)
        guard let outputText,
              let backgrounded = Self.parseBackgroundedCommand(from: outputText)
        else {
            tabs[tabID] = state
            return
        }

        let existing = state.entries[backgrounded.taskID]
        let description = summary ?? commandLine.map(Self.firstLine(of:)) ?? existing?.description
        let entry = BackgroundTaskTracker.Entry(
            id: backgrounded.taskID,
            kind: .backgroundCommand,
            description: description,
            startedAt: existing?.startedAt ?? now(),
            expiresAt: nil,
            outputPath: backgrounded.logPath ?? existing?.outputPath,
            derivesOutputPath: false
        )
        state.entries[backgrounded.taskID] = entry
        tabs[tabID] = state
        publish(tabID: tabID)
    }

    private func handleSchedule(tabID: UUID, toolCallID: String?, update: JSONValue) {
        let input = Self.inputObject(from: update)
        let status = Self.taskStatus(fromToolStatus: update["status"]?.stringValue)

        var state = tabs[tabID] ?? TabState()
        var durationSeconds: Int?
        var cronExpression: String?
        var prompt: String?
        var maxIterations: Int?
        var isDaemon = false

        if let toolCallID,
           case .schedule(let prevDuration, let prevCron, let prevPrompt, let prevMax, let prevDaemon)? = state.pendingCalls[toolCallID]?.kind {
            durationSeconds = prevDuration
            cronExpression = prevCron
            prompt = prevPrompt
            maxIterations = prevMax
            isDaemon = prevDaemon
        }

        if let nextDuration = Self.intArg(input["DurationSeconds"])
            ?? Self.intArg(input["durationSeconds"])
            ?? Self.intArg(input["duration_seconds"]) {
            durationSeconds = nextDuration
        }
        if let nextCron = Self.stringArg(input["CronExpression"])
            ?? Self.stringArg(input["cronExpression"])
            ?? Self.stringArg(input["cron_expression"]) {
            cronExpression = nextCron
        }
        if let nextPrompt = Self.stringArg(input["Prompt"])
            ?? Self.stringArg(input["prompt"]) {
            prompt = nextPrompt
        }
        if let nextMax = Self.intArg(input["MaxIterations"])
            ?? Self.intArg(input["maxIterations"])
            ?? Self.intArg(input["max_iterations"]) {
            maxIterations = nextMax
        }
        if let nextDaemon = Self.boolArg(input["IsDaemon"])
            ?? Self.boolArg(input["isDaemon"])
            ?? Self.boolArg(input["is_daemon"]) {
            isDaemon = nextDaemon
        }

        if let toolCallID {
            state.pendingCalls[toolCallID] = PendingCall(
                kind: .schedule(
                    durationSeconds: durationSeconds,
                    cronExpression: cronExpression,
                    prompt: prompt,
                    maxIterations: maxIterations,
                    isDaemon: isDaemon
                )
            )
        }

        guard status == .done else {
            tabs[tabID] = state
            return
        }

        let explicitTaskID = Self.extractScheduleTaskID(from: update)
        guard let taskID = explicitTaskID ?? toolCallID else {
            tabs[tabID] = state
            return
        }

        let existing = state.entries[taskID]
        let startedAt = existing?.startedAt ?? now()
        let expiresAt: Date? = if let durationSeconds {
            startedAt.addingTimeInterval(TimeInterval(durationSeconds))
        } else {
            nil
        }
        let description = prompt.flatMap(Self.firstLine(of:)) ?? cronExpression ?? "Scheduled timer"
        state.entries[taskID] = BackgroundTaskTracker.Entry(
            id: taskID,
            kind: .monitor,
            description: description,
            startedAt: startedAt,
            expiresAt: expiresAt,
            outputPath: nil,
            derivesOutputPath: false
        )
        tabs[tabID] = state
        publish(tabID: tabID)
    }

    private func handleManageTask(tabID: UUID, toolCallID: String?, update: JSONValue) {
        let input = Self.inputObject(from: update)
        let status = Self.taskStatus(fromToolStatus: update["status"]?.stringValue)

        var state = tabs[tabID] ?? TabState()
        var action: String?
        var taskID: String?

        if let toolCallID, case .manageTask(let prevAction, let prevTaskID)? = state.pendingCalls[toolCallID]?.kind {
            action = prevAction
            taskID = prevTaskID
        }
        if let nextAction = (Self.stringArg(input["Action"]) ?? Self.stringArg(input["action"]))?.lowercased() {
            action = nextAction
        }
        if let nextTaskID = Self.stringArg(input["TaskId"])
            ?? Self.stringArg(input["taskId"])
            ?? Self.stringArg(input["task_id"]) {
            taskID = nextTaskID
        }
        if let toolCallID {
            state.pendingCalls[toolCallID] = PendingCall(
                kind: .manageTask(action: action, taskID: taskID)
            )
        }

        guard let action else {
            tabs[tabID] = state
            return
        }

        let outputText = Self.outputText(from: update)
        var changed = false

        switch action {
        case "kill":
            if status == .done, let targetID = taskID ?? Self.extractScheduleTaskID(from: update) {
                changed = state.entries.removeValue(forKey: targetID) != nil
            }

        case "status":
            let targetID = taskID ?? Self.extractScheduleTaskID(from: update)
            if let targetID, state.entries[targetID] != nil {
                if status == .done, Self.statusOutputIndicatesTerminal(update: update, text: outputText) {
                    changed = state.entries.removeValue(forKey: targetID) != nil
                } else if status == .error, let outputText, Self.textIndicatesNotFound(outputText) {
                    changed = state.entries.removeValue(forKey: targetID) != nil
                }
            }

        case "list":
            if status == .done, !state.entries.isEmpty {
                switch Self.parseListResult(update: update, text: outputText) {
                case .empty:
                    state.entries.removeAll()
                    changed = true
                case .runningIDs(let runningIDs):
                    let before = state.entries.count
                    state.entries = state.entries.filter { runningIDs.contains($0.key) }
                    changed = state.entries.count != before
                case .unparseable:
                    break
                }
            }

        default:
            break
        }

        tabs[tabID] = state
        if changed {
            publish(tabID: tabID)
        }
    }

    // MARK: - Publishing

    private func publish(tabID: UUID) {
        guard !replayingTabs.contains(tabID) else { return }
        let entries = (tabs[tabID]?.entries.values ?? [:].values).sorted {
            $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt
        }
        tracker.replace(tabID: tabID, entries: entries)
    }

    // MARK: - Parsing Helpers

    /// Extracts plain text from an ACP `content` / `rawOutput` `JSONValue`.
    nonisolated static func extractText(from value: JSONValue?) -> String {
        guard let value, value != .null else { return "" }
        switch value {
        case .string(let text):
            return text
        case .array(let array):
            return array.map { extractText(from: $0) }.filter { !$0.isEmpty }.joined(separator: "\n")
        case .object(let fields):
            if let inner = fields["content"] {
                let text = extractText(from: inner)
                if !text.isEmpty { return text }
            }
            if let text = fields["text"]?.stringValue {
                return text
            }
            if let resourceText = fields["resource"]?["text"]?.stringValue {
                return resourceText
            }
            if let output = fields["output"]?.stringValue {
                return output
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(value) else { return "" }
            return String(decoding: data, as: UTF8.self)
        case .number, .bool, .null:
            return ""
        }
    }

    private nonisolated static func outputText(from update: JSONValue) -> String? {
        var parts: [String] = []
        if let rawOutput = update["rawOutput"], rawOutput != .null {
            let extracted = extractText(from: rawOutput)
            if let text = extracted.trimmedNonEmpty {
                parts.append(text)
            }
        }
        if let content = update["content"], content != .null {
            let extracted = extractText(from: content)
            if let text = extracted.trimmedNonEmpty, !parts.contains(text) {
                parts.append(text)
            }
        }
        let joined = parts.joined(separator: "\n")
        return joined.trimmedNonEmpty
    }

    private nonisolated static func inputObject(from update: JSONValue) -> [String: JSONValue] {
        update["rawInput"]?.objectValue ?? update["args"]?.objectValue ?? [:]
    }

    private nonisolated static func stringArg(_ value: JSONValue?) -> String? {
        value?.stringValue.map(AntigravityTranscriptParser.unquoteJSONString)?.trimmedNonEmpty
    }

    private nonisolated static func intArg(_ value: JSONValue?) -> Int? {
        if let int = value?.intValue { return int }
        if let text = stringArg(value), let parsed = Int(text) { return parsed }
        return nil
    }

    private nonisolated static func boolArg(_ value: JSONValue?) -> Bool? {
        if let bool = value?.boolValue { return bool }
        switch stringArg(value)?.lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    private nonisolated static func firstLine(of text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? text
    }

    private nonisolated static func isSubagentOrWorkflowTool(rawName: String?, title: String?) -> Bool {
        switch rawName {
        case "invoke_subagent", "run_workflow", "send_message", "manage_subagents":
            return true
        default:
            break
        }
        guard let title else { return false }
        return title.contains("invoke_subagent")
            || title.hasPrefix("subagent:")
            || title.contains("run_workflow")
            || title.hasPrefix("workflow:")
            || title.contains("send_message")
            || title.contains("manage_subagents")
    }

    private nonisolated static func taskStatus(fromToolStatus raw: String?) -> TaskStatus? {
        switch raw?.lowercased() {
        case "pending", "in_progress", "running": .working
        case "completed", "done", "success", "succeeded": .done
        case "failed", "error": .error
        case "cancelled", "canceled", "interrupted": .interrupted
        default: nil
        }
    }

    // MARK: - Backgrounded Command Output Parsing

    private nonisolated static let backgroundCommandIDRegex = try! NSRegularExpression(
        pattern: #"(?i)background\s+task\s+with\s+(?:task\s+)?id\s*[:=]?\s*["'`]?([^\s"'`,;)\]]+)"#
    )

    private nonisolated static let taskLogsRegex = try! NSRegularExpression(
        pattern: #"(?i)task\s+logs\s+are\s+available\s+at\s*:\s*(\S+)"#
    )

    nonisolated static func parseBackgroundedCommand(from text: String) -> (taskID: String, logPath: String?)? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = backgroundCommandIDRegex.firstMatch(in: text, range: range),
              let idRange = Range(match.range(at: 1), in: text)
        else { return nil }

        let taskID = stripTrailingPunctuation(String(text[idRange]))
        guard !taskID.isEmpty else { return nil }

        var logPath: String?
        if let logMatch = taskLogsRegex.firstMatch(in: text, range: range),
           let rawLogRange = Range(logMatch.range(at: 1), in: text) {
            let candidate = stripTrailingPunctuation(String(text[rawLogRange]))
            logPath = AntigravityTranscriptParser.localPath(fromURIOrPath: candidate)
        }
        return (taskID: taskID, logPath: logPath)
    }

    // MARK: - Schedule Task ID Parsing

    private nonisolated static let labeledTaskIDRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:task[_\s]?id|taskid|timer[_\s]?id|schedule[_\s]?id)\s*(?:[:=]|\bis\b)?\s*["'`]?([^\s"'`,;)\]}]+)"#
    )

    private nonisolated static func extractScheduleTaskID(from update: JSONValue) -> String? {
        for source in [update["rawOutput"], update["content"]] {
            guard let source, source != .null else { continue }
            if let structured = extractTaskIDFromJSON(source) {
                return structured
            }
        }
        guard let text = outputText(from: update) else { return nil }
        for candidate in AntigravityTranscriptParser.jsonObjectSubstrings(in: text) {
            if let data = candidate.data(using: .utf8),
               let json = try? JSONDecoder().decode(JSONValue.self, from: data),
               let id = extractTaskIDFromJSON(json) {
                return id
            }
        }
        let range = NSRange(text.startIndex..., in: text)
        if let match = labeledTaskIDRegex.firstMatch(in: text, range: range),
           let idRange = Range(match.range(at: 1), in: text) {
            let id = stripTrailingPunctuation(String(text[idRange]))
            if !id.isEmpty { return id }
        }
        return nil
    }

    private nonisolated static func extractTaskIDFromJSON(_ value: JSONValue) -> String? {
        switch value {
        case .object(let fields):
            for key in ["taskId", "task_id", "TaskId"] {
                if let id = stringArg(fields[key]) { return id }
            }
            for key in fields.keys.sorted() {
                if let child = fields[key], let id = extractTaskIDFromJSON(child) {
                    return id
                }
            }
            return nil
        case .array(let items):
            for item in items {
                if let id = extractTaskIDFromJSON(item) { return id }
            }
            return nil
        case .string, .number, .bool, .null:
            return nil
        }
    }

    // MARK: - manage_task Output Parsing

    private nonisolated static let terminalStatusValues: Set<String> = [
        "exited", "finished", "completed", "done", "failed", "error",
        "killed", "stopped", "cancelled", "canceled", "terminated",
        "expired", "fired", "not_found", "not found",
    ]

    private nonisolated static let runningStatusValues: Set<String> = [
        "running", "active", "in_progress", "in-progress", "in progress", "pending", "alive", "scheduled",
    ]

    private nonisolated static let statusFieldLineRegex = try! NSRegularExpression(
        pattern: #"(?im)^\s*(?:status|state)\s*[:=]\s*([a-z]+(?:[_\- ][a-z]+)?)(?:\s*[\(\[,\-–—:].*|\s*)$"#
    )

    private nonisolated static let terminalPhraseRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:exited\s+with\s+(?:code|status)|not\s+found|no\s+such\s+task|does\s+not\s+exist|has\s+(?:exited|finished|completed|failed|been\s+killed|stopped|ended|expired)|was\s+(?:killed|cancelled|canceled|stopped|terminated)|already\s+(?:exited|finished|completed|killed|stopped|ended)|task\b[^\n.]*\b(?:exited|finished|completed|failed|killed|stopped|cancelled|canceled|terminated|not\s+found))\b"#
    )

    private nonisolated static let runningPhraseRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:is\s+(?:still\s+|currently\s+)?(?:running|active|scheduled|pending|in[_\s-]progress)|still\s+running|currently\s+running|(?:status|state)\s*[:=]\s*(?:running|active|in[_\s-]progress|pending|alive|scheduled))\b"#
    )

    private nonisolated static func statusOutputIndicatesTerminal(update: JSONValue, text: String?) -> Bool {
        for source in [update["rawOutput"], update["content"]] {
            guard let source, source != .null else { continue }
            if let structured = structuredStatusTerminalDecision(in: source) {
                return structured
            }
        }
        guard let text = text?.trimmedNonEmpty else { return false }
        for candidate in AntigravityTranscriptParser.jsonObjectSubstrings(in: text) {
            if let data = candidate.data(using: .utf8),
               let json = try? JSONDecoder().decode(JSONValue.self, from: data),
               let structured = structuredStatusTerminalDecision(in: json) {
                return structured
            }
        }

        let range = NSRange(text.startIndex..., in: text)
        if let match = statusFieldLineRegex.firstMatch(in: text, range: range),
           let valueRange = Range(match.range(at: 1), in: text) {
            let statusValue = text[valueRange].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if runningStatusValues.contains(statusValue) { return false }
            if terminalStatusValues.contains(statusValue) { return true }
        }

        if runningPhraseRegex.firstMatch(in: text, range: range) != nil {
            return false
        }

        if terminalPhraseRegex.firstMatch(in: text, range: range) != nil {
            return true
        }

        // Concise single-line status replies such as "exited" or "completed".
        let lowered = text.lowercased()
        if !lowered.contains("\n"), terminalStatusValues.contains(lowered) {
            return true
        }
        return false
    }

    private nonisolated static func structuredStatusTerminalDecision(in value: JSONValue) -> Bool? {
        switch value {
        case .object(let fields):
            for key in ["status", "state"] {
                if let raw = stringArg(fields[key])?.lowercased() {
                    if runningStatusValues.contains(raw) { return false }
                    if terminalStatusValues.contains(raw) { return true }
                }
            }
            for key in fields.keys.sorted() {
                if let child = fields[key], let decision = structuredStatusTerminalDecision(in: child) {
                    return decision
                }
            }
            return nil
        case .array(let items):
            for item in items {
                if let decision = structuredStatusTerminalDecision(in: item) { return decision }
            }
            return nil
        case .string, .number, .bool, .null:
            return nil
        }
    }

    private nonisolated static func textIndicatesNotFound(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("not found")
            || lowered.contains("no such task")
            || lowered.contains("does not exist")
    }

    private enum ListParseResult {
        case empty
        case runningIDs(Set<String>)
        case unparseable
    }

    private nonisolated static let emptyListRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:no\s+running\s+tasks?|no\s+active(?:\s+background)?\s+tasks?|no\s+background\s+tasks?|no\s+tasks?\s+running|0\s+running\s+tasks?)\b"#
    )

    private nonisolated static func parseListResult(update: JSONValue, text: String?) -> ListParseResult {
        for source in [update["rawOutput"], update["content"]] {
            guard let source, source != .null else { continue }
            if let parsed = parseStructuredTaskList(from: source) {
                return parsed
            }
        }

        guard let text = text?.trimmedNonEmpty else { return .unparseable }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "[]" || trimmed == "{}" || trimmed.lowercased() == "none" {
            return .empty
        }

        if let data = trimmed.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
           let parsed = parseStructuredTaskList(from: decoded) {
            return parsed
        }

        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if emptyListRegex.firstMatch(in: trimmed, range: range) != nil,
           labeledTaskIDRegex.firstMatch(in: trimmed, range: range) == nil {
            return .empty
        }

        // Plain-text structured list: require every non-header line to declare
        // an explicit `TaskId:` / `task id:` field so freeform prose is
        // never mistaken for an authoritative list.
        let lines = trimmed
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return .unparseable }

        var ids: Set<String> = []
        var sawStructuredLine = false
        for line in lines {
            let lowered = line.lowercased()
            if lowered.hasSuffix(":"), !lowered.contains("id:") {
                continue // Header line such as "Running tasks:"
            }
            let lineRange = NSRange(line.startIndex..., in: line)
            guard let idMatch = labeledTaskIDRegex.firstMatch(in: line, range: lineRange),
                  let idRange = Range(idMatch.range(at: 1), in: line)
            else {
                return .unparseable
            }
            let id = stripTrailingPunctuation(String(line[idRange]))
            guard !id.isEmpty else { return .unparseable }
            sawStructuredLine = true
            let isTerminalLine = terminalStatusValues.contains { lowered.contains("status: \($0)") || lowered.contains("(\($0))") }
            if !isTerminalLine {
                ids.insert(id)
            }
        }
        guard sawStructuredLine else { return .unparseable }
        return ids.isEmpty ? .empty : .runningIDs(ids)
    }

    private nonisolated static func parseStructuredTaskList(from value: JSONValue) -> ListParseResult? {
        switch value {
        case .array(let items):
            // Ignore ACP content block arrays (`[{"type": "text", "text": "..."}]`).
            if items.contains(where: { $0["type"]?.stringValue == "text" && $0["text"] != nil }) {
                return nil
            }
            return parseTaskArray(items)
        case .object(let fields):
            for key in ["tasks", "runningTasks", "running_tasks", "running"] {
                if let array = fields[key]?.arrayValue {
                    return parseTaskArray(array)
                }
            }
            return nil
        case .string, .number, .bool, .null:
            return nil
        }
    }

    private nonisolated static func parseTaskArray(_ items: [JSONValue]) -> ListParseResult? {
        if items.isEmpty { return .empty }
        var ids: Set<String> = []
        for item in items {
            switch item {
            case .string(let raw):
                guard let id = raw.trimmedNonEmpty else { return nil }
                ids.insert(id)
            case .object(let fields):
                guard let id = stringArg(fields["taskId"])
                    ?? stringArg(fields["task_id"])
                    ?? stringArg(fields["TaskId"])
                    ?? stringArg(fields["id"])
                else { return nil }
                if let status = (stringArg(fields["status"]) ?? stringArg(fields["state"]))?.lowercased(),
                   terminalStatusValues.contains(status) {
                    continue
                }
                ids.insert(id)
            default:
                return nil
            }
        }
        return ids.isEmpty ? .empty : .runningIDs(ids)
    }

    // MARK: - Completion Notification Parsing

    private nonisolated static let notificationRetirementRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:(?:background\s+)?task(?:\s+id\s*:?)?|timer(?:\s+id\s*:?)?|schedule(?:\s+id\s*:?)?|cron(?:\s+id\s*:?)?)\s+["'`]?([A-Za-z0-9._:/-]+)["'`]?\s+(?:has\s+(?:been\s+)?|was\s+)?(?:finished|completed|exited|cancelled|canceled|killed|stopped|failed|fired|expired|ended|terminated)\b"#
    )

    nonisolated static func retiredTaskIDs(inMessageText text: String) -> [String] {
        retiredTaskMatches(inMessageText: text).map(\.id)
    }

    private nonisolated static func retiredTaskMatches(inMessageText text: String) -> [(id: String, endIndex: String.Index)] {
        let range = NSRange(text.startIndex..., in: text)
        var matches: [(id: String, endIndex: String.Index)] = []
        for match in notificationRetirementRegex.matches(in: text, range: range) {
            guard let idRange = Range(match.range(at: 1), in: text),
                  let fullRange = Range(match.range, in: text)
            else { continue }
            let id = stripTrailingPunctuation(String(text[idRange]))
            if !id.isEmpty {
                matches.append((id: id, endIndex: fullRange.upperBound))
            }
        }
        return matches
    }

    private nonisolated static func stripTrailingPunctuation(_ raw: String) -> String {
        var result = raw
        while let last = result.last, ".,;)]\"'".contains(last) {
            result.removeLast()
        }
        return result
    }
}
