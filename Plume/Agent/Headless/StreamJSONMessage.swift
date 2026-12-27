import Foundation

/// The wire vocabulary of `claude -p --output-format stream-json`.
///
/// `docs/headless-protocol.md` is the reference, verified against Claude Code
/// 2.1.258. Decoding is deliberately forgiving: an unrecognized message keeps
/// its raw payload as `.unknown` rather than failing the stream, because the
/// CLI adds event kinds between releases and a hard failure would strand a
/// live conversation.
nonisolated enum StreamJSONMessage {
    case rateLimit(RateLimitInfo)
    case initialized(SessionInit)
    /// `permissionMode` is set when the mode changed, including when the
    /// model entered plan mode itself.
    case status(String, permissionMode: String?)
    case bridgeState(BridgeState)
    /// A control request is under way — currently only observed for
    /// `side_question`, which otherwise gives no sign it is running until its
    /// `control_response` arrives.
    case controlRequestProgress(requestID: String)
    /// The CLI's whole list of running background tasks, sent on every change.
    case backgroundTasksChanged([LiveBackgroundTask])
    case streamEvent(PartialEvent)
    case assistant(MessageEnvelope)
    case user(MessageEnvelope)
    case result(TurnResult)
    case controlRequest(ControlRequest)
    case controlResponse(ControlResponse)
    case controlCancel(requestID: String)
    case unknown(type: String)
}

nonisolated struct RateLimitInfo: Equatable, Codable {
    struct Window: Equatable, Codable {
        /// 0–1, not a percentage. The statusline payload this replaces
        /// reported 0–100, so every display scales it here rather than
        /// assuming the old range.
        let utilization: Double
        let resetsAt: Date?
    }

    let fiveHour: Window?
    let sevenDay: Window?
    let isUsingOverage: Bool
    /// The Fable weekly window, which the stream reports only on a Fable
    /// turn as `seven_day_overage_included`.
    var fable: Window?

    nonisolated enum Status: String, Equatable {
        case allowed
        case allowedWarning = "allowed_warning"
        case rejected
    }

    /// Nil for a payload that predates it, or a value added since.
    var status: Status?
    /// Which limit `status` and `resetsAt` describe: `five_hour` or
    /// `seven_day`, among others.
    var rateLimitType: String?
    var resetsAt: Date?
    /// `allowed` while extra usage can carry the session past a `rejected`
    /// window.
    var overageStatus: String?

    /// A `rejected` window holds the account only when overage can't take
    /// over: a session on overage reports `rejected` and keeps working.
    var isBlocked: Bool {
        status == .rejected && overageStatus != "allowed" && !isUsingOverage
    }

    /// The limit state stays off disk: a persisted `rejected` could outlive
    /// its reset across a relaunch.
    private enum CodingKeys: String, CodingKey {
        case fiveHour, sevenDay, isUsingOverage, fable
    }
}

nonisolated struct SessionInit: Equatable {
    let sessionID: String
    let cwd: String?
    let model: String?
    let permissionMode: String?
    let tools: [String]
    let slashCommands: [String]
    /// Every folder beyond `cwd` the session can reach, from `--add-dir`,
    /// settings and in-session grants alike, spelled exactly as given.
    var additionalDirectories: [String] = []
}

/// A slash command the session can run, from the `initialize` handshake reply.
nonisolated struct SlashCommand: Equatable, Identifiable, Sendable {
    let name: String
    let description: String
    let argumentHint: String
    /// True for a command Plume serves itself rather than one the CLI
    /// reported, so the autocomplete row can mark it.
    var isPlumeProvided: Bool = false

    var id: String { name }
}

/// The Remote Control bridge announcing its own state, on the conversation
/// plane rather than the control plane.
///
/// `state` stays a `String` because the CLI's vocabulary is undocumented and
/// grows between releases; `RemoteControlState` is the one place that
/// interprets it. `epoch` is absent on the first event of a connect and
/// present from the second on.
nonisolated struct BridgeState: Equatable {
    let state: String
    let detail: String?
    let epoch: Int?
}

/// One entry of `background_tasks_changed`. See "The live background-task
/// list" in docs/headless-protocol.md.
nonisolated struct LiveBackgroundTask: Equatable {
    let id: String
    let taskType: String
    let description: String?
    /// The id of the subagent that launched the task, which is that
    /// subagent's `SubagentTranscript.id`. Nil when the main thread did, and
    /// the id may name a subagent Plume never saw.
    var parentTaskID: String? = nil
    var startTime: Date? = nil

    /// Nil for a subagent, which `isSubagent` covers, and for any type not
    /// known to be a task worth staying awake for. A `Monitor` arrives as
    /// `local_bash`; the transcript corrects its kind.
    var trackedKind: BackgroundTaskTracker.Kind? {
        switch taskType {
        case "local_bash": .backgroundCommand
        case "monitor_mcp": .monitor
        case "local_workflow": .workflow
        default: nil
        }
    }

    /// Only `Bash` and `Monitor` tasks are measured writing `tasks/<id>.output`.
    var derivesOutputPath: Bool {
        taskType == "local_bash"
    }

    var isSubagent: Bool {
        ["local_agent", "remote_agent", "in_process_teammate"].contains(taskType)
    }
}

nonisolated struct MessageEnvelope {
    let raw: [String: JSONValue]
    /// Set when the message belongs to a subagent rather than the main thread.
    let parentToolUseID: String?
    let sessionID: String?
    /// The row's uuid in the transcript.
    var uuid: String? = nil
    /// On an assistant row, the uuid of the user message its turn answers.
    var userMessageUUID: String? = nil
}

/// A token-level delta from `--include-partial-messages`.
nonisolated struct PartialEvent {
    let eventType: String
    let index: Int?
    let textDelta: String?
    let thinkingDelta: String?
    /// The API message id, carried only by `message_start`. The transcript
    /// keys the same message by it, which is what lets the live reply and
    /// the transcript's copy be one message.
    let messageID: String?
}

nonisolated struct TurnResult {
    let subtype: String
    let isError: Bool
    let text: String?
    /// A running total for the whole conversation, not a per-turn charge —
    /// each `result` replaces the session's tracked cost rather than adding to it.
    let totalCostUSD: Double?
    let contextWindow: Int?
    let inputTokens: Int?
    let cacheReadInputTokens: Int?
    let cacheCreationInputTokens: Int?
    let outputTokens: Int?
    var permissionDenials: [PermissionDenial] = []
    /// The API's `stop_reason` for the turn's last reply, such as `end_turn`.
    var stopReason: String? = nil
    /// The line of `errors` saying a resume found no transcript. Such a
    /// result carries no `result` text.
    var missingSessionError: String? = nil
    /// Why the CLI ended the turn: `completed`, `blocking_limit`,
    /// `max_turns`, `api_error`… — `docs/headless-protocol.md` lists them.
    var terminalReason: String? = nil
    /// The HTTP status of the API error that ended the turn, 429 for a
    /// rate limit.
    var apiErrorStatus: Int? = nil
    /// The CLI's own kind for that error, such as `usage_limit_reached`. Nil
    /// for an error it has no kind for, and from a CLI that predates it.
    var apiError: String? = nil

    var contextUsedTokens: Int? {
        ContextUsage.total(
            input: inputTokens,
            cacheRead: cacheReadInputTokens,
            cacheCreation: cacheCreationInputTokens,
            output: outputTokens
        )
    }
}

/// A tool call the CLI refused without asking the host — a deny rule,
/// `dontAsk`, or the auto mode classifier — from `result.permission_denials`.
nonisolated struct PermissionDenial: Equatable {
    let toolName: String
    let toolUseID: String?
    let input: [String: JSONValue]
}

/// Everything occupying the context window after a turn, from the four token
/// counts every usage payload reports.
///
/// Cached input is the bulk of it in any conversation past the first turn — a
/// real turn here reported `input_tokens: 2` against
/// `cache_read_input_tokens: 270017`, so counting only the uncached input
/// under-reports by three orders of magnitude.
///
/// Shared by the stream's `TurnResult` and the transcript's `TranscriptUsage`
/// so a resumed conversation and a live one report the same number.
nonisolated enum ContextUsage {
    static func total(input: Int?, cacheRead: Int?, cacheCreation: Int?, output: Int?) -> Int? {
        let parts = [input, cacheRead, cacheCreation, output]
        guard parts.contains(where: { $0 != nil }) else { return nil }
        return parts.compactMap { $0 }.reduce(0, +)
    }
}

nonisolated struct ControlRequest {
    let requestID: String
    let subtype: String
    let toolName: String?
    let displayName: String?
    let input: [String: JSONValue]
    let description: String?
    let decisionReason: String?
    let toolUseID: String?
    let agentID: String?
    /// True for tools that reach the host even when an allow rule matches —
    /// `AskUserQuestion` and `ExitPlanMode`. No allowlist can route past one.
    let requiresUserInteraction: Bool
    var permissionSuggestions: [PermissionSuggestion] = []
    /// The SDK MCP server an `mcp_message` is for.
    var serverName: String?
    /// The raw configured name of the MCP server a `can_use_tool` is for.
    var mcpServerName: String?
    /// An `mcp_message`'s JSON-RPC message.
    var message: JSONValue?
}

nonisolated struct ControlResponse {
    let requestID: String
    let subtype: String
    let payload: [String: JSONValue]
    /// Set when `subtype` is `error`, where the CLI sends a bare `error`
    /// string beside `request_id` and no `response` object at all.
    let errorMessage: String?

    var isError: Bool { subtype == "error" }
}
