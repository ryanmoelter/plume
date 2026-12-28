#if DEBUG
import Foundation

/// Pure, stateful, deterministic ACP v1 JSON-RPC 2.0 server engine for Debug builds and unit tests.
///
/// Holds protocol and session state as a value type with deterministic counter-based IDs
/// (`sess_fake_N`, `call_fake_N`, `req_fake_N`) and strict validation. Transport framing and
/// optional pacing live in `FakeACPBackend`.
nonisolated struct FakeACPServer: Sendable {
    struct RecordedTurn: Equatable, Sendable {
        let userText: String
        let assistantText: String
    }

    struct SeededSession: Equatable, Sendable {
        let id: String
        let cwd: String
        let title: String?
        let updatedAt: Date?
        let model: String
        let mode: String
        let thoughtLevel: String
        let additionalDirectories: [String]
        let history: [RecordedTurn]

        init(
            id: String,
            cwd: String = "/tmp/fake-project",
            title: String? = nil,
            updatedAt: Date? = nil,
            model: String = "gemini-4-neon",
            mode: String = "default",
            thoughtLevel: String = "medium",
            additionalDirectories: [String] = [],
            history: [RecordedTurn] = []
        ) {
            self.id = id
            self.cwd = cwd
            self.title = title
            self.updatedAt = updatedAt
            self.model = model
            self.mode = mode
            self.thoughtLevel = thoughtLevel
            self.additionalDirectories = additionalDirectories
            self.history = history
        }
    }

    struct SessionState: Equatable, Sendable {
        let id: String
        let cwd: String
        let systemPromptAppend: String?
        var title: String?
        var updatedAt: Date
        var additionalDirectories: [String]
        var currentModel: String
        var currentMode: String
        var currentThoughtLevel: String
        var turnCount: Int
        var contextUsedTokens: Int
        var totalCostUSD: Double
        var history: [RecordedTurn]
    }

    struct PendingPermissionState: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case command(String)
            case planApproval
        }

        let requestID: ACPRPC.RequestID
        let toolCallID: String
        let kind: Kind
        let allowedOptionIDs: Set<String>
    }

    struct PendingElicitationState: Equatable, Sendable {
        let requestID: ACPRPC.RequestID
        let toolCallID: String
    }

    struct ActiveTurn: Equatable, Sendable {
        let sessionID: String
        let promptRequestID: ACPRPC.RequestID
        let userPromptText: String
        var pendingPermission: PendingPermissionState?
        var pendingElicitation: PendingElicitationState?
        var queuedFrames: [String]
        var completesWhenQueueDrains: Bool
        var commitsHistoryOnCompletion: Bool
        var recordedAssistantReply: String
    }

    private struct CatalogEntry: Sendable {
        let value: String
        let name: String
    }

    private static let modelCatalog: [CatalogEntry] = [
        CatalogEntry(value: "gemini-4-neon", name: "Gemini Neon"),
        CatalogEntry(value: "gemini-4-carbon", name: "Gemini Carbon"),
        CatalogEntry(value: "gemini-helium", name: "Gemini Helium"),
        CatalogEntry(value: "gemini-4-hydrogen", name: "Gemini Hydrogen")
    ]

    private static let modeCatalog: [CatalogEntry] = [
        CatalogEntry(value: "default", name: "Default"),
        CatalogEntry(value: "accept-edits", name: "Accept Edits"),
        CatalogEntry(value: "auto", name: "Auto"),
        CatalogEntry(value: "plan", name: "Plan")
    ]

    private var offeredModes: [CatalogEntry] {
        Self.modeCatalog.filter { !knobs.omittedModeIDs.contains($0.value) }
    }

    private static let thoughtLevelCatalog: [CatalogEntry] = [
        CatalogEntry(value: "low", name: "Low"),
        CatalogEntry(value: "medium", name: "Medium"),
        CatalogEntry(value: "high", name: "High"),
        CatalogEntry(value: "xhigh", name: "X-High")
    ]

    private static let contextWindowSize = 1_000_000
    /// Fixed epoch (`2026-01-01T00:00:00Z`) for deterministic session timestamps.
    static let deterministicEpoch = Date(timeIntervalSince1970: 1_767_225_600)

    let knobs: FakeACPKnobs
    /// When `true`, turn frames are queued inside `activeTurn` so a transport can
    /// deliver them one at a time via `nextStreamedLine()` and handle mid-stream
    /// `session/cancel` deterministically.
    let streamsStepByStep: Bool
    /// Optional page size for `session/list` pagination tests (`nil` returns all).
    let listPageSize: Int?

    private(set) var isInitialized = false
    private(set) var clientInfo: JSONValue?
    private(set) var sessions: [String: SessionState] = [:]
    private(set) var activeTurn: ActiveTurn?

    private(set) var sessionCounter = 0
    private(set) var timestampCounter = 0
    private var toolCallCounter = 0
    private var requestCounter = 0

    var hasQueuedStreamFrames: Bool {
        !(activeTurn?.queuedFrames.isEmpty ?? true)
    }

    init(
        scenario: FakeACPScenario = .default,
        knobs: FakeACPKnobs? = nil,
        streamsStepByStep: Bool = false,
        seededSessions: [SeededSession] = [],
        listPageSize: Int? = nil
    ) {
        self.knobs = knobs ?? FakeACPKnobs(scenario: scenario)
        self.streamsStepByStep = streamsStepByStep
        self.listPageSize = listPageSize
        var initialTick = 0
        for seeded in seededSessions {
            let timestamp: Date
            if let provided = seeded.updatedAt {
                timestamp = provided
            } else {
                initialTick += 1
                timestamp = Self.timestamp(forTick: initialTick)
            }
            let derivedTitle = seeded.title ?? seeded.history.first.flatMap { Self.titleFromPrompt($0.userText) }
            sessions[seeded.id] = SessionState(
                id: seeded.id,
                cwd: seeded.cwd,
                systemPromptAppend: nil,
                title: derivedTitle,
                updatedAt: timestamp,
                additionalDirectories: seeded.additionalDirectories,
                currentModel: seeded.model,
                currentMode: seeded.mode,
                currentThoughtLevel: seeded.thoughtLevel,
                turnCount: seeded.history.count,
                contextUsedTokens: seeded.history.count * 4_200,
                totalCostUSD: Double(seeded.history.count) * 0.012,
                history: seeded.history
            )
        }
        self.timestampCounter = initialTick
    }

    /// Processes one inbound JSON-RPC 2.0 line and returns zero or more outbound
    /// JSON-RPC 2.0 lines synchronously.
    mutating func handle(line: String) -> [String] {
        guard let incoming = ACPRPC.decode(line: line) else {
            return []
        }
        switch incoming {
        case .serverRequest(let id, let method, let params):
            return handleRequest(id: id, method: method, params: params)
        case .notification(let method, let params):
            return handleNotification(method: method, params: params)
        case .response(let id, let result):
            return handlePermissionReply(id: id, result: result, failed: false)
        case .failure(let id, _):
            return handlePermissionReply(id: id, result: .null, failed: true)
        }
    }

    /// Restores persisted sessions and counters from a shared debug store so
    /// `session/list`, `session/load`, and `session/resume` survive reconnects.
    mutating func restorePersistedSessions(
        _ persisted: [String: SessionState],
        sessionCounter: Int,
        timestampCounter: Int = 0
    ) {
        sessions = persisted
        self.sessionCounter = max(self.sessionCounter, sessionCounter)
        self.timestampCounter = max(self.timestampCounter, timestampCounter)
    }

    /// Pops the next queued streaming frame when `streamsStepByStep` is enabled.
    mutating func nextStreamedLine() -> String? {
        guard var turn = activeTurn, !turn.queuedFrames.isEmpty else { return nil }
        let frame = turn.queuedFrames.removeFirst()
        if turn.queuedFrames.isEmpty && turn.completesWhenQueueDrains {
            if turn.commitsHistoryOnCompletion {
                commitHistoryIfNeeded(for: turn)
            }
            activeTurn = nil
        } else {
            activeTurn = turn
        }
        return frame
    }

    // MARK: - Requests

    private mutating func handleRequest(
        id: ACPRPC.RequestID,
        method: String,
        params: JSONValue
    ) -> [String] {
        if method == "initialize" {
            return handleInitialize(id: id, params: params)
        }

        guard isInitialized else {
            return [encodeError(id: id, code: -32002, message: "Not initialized")]
        }

        if knobs.failingMethods.contains(method) {
            return [encodeError(id: id, code: knobs.failureCode, message: "Simulated ACP failure for \(method)")]
        }

        switch method {
        case "session/new":
            return handleSessionNew(id: id, params: params)
        case "session/list":
            return handleSessionList(id: id, params: params)
        case "session/load":
            return handleSessionLoad(id: id, params: params)
        case "session/resume":
            return handleSessionResume(id: id, params: params)
        case "session/prompt":
            return handleSessionPrompt(id: id, params: params)
        case "session/set_config_option":
            return handleSetConfigOption(id: id, params: params)
        case "session/set_mode":
            return handleSetMode(id: id, params: params)
        case "session/set_model":
            return handleSetModel(id: id, params: params)
        default:
            return [encodeError(id: id, code: -32601, message: "Method not found: \(method)")]
        }
    }

    private mutating func handleInitialize(id: ACPRPC.RequestID, params: JSONValue) -> [String] {
        if let unknown = knobs.unknownScenarioName {
            return [encodeError(
                id: id,
                code: -32602,
                message: "Unknown PLUME_ACP_FAKE scenario '\(unknown)'. Valid scenarios: \(FakeACPScenario.validNamesList)."
            )]
        }
        if knobs.failingMethods.contains("initialize") {
            return [encodeError(id: id, code: knobs.failureCode, message: "Simulated ACP failure for initialize")]
        }

        isInitialized = true
        clientInfo = params["clientInfo"]

        let result: JSONValue = .object([
            "protocolVersion": .number(Double(ACPRPC.protocolVersion)),
            "agentCapabilities": .object([
                "loadSession": .bool(true),
                "sessionCapabilities": .object([
                    "list": .object([:]),
                    "resume": .object([:]),
                    "additionalDirectories": .object([:])
                ]),
                "promptCapabilities": .object([
                    "image": .bool(true),
                    "audio": .bool(false),
                    "embeddedContext": .bool(true)
                ])
            ]),
            "agentInfo": .object([
                "name": .string("antigravity-fake"),
                "title": .string("Antigravity (Fake)"),
                "version": .string("0.0.0-fake")
            ])
        ])
        return [encodeResponse(id: id, result: result)]
    }

    private mutating func handleSessionNew(id: ACPRPC.RequestID, params: JSONValue) -> [String] {
        let sessionID = nextSessionID()
        let cwd = params["cwd"]?.stringValue ?? ""
        let systemPromptAppend = params["_meta"]?["antigravity"]?["systemPrompt"]?["append"]?.stringValue
        let additionalDirectories = (params["additionalDirectories"]?.arrayValue ?? []).compactMap(\.stringValue)

        let state = SessionState(
            id: sessionID,
            cwd: cwd,
            systemPromptAppend: systemPromptAppend,
            title: nil,
            updatedAt: nextTimestamp(),
            additionalDirectories: additionalDirectories,
            currentModel: "gemini-4-neon",
            currentMode: "default",
            currentThoughtLevel: knobs.newSessionThoughtLevel,
            turnCount: 0,
            contextUsedTokens: 0,
            totalCostUSD: 0,
            history: []
        )
        sessions[sessionID] = state

        return [encodeResponse(id: id, result: .object([
            "sessionId": .string(sessionID),
            "configOptions": configOptionsJSON(for: state)
        ]))]
    }

    private func handleSessionList(id: ACPRPC.RequestID, params: JSONValue) -> [String] {
        let rawCwd = params["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterCwd = (rawCwd?.isEmpty == false) ? rawCwd.map(Self.standardizedPath) : nil

        let matching = sessions.values
            .filter { state in
                guard let filterCwd else { return true }
                return Self.standardizedPath(state.cwd) == filterCwd
            }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.id < rhs.id
            }

        let slice: ArraySlice<SessionState>
        let nextCursor: String?
        if let pageSize = listPageSize, pageSize > 0 {
            let startIndex: Int
            if let cursor = params["cursor"]?.stringValue {
                guard let parsed = Int(cursor), parsed >= 0 else {
                    return [encodeError(id: id, code: -32602, message: "Invalid cursor")]
                }
                startIndex = parsed
            } else {
                startIndex = 0
            }
            if startIndex >= matching.count {
                slice = []
                nextCursor = nil
            } else {
                let endIndex = min(startIndex + pageSize, matching.count)
                slice = matching[startIndex..<endIndex]
                nextCursor = endIndex < matching.count ? "\(endIndex)" : nil
            }
        } else {
            slice = matching[...]
            nextCursor = nil
        }

        let items: [JSONValue] = slice.map { state in
            var fields: [String: JSONValue] = [
                "sessionId": .string(state.id),
                "cwd": .string(state.cwd),
                "updatedAt": .string(Self.formatISO8601(state.updatedAt))
            ]
            if let title = state.title, !title.isEmpty {
                fields["title"] = .string(title)
            }
            return .object(fields)
        }

        var result: [String: JSONValue] = [
            "sessions": .array(items)
        ]
        if let nextCursor {
            result["nextCursor"] = .string(nextCursor)
        }
        return [encodeResponse(id: id, result: .object(result))]
    }

    private mutating func handleSessionLoad(id: ACPRPC.RequestID, params: JSONValue) -> [String] {
        guard let sessionID = params["sessionId"]?.stringValue,
              var state = sessions[sessionID]
        else {
            return [encodeError(id: id, code: -32602, message: "Unknown session")]
        }
        state.additionalDirectories = (params["additionalDirectories"]?.arrayValue ?? []).compactMap(\.stringValue)
        sessions[sessionID] = state

        var lines: [String] = []
        for turn in state.history {
            if !turn.userText.isEmpty {
                lines.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
                    "sessionUpdate": .string("user_message_chunk"),
                    "content": .object([
                        "type": .string("text"),
                        "text": .string(turn.userText)
                    ])
                ])))
            }
            if !turn.assistantText.isEmpty {
                lines.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
                    "sessionUpdate": .string("agent_message_chunk"),
                    "content": .object([
                        "type": .string("text"),
                        "text": .string(turn.assistantText)
                    ])
                ])))
            }
        }

        lines.append(encodeResponse(id: id, result: .object([
            "sessionId": .string(sessionID),
            "configOptions": configOptionsJSON(for: state)
        ])))
        return lines
    }

    private mutating func handleSessionResume(id: ACPRPC.RequestID, params: JSONValue) -> [String] {
        guard let sessionID = params["sessionId"]?.stringValue,
              var state = sessions[sessionID]
        else {
            return [encodeError(id: id, code: -32602, message: "Unknown session")]
        }
        state.additionalDirectories = (params["additionalDirectories"]?.arrayValue ?? []).compactMap(\.stringValue)
        sessions[sessionID] = state

        return [encodeResponse(id: id, result: .object([
            "sessionId": .string(sessionID),
            "configOptions": configOptionsJSON(for: state)
        ]))]
    }

    private mutating func handleSetConfigOption(id: ACPRPC.RequestID, params: JSONValue) -> [String] {
        guard let sessionID = params["sessionId"]?.stringValue,
              var state = sessions[sessionID]
        else {
            return [encodeError(id: id, code: -32602, message: "Unknown session")]
        }

        guard let configID = params["configId"]?.stringValue,
              let value = params["value"]?.stringValue
        else {
            return [encodeError(id: id, code: -32602, message: "Invalid config option")]
        }

        switch configID {
        case "model":
            guard Self.modelCatalog.contains(where: { $0.value == value }) else {
                return [encodeError(id: id, code: -32602, message: "Invalid config option")]
            }
            state.currentModel = value
        case "mode":
            guard offeredModes.contains(where: { $0.value == value }) else {
                return [encodeError(id: id, code: -32602, message: "Invalid config option")]
            }
            state.currentMode = value
        case "thought_level":
            guard Self.thoughtLevelCatalog.contains(where: { $0.value == value }) else {
                return [encodeError(id: id, code: -32602, message: "Invalid config option")]
            }
            state.currentThoughtLevel = value
        default:
            return [encodeError(id: id, code: -32602, message: "Invalid config option")]
        }

        sessions[sessionID] = state
        return [encodeResponse(id: id, result: .object([
            "configOptions": configOptionsJSON(for: state)
        ]))]
    }

    private mutating func handleSetMode(id: ACPRPC.RequestID, params: JSONValue) -> [String] {
        guard let sessionID = params["sessionId"]?.stringValue,
              var state = sessions[sessionID]
        else {
            return [encodeError(id: id, code: -32602, message: "Unknown session")]
        }
        guard let modeID = params["modeId"]?.stringValue,
              offeredModes.contains(where: { $0.value == modeID })
        else {
            return [encodeError(id: id, code: -32602, message: "Invalid config option")]
        }
        state.currentMode = modeID
        sessions[sessionID] = state
        return [encodeResponse(id: id, result: .object([
            "configOptions": configOptionsJSON(for: state)
        ]))]
    }

    private mutating func handleSetModel(id: ACPRPC.RequestID, params: JSONValue) -> [String] {
        guard let sessionID = params["sessionId"]?.stringValue,
              var state = sessions[sessionID]
        else {
            return [encodeError(id: id, code: -32602, message: "Unknown session")]
        }
        guard let modelID = params["modelId"]?.stringValue,
              Self.modelCatalog.contains(where: { $0.value == modelID })
        else {
            return [encodeError(id: id, code: -32602, message: "Invalid config option")]
        }
        state.currentModel = modelID
        sessions[sessionID] = state
        return [encodeResponse(id: id, result: .object([
            "configOptions": configOptionsJSON(for: state)
        ]))]
    }

    private mutating func handleSessionPrompt(id: ACPRPC.RequestID, params: JSONValue) -> [String] {
        guard let sessionID = params["sessionId"]?.stringValue,
              var state = sessions[sessionID]
        else {
            return [encodeError(id: id, code: -32602, message: "Unknown session")]
        }

        guard activeTurn == nil else {
            return [encodeError(id: id, code: -32000, message: "Turn already in progress")]
        }

        if knobs.scenario == .error && knobs.failingMethods.isEmpty {
            return [encodeError(id: id, code: knobs.failureCode, message: "Simulated ACP prompt failure")]
        }

        let userText = Self.extractPromptText(from: params["prompt"])
        if state.title == nil {
            state.title = Self.titleFromPrompt(userText)
        }
        state.updatedAt = nextTimestamp()
        state.turnCount += 1
        state.contextUsedTokens += 4_200
        state.totalCostUSD += 0.012
        sessions[sessionID] = state

        switch knobs.scenario {
        case .default:
            return emitCompletedTurn(
                sessionID: sessionID,
                promptRequestID: id,
                userText: userText,
                state: state,
                built: buildDefaultTurn(sessionID: sessionID, promptRequestID: id, userText: userText, state: state)
            )

        case .toolsAndDiffs:
            return emitCompletedTurn(
                sessionID: sessionID,
                promptRequestID: id,
                userText: userText,
                state: state,
                built: buildToolsAndDiffsTurn(sessionID: sessionID, promptRequestID: id, userText: userText, state: state)
            )

        case .subagents:
            return emitCompletedTurn(
                sessionID: sessionID,
                promptRequestID: id,
                userText: userText,
                state: state,
                built: buildSubagentsTurn(sessionID: sessionID, promptRequestID: id, userText: userText, state: state)
            )

        case .slow:
            return emitCompletedTurn(
                sessionID: sessionID,
                promptRequestID: id,
                userText: userText,
                state: state,
                built: buildSlowTurn(sessionID: sessionID, promptRequestID: id, userText: userText, state: state)
            )

        case .permissions:
            return startPermissionTurn(
                sessionID: sessionID,
                promptRequestID: id,
                userText: userText
            )

        case .questions:
            return startQuestionsTurn(
                sessionID: sessionID,
                promptRequestID: id,
                userText: userText
            )

        case .planApproval:
            return startPlanApprovalTurn(
                sessionID: sessionID,
                promptRequestID: id,
                userText: userText
            )

        case .error:
            // Reachable only when `failingMethods` named another method (e.g. `session/set_config_option`)
            // while scenario was set to `.error`; complete with the default turn so other flows work.
            return emitCompletedTurn(
                sessionID: sessionID,
                promptRequestID: id,
                userText: userText,
                state: state,
                built: buildDefaultTurn(sessionID: sessionID, promptRequestID: id, userText: userText, state: state)
            )
        }
    }

    // MARK: - Notifications & Permission Replies

    private mutating func handleNotification(method: String, params: JSONValue) -> [String] {
        guard isInitialized else { return [] }
        guard method == "session/cancel" else { return [] }
        guard let sessionID = params["sessionId"]?.stringValue,
              let turn = activeTurn,
              turn.sessionID == sessionID
        else { return [] }

        activeTurn = nil
        return [encodeResponse(id: turn.promptRequestID, result: .object([
            "stopReason": .string("cancelled")
        ]))]
    }

    private mutating func handlePermissionReply(
        id: ACPRPC.RequestID,
        result: JSONValue,
        failed: Bool
    ) -> [String] {
        guard var turn = activeTurn else { return [] }

        if let elicitation = turn.pendingElicitation, elicitation.requestID == id {
            return handleElicitationReply(turn: &turn, elicitation: elicitation, result: result, failed: failed)
        }

        guard let pending = turn.pendingPermission,
              pending.requestID == id
        else { return [] }

        turn.pendingPermission = nil

        let outcomeObject = result["outcome"]
        let outcomeKind = failed ? "cancelled" : (outcomeObject?["outcome"]?.stringValue ?? "cancelled")
        let selectedOptionID = outcomeObject?["optionId"]?.stringValue

        var frames: [String] = []
        let replyText: String

        if outcomeKind == "cancelled" {
            let cancelledText = switch pending.kind {
            case .command: "Permission request cancelled."
            case .planApproval: "Plan approval cancelled."
            }
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string(pending.toolCallID),
                "status": .string("failed"),
                "content": .array([
                    .object([
                        "type": .string("content"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string(cancelledText)
                        ])
                    ])
                ])
            ])))
            frames.append(encodeResponse(id: turn.promptRequestID, result: .object([
                "stopReason": .string("cancelled")
            ])))
            replyText = ""
        } else if let optionID = selectedOptionID, pending.allowedOptionIDs.contains(optionID) {
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string(pending.toolCallID),
                "status": .string("in_progress")
            ])))
            let outputText: String
            switch pending.kind {
            case .command(let command):
                outputText = "Test Suite 'ACPTests' passed (12 tests, 0 failures)."
                replyText = "Permission granted (`\(optionID)`). Ran `\(command)` and all 12 tests passed."
            case .planApproval:
                outputText = "Plan approved."
                replyText = "Plan approved (`\(optionID)`). Proceeding with implementation."
            }
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string(pending.toolCallID),
                "status": .string("completed"),
                "content": .array([
                    .object([
                        "type": .string("content"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string(outputText)
                        ])
                    ])
                ])
            ])))
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("agent_message_chunk"),
                "content": .object([
                    "type": .string("text"),
                    "text": .string(replyText)
                ])
            ])))
            if let state = sessions[turn.sessionID] {
                frames.append(encodeUsageUpdate(sessionID: turn.sessionID, state: state))
                frames.append(encodePromptEndTurn(id: turn.promptRequestID, state: state, llmCallCount: 2))
            } else {
                frames.append(encodeResponse(id: turn.promptRequestID, result: .object([
                    "stopReason": .string("end_turn")
                ])))
            }
        } else {
            let chosen = selectedOptionID ?? "reject_once"
            let deniedText: String
            switch pending.kind {
            case .command(let command):
                deniedText = "Permission denied by user (\(chosen))."
                replyText = "Understood — skipped running `\(command)` after denial (`\(chosen)`)."
            case .planApproval:
                deniedText = "Plan rejected by user (\(chosen))."
                replyText = "Plan rejected (`\(chosen)`). Waiting for updated guidance."
            }
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string(pending.toolCallID),
                "status": .string("failed"),
                "content": .array([
                    .object([
                        "type": .string("content"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string(deniedText)
                        ])
                    ])
                ])
            ])))
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("agent_message_chunk"),
                "content": .object([
                    "type": .string("text"),
                    "text": .string(replyText)
                ])
            ])))
            if let state = sessions[turn.sessionID] {
                frames.append(encodeUsageUpdate(sessionID: turn.sessionID, state: state))
                frames.append(encodePromptEndTurn(id: turn.promptRequestID, state: state, llmCallCount: 2))
            } else {
                frames.append(encodeResponse(id: turn.promptRequestID, result: .object([
                    "stopReason": .string("end_turn")
                ])))
            }
        }

        let shouldCommitHistory = outcomeKind != "cancelled"
        turn.recordedAssistantReply = replyText
        turn.completesWhenQueueDrains = true
        turn.commitsHistoryOnCompletion = shouldCommitHistory

        if streamsStepByStep {
            turn.queuedFrames.append(contentsOf: frames)
            activeTurn = turn
            return []
        }

        if shouldCommitHistory {
            commitHistoryIfNeeded(for: turn)
        }
        activeTurn = nil
        return frames
    }

    private mutating func handleElicitationReply(
        turn: inout ActiveTurn,
        elicitation: PendingElicitationState,
        result: JSONValue,
        failed: Bool
    ) -> [String] {
        turn.pendingElicitation = nil
        let action = failed ? "cancel" : (result["action"]?.stringValue ?? "cancel")

        var frames: [String] = []
        let replyText: String
        if action == "cancel" {
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string(elicitation.toolCallID),
                "status": .string("failed"),
                "content": .array([
                    .object([
                        "type": .string("content"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string("Elicitation cancelled.")
                        ])
                    ])
                ])
            ])))
            frames.append(encodeResponse(id: turn.promptRequestID, result: .object([
                "stopReason": .string("cancelled")
            ])))
            replyText = ""
        } else if action == "decline" {
            replyText = "Elicitation declined (action: decline)."
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string(elicitation.toolCallID),
                "status": .string("failed"),
                "content": .array([
                    .object([
                        "type": .string("content"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string(replyText)
                        ])
                    ])
                ])
            ])))
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("agent_message_chunk"),
                "content": .object([
                    "type": .string("text"),
                    "text": .string(replyText)
                ])
            ])))
            if let state = sessions[turn.sessionID] {
                frames.append(encodeUsageUpdate(sessionID: turn.sessionID, state: state))
                frames.append(encodePromptEndTurn(id: turn.promptRequestID, state: state, llmCallCount: 2))
            } else {
                frames.append(encodeResponse(id: turn.promptRequestID, result: .object([
                    "stopReason": .string("end_turn")
                ])))
            }
        } else {
            let contentJSON = encodeDeterministicJSON(result["content"] ?? .object([:]))
            replyText = "Elicitation accepted (action: \(action), content: \(contentJSON))."
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string(elicitation.toolCallID),
                "status": .string("completed"),
                "content": .array([
                    .object([
                        "type": .string("content"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string(replyText)
                        ])
                    ])
                ])
            ])))
            frames.append(encodeSessionUpdate(sessionID: turn.sessionID, update: .object([
                "sessionUpdate": .string("agent_message_chunk"),
                "content": .object([
                    "type": .string("text"),
                    "text": .string(replyText)
                ])
            ])))
            if let state = sessions[turn.sessionID] {
                frames.append(encodeUsageUpdate(sessionID: turn.sessionID, state: state))
                frames.append(encodePromptEndTurn(id: turn.promptRequestID, state: state, llmCallCount: 2))
            } else {
                frames.append(encodeResponse(id: turn.promptRequestID, result: .object([
                    "stopReason": .string("end_turn")
                ])))
            }
        }

        let shouldCommitHistory = action != "cancel"
        turn.recordedAssistantReply = replyText
        turn.completesWhenQueueDrains = true
        turn.commitsHistoryOnCompletion = shouldCommitHistory

        if streamsStepByStep {
            turn.queuedFrames.append(contentsOf: frames)
            activeTurn = turn
            return []
        }

        if shouldCommitHistory {
            commitHistoryIfNeeded(for: turn)
        }
        activeTurn = nil
        return frames
    }

    // MARK: - Scenario Builders

    private mutating func emitCompletedTurn(
        sessionID: String,
        promptRequestID: ACPRPC.RequestID,
        userText: String,
        state: SessionState,
        built: (frames: [String], replyText: String)
    ) -> [String] {
        let turn = ActiveTurn(
            sessionID: sessionID,
            promptRequestID: promptRequestID,
            userPromptText: userText,
            pendingPermission: nil,
            queuedFrames: built.frames,
            completesWhenQueueDrains: true,
            commitsHistoryOnCompletion: true,
            recordedAssistantReply: built.replyText
        )
        if streamsStepByStep {
            activeTurn = turn
            return []
        }
        commitHistoryIfNeeded(for: turn)
        return built.frames
    }

    private mutating func buildDefaultTurn(
        sessionID: String,
        promptRequestID: ACPRPC.RequestID,
        userText: String,
        state: SessionState
    ) -> (frames: [String], replyText: String) {
        let readCallID = nextToolCallID()
        let editCallID = nextToolCallID()
        let promptSummary = userText.isEmpty ? "your request" : userText
        let replyPart1 = "Updated `Sources/Greeting.swift` for **\(promptSummary)** "
        let replyPart2 = "using model `\(state.currentModel)` in `\(state.currentMode)` mode."
        let fullReply = replyPart1 + replyPart2

        var frames: [String] = []
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("available_commands_update"),
            "availableCommands": .array([
                .object([
                    "name": .string("explain"),
                    "description": .string("Explain the selected code"),
                    "input": .object(["hint": .string("<symbol>")])
                ]),
                .object([
                    "name": .string("review"),
                    "description": .string("Review uncommitted changes"),
                    "input": .object(["hint": .string("[path]")])
                ]),
                .object([
                    "name": .string("test"),
                    "description": .string("Run targeted tests"),
                    "input": .object(["hint": .string("<filter>")])
                ])
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object([
                "type": .string("text"),
                "text": .string("Inspecting Sources/Greeting.swift before making a minimal edit.")
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(readCallID),
            "title": .string("Sources/Greeting.swift"),
            "kind": .string("read"),
            "status": .string("in_progress"),
            "locations": .array([.object(["path": .string("Sources/Greeting.swift")])]),
            "rawInput": .object(["path": .string("Sources/Greeting.swift")])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string(readCallID),
            "status": .string("completed"),
            "content": .array([
                .object([
                    "type": .string("content"),
                    "content": .object([
                        "type": .string("text"),
                        "text": .string("func greet() -> String {\n    \"Hello\"\n}")
                    ])
                ])
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(editCallID),
            "title": .string("Sources/Greeting.swift"),
            "kind": .string("edit"),
            "status": .string("in_progress"),
            "locations": .array([.object(["path": .string("Sources/Greeting.swift")])])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string(editCallID),
            "status": .string("completed"),
            "content": .array([
                .object([
                    "type": .string("diff"),
                    "path": .string("Sources/Greeting.swift"),
                    "oldText": .string("func greet() -> String {\n    \"Hello\"\n}"),
                    "newText": .string("func greet(name: String = \"World\") -> String {\n    \"Hello, \\(name)!\"\n}")
                ])
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string(replyPart1)])
        ])))
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string(replyPart2)])
        ])))

        frames.append(encodeUsageUpdate(sessionID: sessionID, state: state))
        frames.append(encodePromptEndTurn(id: promptRequestID, state: state, llmCallCount: 3))
        return (frames, fullReply)
    }

    private mutating func buildToolsAndDiffsTurn(
        sessionID: String,
        promptRequestID: ACPRPC.RequestID,
        userText: String,
        state: SessionState
    ) -> (frames: [String], replyText: String) {
        let readCallID = nextToolCallID()
        let execCallID = nextToolCallID()
        let editCallID = nextToolCallID()
        let replyText = "Completed plan: read `Package.swift`, checked `git status --short`, and updated `Sources/Config.swift`."

        var frames: [String] = []
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("plan"),
            "entries": .array([
                .object(["content": .string("Read Package.swift"), "status": .string("in_progress"), "priority": .string("high")]),
                .object(["content": .string("Check working tree status"), "status": .string("pending"), "priority": .string("medium")]),
                .object(["content": .string("Update timeout default in Sources/Config.swift"), "status": .string("pending"), "priority": .string("high")])
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(readCallID),
            "title": .string("Package.swift"),
            "kind": .string("read"),
            "status": .string("in_progress"),
            "locations": .array([.object(["path": .string("Package.swift")])]),
            "rawInput": .object(["path": .string("Package.swift")])
        ])))
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string(readCallID),
            "status": .string("completed"),
            "content": .array([
                .object([
                    "type": .string("content"),
                    "content": .object(["type": .string("text"), "text": .string("// swift-tools-version: 6.0")])
                ])
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(execCallID),
            "title": .string("git status --short"),
            "kind": .string("execute"),
            "status": .string("in_progress"),
            "rawInput": .object(["command": .string("git status --short")])
        ])))
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string(execCallID),
            "status": .string("completed"),
            "content": .array([
                .object([
                    "type": .string("content"),
                    "content": .object(["type": .string("text"), "text": .string(" M Sources/Config.swift")])
                ])
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(editCallID),
            "title": .string("Sources/Config.swift"),
            "kind": .string("edit"),
            "status": .string("in_progress"),
            "locations": .array([.object(["path": .string("Sources/Config.swift")])])
        ])))
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string(editCallID),
            "status": .string("completed"),
            "content": .array([
                .object([
                    "type": .string("diff"),
                    "path": .string("Sources/Config.swift"),
                    "oldText": .string("enum Config {\n    static let timeoutSeconds = 10\n}"),
                    "newText": .string("enum Config {\n    static let timeoutSeconds = 30\n    static let retryCount = 3\n}")
                ])
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("plan"),
            "entries": .array([
                .object(["content": .string("Read Package.swift"), "status": .string("completed"), "priority": .string("high")]),
                .object(["content": .string("Check working tree status"), "status": .string("completed"), "priority": .string("medium")]),
                .object(["content": .string("Update timeout default in Sources/Config.swift"), "status": .string("completed"), "priority": .string("high")])
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string(replyText)])
        ])))

        frames.append(encodeUsageUpdate(sessionID: sessionID, state: state))
        frames.append(encodePromptEndTurn(id: promptRequestID, state: state, llmCallCount: 4))
        return (frames, replyText)
    }

    private mutating func buildSubagentsTurn(
        sessionID: String,
        promptRequestID: ACPRPC.RequestID,
        userText: String,
        state: SessionState
    ) -> (frames: [String], replyText: String) {
        let subagentCallID = nextToolCallID()
        let workflowCallID = nextToolCallID()
        let replyText = "Delegated provider audit to subagent and completed the integration verification workflow."

        var frames: [String] = []
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(subagentCallID),
            "name": .string("invoke_subagent"),
            "title": .string("Subagent: Codebase Researcher"),
            "status": .string("in_progress"),
            "rawInput": .object([
                "Role": .string("Codebase Researcher"),
                "TypeName": .string("research"),
                "Prompt": .string("Audit providers")
            ])
        ])))
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string(subagentCallID),
            "status": .string("completed"),
            "rawOutput": .object([
                "conversationId": .string("fake-subagent-1")
            ])
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(workflowCallID),
            "name": .string("run_workflow"),
            "title": .string("Workflow: Verify integration"),
            "status": .string("in_progress"),
            "rawInput": .object([
                "Description": .string("Verify integration"),
                "Script": .string("with phase('Scan'):\n    pass\nwith phase('Verify'):\n    pass\n")
            ])
        ])))
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string(workflowCallID),
            "status": .string("completed")
        ])))

        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string(replyText)])
        ])))

        frames.append(encodeUsageUpdate(sessionID: sessionID, state: state))
        frames.append(encodePromptEndTurn(id: promptRequestID, state: state, llmCallCount: 3))
        return (frames, replyText)
    }

    private mutating func buildSlowTurn(
        sessionID: String,
        promptRequestID: ACPRPC.RequestID,
        userText: String,
        state: SessionState
    ) -> (frames: [String], replyText: String) {
        let chunks = [
            "Step 1: scanning workspace files.\n",
            "Step 2: checking dependencies.\n",
            "Step 3: synthesizing changes.\n",
            "Step 4: verifying invariants.\n",
            "Step 5: finished slow streaming turn."
        ]
        let fullReply = chunks.joined()

        var frames: [String] = []
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Working through a multi-step response...")])
        ])))
        for chunk in chunks {
            frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
                "sessionUpdate": .string("agent_message_chunk"),
                "content": .object(["type": .string("text"), "text": .string(chunk)])
            ])))
        }
        frames.append(encodeUsageUpdate(sessionID: sessionID, state: state))
        frames.append(encodePromptEndTurn(id: promptRequestID, state: state, llmCallCount: 1))
        return (frames, fullReply)
    }

    private mutating func startPermissionTurn(
        sessionID: String,
        promptRequestID: ACPRPC.RequestID,
        userText: String
    ) -> [String] {
        let callID = nextToolCallID()
        let requestID = nextServerRequestID()
        let command = "swift test --filter ACPTests"

        var frames: [String] = []
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object([
                "type": .string("text"),
                "text": .string("Need permission to run the test suite before reporting results.")
            ])
        ])))
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(callID),
            "title": .string(command),
            "kind": .string("execute"),
            "status": .string("pending"),
            "rawInput": .object(["command": .string(command)])
        ])))
        frames.append(encodeServerRequest(
            id: requestID,
            method: "session/request_permission",
            params: .object([
                "sessionId": .string(sessionID),
                "reason": .string("Run shell command to verify ACP changes"),
                "toolCall": .object([
                    "toolCallId": .string(callID),
                    "title": .string(command),
                    "kind": .string("execute"),
                    "rawInput": .object(["command": .string(command)])
                ]),
                "options": .array([
                    .object(["optionId": .string("allow_once"), "name": .string("Allow once"), "kind": .string("allow_once")]),
                    .object(["optionId": .string("allow_always"), "name": .string("Allow always"), "kind": .string("allow_always")]),
                    .object(["optionId": .string("reject_once"), "name": .string("Reject once"), "kind": .string("reject_once")]),
                    .object(["optionId": .string("reject_always"), "name": .string("Reject always"), "kind": .string("reject_always")])
                ])
            ])
        ))

        let pending = PendingPermissionState(
            requestID: requestID,
            toolCallID: callID,
            kind: .command(command),
            allowedOptionIDs: ["allow_once", "allow_always"]
        )

        activeTurn = ActiveTurn(
            sessionID: sessionID,
            promptRequestID: promptRequestID,
            userPromptText: userText,
            pendingPermission: pending,
            pendingElicitation: nil,
            queuedFrames: streamsStepByStep ? frames : [],
            completesWhenQueueDrains: false,
            commitsHistoryOnCompletion: true,
            recordedAssistantReply: ""
        )

        return streamsStepByStep ? [] : frames
    }

    private mutating func startQuestionsTurn(
        sessionID: String,
        promptRequestID: ACPRPC.RequestID,
        userText: String
    ) -> [String] {
        let callID = nextToolCallID()
        let requestID = nextServerRequestID()

        var frames: [String] = []
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(callID),
            "name": .string("ask_question"),
            "title": .string("AskUserQuestion"),
            "status": .string("pending")
        ])))
        frames.append(encodeServerRequest(
            id: requestID,
            method: "elicitation/create",
            params: .object([
                "sessionId": .string(sessionID),
                "toolCallId": .string(callID),
                "mode": .string("form"),
                "message": .string("The agent has a question."),
                "requestedSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "q1": .object([
                            "type": .string("string"),
                            "title": .string("Approach"),
                            "description": .string("Which approach should I take?"),
                            "oneOf": .array([
                                .object(["const": .string("opt_a"), "title": .string("Option A")]),
                                .object(["const": .string("opt_b"), "title": .string("Option B")])
                            ])
                        ]),
                        "q1_other": .object([
                            "type": .string("string"),
                            "description": .string("Optional free-form answer to: Which approach should I take?")
                        ]),
                        "q2": .object([
                            "type": .string("array"),
                            "title": .string("Checks"),
                            "description": .string("Which checks should run?"),
                            "items": .object([
                                "anyOf": .array([
                                    .object(["const": .string("x"), "title": .string("Choice X")]),
                                    .object(["const": .string("y"), "title": .string("Choice Y")])
                                ])
                            ])
                        ]),
                        "q2_other": .object([
                            "type": .string("string"),
                            "description": .string("Optional free-form answer to: Which checks should run?")
                        ])
                    ]),
                    "required": .array([.string("q1")])
                ])
            ])
        ))

        activeTurn = ActiveTurn(
            sessionID: sessionID,
            promptRequestID: promptRequestID,
            userPromptText: userText,
            pendingPermission: nil,
            pendingElicitation: PendingElicitationState(requestID: requestID, toolCallID: callID),
            queuedFrames: streamsStepByStep ? frames : [],
            completesWhenQueueDrains: false,
            commitsHistoryOnCompletion: true,
            recordedAssistantReply: ""
        )

        return streamsStepByStep ? [] : frames
    }

    private mutating func startPlanApprovalTurn(
        sessionID: String,
        promptRequestID: ACPRPC.RequestID,
        userText: String
    ) -> [String] {
        let callID = nextToolCallID()
        let requestID = nextServerRequestID()
        let planMarkdown = "# Plan\n\n1. Step one\n2. Step two"

        var frames: [String] = []
        frames.append(encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string(callID),
            "name": .string("ExitPlanMode"),
            "title": .string("ExitPlanMode"),
            "kind": .string("switch_mode"),
            "status": .string("pending"),
            "rawInput": .object(["plan": .string(planMarkdown)])
        ])))
        frames.append(encodeServerRequest(
            id: requestID,
            method: "session/request_permission",
            params: .object([
                "sessionId": .string(sessionID),
                "toolCall": .object([
                    "toolCallId": .string(callID),
                    "name": .string("ExitPlanMode"),
                    "title": .string("ExitPlanMode"),
                    "kind": .string("switch_mode"),
                    "rawInput": .object(["plan": .string(planMarkdown)])
                ]),
                "options": .array([
                    .object(["optionId": .string("allow_once"), "name": .string("Approve"), "kind": .string("allow_once")]),
                    .object(["optionId": .string("reject_once"), "name": .string("Reject"), "kind": .string("reject_once")])
                ])
            ])
        ))

        let pending = PendingPermissionState(
            requestID: requestID,
            toolCallID: callID,
            kind: .planApproval,
            allowedOptionIDs: ["allow_once"]
        )

        activeTurn = ActiveTurn(
            sessionID: sessionID,
            promptRequestID: promptRequestID,
            userPromptText: userText,
            pendingPermission: pending,
            pendingElicitation: nil,
            queuedFrames: streamsStepByStep ? frames : [],
            completesWhenQueueDrains: false,
            commitsHistoryOnCompletion: true,
            recordedAssistantReply: ""
        )

        return streamsStepByStep ? [] : frames
    }

    // MARK: - Helpers

    private mutating func commitHistoryIfNeeded(for turn: ActiveTurn) {
        guard var state = sessions[turn.sessionID] else { return }
        if !turn.userPromptText.isEmpty || !turn.recordedAssistantReply.isEmpty {
            state.history.append(RecordedTurn(
                userText: turn.userPromptText,
                assistantText: turn.recordedAssistantReply
            ))
            sessions[turn.sessionID] = state
        }
    }

    private mutating func nextSessionID() -> String {
        repeat { sessionCounter += 1 } while sessions["sess_fake_\(sessionCounter)"] != nil
        return "sess_fake_\(sessionCounter)"
    }

    private mutating func nextTimestamp() -> Date {
        timestampCounter += 1
        return Self.timestamp(forTick: timestampCounter)
    }

    private static func timestamp(forTick tick: Int) -> Date {
        deterministicEpoch.addingTimeInterval(TimeInterval(tick * 60))
    }

    private static func standardizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func titleFromPrompt(_ text: String) -> String? {
        let shortened = SessionJSONLReader.shortenedOpeningLine(text)
        return shortened.isEmpty ? nil : shortened
    }

    private static func formatISO8601(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: false))
    }

    private mutating func nextToolCallID() -> String {
        toolCallCounter += 1
        return "call_fake_\(toolCallCounter)"
    }

    private mutating func nextServerRequestID() -> ACPRPC.RequestID {
        requestCounter += 1
        return .string("req_fake_\(requestCounter)")
    }

    private func configOptionsJSON(for state: SessionState) -> JSONValue {
        .array([
            configOptionJSON(
                id: "model",
                name: "Model",
                category: "model",
                currentValue: state.currentModel,
                entries: Self.modelCatalog
            ),
            configOptionJSON(
                id: "mode",
                name: "Mode",
                category: "mode",
                currentValue: state.currentMode,
                entries: offeredModes
            ),
            configOptionJSON(
                id: "thought_level",
                name: "Thought Level",
                category: "thought_level",
                currentValue: state.currentThoughtLevel,
                entries: Self.thoughtLevelCatalog
            )
        ])
    }

    private func configOptionJSON(
        id: String,
        name: String,
        category: String,
        currentValue: String,
        entries: [CatalogEntry]
    ) -> JSONValue {
        .object([
            "id": .string(id),
            "name": .string(name),
            "category": .string(category),
            "type": .string("select"),
            "currentValue": .string(currentValue),
            "options": .array(entries.map { entry in
                .object([
                    "value": .string(entry.value),
                    "name": .string(entry.name)
                ])
            })
        ])
    }

    private func encodeUsageUpdate(sessionID: String, state: SessionState) -> String {
        encodeSessionUpdate(sessionID: sessionID, update: .object([
            "sessionUpdate": .string("usage_update"),
            "used": .number(Double(state.contextUsedTokens)),
            "size": .number(Double(Self.contextWindowSize)),
            "cost": .object([
                "amount": .number(state.totalCostUSD),
                "currency": .string("USD")
            ])
        ]))
    }

    private func encodePromptEndTurn(
        id: ACPRPC.RequestID,
        state: SessionState,
        llmCallCount: Int = 1
    ) -> String {
        let calls = max(llmCallCount, 1)
        let perCallOutput = 1_200
        let perCallInput = max(state.contextUsedTokens - perCallOutput, 0)
        let turnInput = perCallInput * calls
        let turnOutput = perCallOutput * calls
        let turnTotal = turnInput + turnOutput
        return encodeResponse(id: id, result: .object([
            "stopReason": .string("end_turn"),
            "usage": .object([
                "inputTokens": .number(Double(turnInput)),
                "outputTokens": .number(Double(turnOutput)),
                "totalTokens": .number(Double(turnTotal))
            ]),
            "cost": .object([
                "amount": .number(state.totalCostUSD),
                "currency": .string("USD")
            ])
        ]))
    }

    private func encodeSessionUpdate(sessionID: String, update: JSONValue) -> String {
        encodeNotification(method: "session/update", params: .object([
            "sessionId": .string(sessionID),
            "update": update
        ]))
    }

    private func encodeServerRequest(
        id: ACPRPC.RequestID,
        method: String,
        params: JSONValue
    ) -> String {
        encodeDeterministic([
            "jsonrpc": .string("2.0"),
            "id": id.json,
            "method": .string(method),
            "params": params
        ])
    }

    private func encodeNotification(method: String, params: JSONValue) -> String {
        encodeDeterministic([
            "jsonrpc": .string("2.0"),
            "method": .string(method),
            "params": params
        ])
    }

    private func encodeResponse(id: ACPRPC.RequestID, result: JSONValue) -> String {
        encodeDeterministic([
            "jsonrpc": .string("2.0"),
            "id": id.json,
            "result": result
        ])
    }

    private func encodeError(id: ACPRPC.RequestID, code: Int, message: String) -> String {
        encodeDeterministic([
            "jsonrpc": .string("2.0"),
            "id": id.json,
            "error": .object([
                "code": .number(Double(code)),
                "message": .string(message)
            ])
        ])
    }

    private func encodeDeterministic(_ fields: [String: JSONValue]) -> String {
        encodeDeterministicJSON(.object(fields))
    }

    private func encodeDeterministicJSON(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func extractPromptText(from promptValue: JSONValue?) -> String {
        guard let blocks = promptValue?.arrayValue else { return "" }
        return blocks.compactMap { block -> String? in
            guard block["type"]?.stringValue == "text" else { return nil }
            return block["text"]?.stringValue
        }.joined(separator: "\n")
    }
}
#endif
