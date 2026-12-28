import Foundation

/// Turns one NDJSON line from `claude -p` into a `StreamJSONMessage`.
///
/// Pure and synchronous so the wire format can be tested without a process.
nonisolated enum StreamJSONDecoder {
    static func decode(line: String) -> StreamJSONMessage? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        guard let root = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { return nil }
        return decode(root: root)
    }

    /// Why `decode(line:)` returned nil, for the log. Never any of the line's
    /// text, which can hold a message or a secret.
    static func undecodableSummary(of line: String) -> String {
        let kind = if (try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))) == nil {
            "not JSON"
        } else {
            "JSON missing a required field"
        }
        return "\(kind), \(line.utf8.count) bytes"
    }

    static func decode(root: [String: JSONValue]) -> StreamJSONMessage? {
        guard let type = root["type"]?.stringValue else { return nil }
        switch type {
        case "rate_limit_event":
            return .rateLimit(rateLimit(from: root["rate_limit_info"]?.objectValue ?? [:]))
        case "system":
            switch root["subtype"]?.stringValue {
            case "init": return .initialized(sessionInit(from: root))
            case "status": return .status(root["status"]?.stringValue ?? "", permissionMode: root["permissionMode"]?.stringValue)
            case "bridge_state": return .bridgeState(bridgeState(from: root))
            case "control_request_progress":
                guard let id = root["request_id"]?.stringValue else { return .unknown(type: "system") }
                return .controlRequestProgress(requestID: id)
            case "background_tasks_changed":
                guard let tasks = root["tasks"]?.arrayValue else { return .unknown(type: "system") }
                return .backgroundTasksChanged(tasks.compactMap { liveBackgroundTask(from: $0) })
            default: return .unknown(type: "system")
            }
        case "stream_event":
            return .streamEvent(partial(from: root["event"]?.objectValue ?? [:]))
        case "assistant":
            return .assistant(envelope(from: root))
        case "user":
            return .user(envelope(from: root))
        case "result":
            return .result(turnResult(from: root))
        case "control_request":
            guard let id = root["request_id"]?.stringValue else { return nil }
            return .controlRequest(controlRequest(id: id, body: root["request"]?.objectValue ?? [:]))
        case "control_response":
            let body = root["response"]?.objectValue ?? [:]
            guard let id = body["request_id"]?.stringValue else { return nil }
            return .controlResponse(ControlResponse(
                requestID: id,
                subtype: body["subtype"]?.stringValue ?? "success",
                payload: body["response"]?.objectValue ?? [:],
                errorMessage: body["error"]?.stringValue
            ))
        case "control_cancel_request":
            guard let id = root["request_id"]?.stringValue else { return nil }
            return .controlCancel(requestID: id)
        default:
            return .unknown(type: type)
        }
    }

    private static func rateLimit(from info: [String: JSONValue]) -> RateLimitInfo {
        let windows = info["unifiedWindows"]?.objectValue ?? [:]
        return RateLimitInfo(
            fiveHour: window(from: windows["five_hour"]?.objectValue),
            sevenDay: window(from: windows["seven_day"]?.objectValue),
            isUsingOverage: info["isUsingOverage"]?.boolValue ?? false,
            fable: window(from: windows["seven_day_overage_included"]?.objectValue),
            status: info["status"]?.stringValue.flatMap(RateLimitInfo.Status.init(rawValue:)),
            rateLimitType: info["rateLimitType"]?.stringValue,
            resetsAt: info["resetsAt"]?.doubleValue.map { Date(timeIntervalSince1970: $0) },
            overageStatus: info["overageStatus"]?.stringValue
        )
    }

    private static func window(from object: [String: JSONValue]?) -> RateLimitInfo.Window? {
        guard let object, let utilization = object["utilization"]?.doubleValue else { return nil }
        let resets = object["resetsAt"]?.doubleValue
        return RateLimitInfo.Window(
            utilization: utilization,
            resetsAt: resets.map { Date(timeIntervalSince1970: $0) }
        )
    }

    private static func sessionInit(from root: [String: JSONValue]) -> SessionInit {
        SessionInit(
            sessionID: root["session_id"]?.stringValue ?? "",
            cwd: root["cwd"]?.stringValue,
            model: root["model"]?.stringValue,
            permissionMode: root["permissionMode"]?.stringValue,
            tools: (root["tools"]?.arrayValue ?? []).compactMap(\.stringValue),
            slashCommands: (root["slash_commands"]?.arrayValue ?? []).compactMap(\.stringValue),
            additionalDirectories: (root["additional_directories"]?.arrayValue ?? []).compactMap(\.stringValue)
        )
    }

    private static func liveBackgroundTask(from value: JSONValue) -> LiveBackgroundTask? {
        guard let object = value.objectValue,
              let id = object["task_id"]?.stringValue, !id.isEmpty
        else { return nil }
        let description = object["description"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return LiveBackgroundTask(
            id: id,
            taskType: object["task_type"]?.stringValue ?? "",
            description: description?.isEmpty == false ? description : nil,
            parentTaskID: object["parent_task_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
            startTime: object["start_time"]?.doubleValue.map { Date(timeIntervalSince1970: $0 / 1000) }
        )
    }

    private static func bridgeState(from root: [String: JSONValue]) -> BridgeState {
        BridgeState(
            state: root["state"]?.stringValue ?? "",
            detail: root["detail"]?.stringValue,
            epoch: root["bridge_epoch"]?.doubleValue.map(Int.init)
        )
    }

    private static func partial(from event: [String: JSONValue]) -> PartialEvent {
        let delta = event["delta"]?.objectValue ?? [:]
        return PartialEvent(
            eventType: event["type"]?.stringValue ?? "",
            index: event["index"]?.doubleValue.map(Int.init),
            textDelta: delta["text"]?.stringValue,
            thinkingDelta: delta["thinking"]?.stringValue,
            messageID: event["message"]?.objectValue?["id"]?.stringValue
        )
    }

    private static func envelope(from root: [String: JSONValue]) -> MessageEnvelope {
        MessageEnvelope(
            raw: root["message"]?.objectValue ?? [:],
            parentToolUseID: root["parent_tool_use_id"]?.stringValue,
            sessionID: root["session_id"]?.stringValue,
            uuid: root["uuid"]?.stringValue,
            userMessageUUID: root["user_message_uuid"]?.stringValue
        )
    }

    private static func turnResult(from root: [String: JSONValue]) -> TurnResult {
        let usage = effectiveUsage(in: root["usage"]?.objectValue ?? [:])
        return TurnResult(
            subtype: root["subtype"]?.stringValue ?? "",
            isError: root["is_error"]?.boolValue ?? false,
            text: root["result"]?.stringValue,
            totalCostUSD: root["total_cost_usd"]?.doubleValue,
            contextWindow: largestContextWindow(in: root["modelUsage"]?.objectValue ?? [:]),
            inputTokens: usage["input_tokens"]?.doubleValue.map(Int.init),
            cacheReadInputTokens: usage["cache_read_input_tokens"]?.doubleValue.map(Int.init),
            cacheCreationInputTokens: usage["cache_creation_input_tokens"]?.doubleValue.map(Int.init),
            outputTokens: usage["output_tokens"]?.doubleValue.map(Int.init),
            permissionDenials: (root["permission_denials"]?.arrayValue ?? []).compactMap(permissionDenial(from:)),
            stopReason: root["stop_reason"]?.stringValue,
            missingSessionError: (root["errors"]?.arrayValue ?? []).compactMap(\.stringValue)
                .first(where: ChatStartFailure.isMissingSession),
            terminalReason: root["terminal_reason"]?.stringValue,
            apiErrorStatus: root["api_error_status"]?.doubleValue.map(Int.init),
            apiError: root["api_error"]?.stringValue
        )
    }

    private static func permissionDenial(from value: JSONValue) -> PermissionDenial? {
        guard let object = value.objectValue, let name = object["tool_name"]?.stringValue else { return nil }
        return PermissionDenial(
            toolName: name,
            toolUseID: object["tool_use_id"]?.stringValue,
            input: object["tool_input"]?.objectValue ?? [:]
        )
    }

    /// Root `usage` sums every round-trip in the turn, so a multi-round-trip
    /// turn overstates context size by that many re-reads of the cached
    /// prompt. The last entry in `usage.iterations` is the final round-trip
    /// alone — what's actually left in context — so it takes precedence.
    /// Falls back to root `usage` for older payloads without `iterations`,
    /// where the two already agree because there's only one round-trip.
    private static func effectiveUsage(in usage: [String: JSONValue]) -> [String: JSONValue] {
        guard let lastIteration = usage["iterations"]?.arrayValue?.last?.objectValue else {
            return usage
        }
        return lastIteration
    }

    /// `modelUsage` reports every model the turn touched, subagents included.
    /// The main thread's model is the one with the largest window.
    private static func largestContextWindow(in modelUsage: [String: JSONValue]) -> Int? {
        modelUsage.values
            .compactMap { $0.objectValue?["contextWindow"]?.doubleValue }
            .max()
            .map(Int.init)
    }

    private static func controlRequest(id: String, body: [String: JSONValue]) -> ControlRequest {
        ControlRequest(
            requestID: id,
            subtype: body["subtype"]?.stringValue ?? "",
            toolName: body["tool_name"]?.stringValue,
            displayName: body["display_name"]?.stringValue,
            input: body["input"]?.objectValue ?? [:],
            description: body["description"]?.stringValue,
            decisionReason: body["decision_reason"]?.stringValue,
            toolUseID: body["tool_use_id"]?.stringValue,
            agentID: body["agent_id"]?.stringValue,
            requiresUserInteraction: body["requires_user_interaction"]?.boolValue ?? false,
            permissionSuggestions: PermissionSuggestion.decoding(
                body["permission_suggestions"],
                suppressingRules: body["suppress_always_allow_rule"]?.boolValue ?? false
            ),
            serverName: body["server_name"]?.stringValue,
            mcpServerName: body["mcp_server"]?.objectValue?["name"]?.stringValue,
            message: body["message"]
        )
    }
}
