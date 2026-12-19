import Foundation

/// The tools Plume serves to its headless Claude sessions.
nonisolated enum PlumeMCPTool: String, CaseIterable {
    case startSession = "start_session"
    case sendMessage = "send_message"
    case dismissTask = "dismiss_task"
    case closeSession = "close_session"

    /// The name the model and `can_use_tool` know the tool by.
    var qualifiedName: String { "mcp__\(PlumeMCPServer.serverName)__\(rawValue)" }
}

/// Plume's own MCP server, which a headless Claude session reaches over the
/// control plane as `mcp_message` requests. JSON-RPC in, JSON-RPC out; a tool
/// call goes to `callTool`, whose answer becomes the reply.
///
/// `docs/headless-protocol.md` has the wire shapes and `docs/child-sessions.md`
/// the tools.
@MainActor
final class PlumeMCPServer {
    nonisolated static let serverName = "plume"
    nonisolated static let protocolVersion = "2025-06-18"

    let name = PlumeMCPServer.serverName

    nonisolated enum Role: Equatable {
        case parent
        case child(parentID: String, canStartTabs: Bool)
        case subagent(parentID: String)

        @MainActor
        init(tab: TaskTab, isSubagent: Bool) {
            if isSubagent {
                self = .subagent(parentID: tab.parentTabIDRaw)
            } else if tab.isChildSession {
                self = .child(
                    parentID: tab.parentTabIDRaw,
                    canStartTabs: tab.effectiveChildSessionDepth < TaskTab.maximumChildSessionDepth
                )
            } else {
                self = .parent
            }
        }

        var parentID: String? {
            switch self {
            case .parent: nil
            case .child(let id, _), .subagent(let id): id
            }
        }

        var canStartTabs: Bool {
            switch self {
            case .parent: true
            case .child(_, let allowed): allowed
            case .subagent: false
            }
        }

        var tools: [PlumeMCPTool] {
            if case .subagent = self { [.sendMessage] } else { PlumeMCPTool.allCases }
        }
    }

    struct ToolCall: Equatable {
        let tool: PlumeMCPTool
        let arguments: [String: JSONValue]
        let toolUseID: String?
    }

    struct ToolResult: Equatable {
        let text: String
        let isError: Bool

        static func success(_ text: String) -> ToolResult { ToolResult(text: text, isError: false) }
        static func failure(_ text: String) -> ToolResult { ToolResult(text: text, isError: true) }
    }

    private let role: () -> Role
    private let parentProvider: AgentProviderKind
    private let eagerForAntigravity: Bool
    private let callTool: (ToolCall) async -> ToolResult
    /// The `permission_mode` a pending proposal was made with, by its id.
    private let proposalPermissionMode: (String) -> PermissionMode?
    /// Running `tools/call`s by JSON-RPC id, which the CLI's
    /// `notifications/cancelled` names when an interrupt stops one.
    private var inFlight: [String: Task<ToolResult, Never>] = [:]

    init(
        role: @escaping () -> Role,
        parentProvider: AgentProviderKind = .claudeCode,
        eagerForAntigravity: Bool = false,
        proposalPermissionMode: @escaping (String) -> PermissionMode? = { _ in nil },
        callTool: @escaping (ToolCall) async -> ToolResult
    ) {
        self.role = role
        self.parentProvider = parentProvider
        self.eagerForAntigravity = eagerForAntigravity
        self.proposalPermissionMode = proposalPermissionMode
        self.callTool = callTool
    }

    nonisolated static func isPlumeTool(_ toolName: String) -> Bool {
        PlumeMCPTool.allCases.contains { $0.qualifiedName == toolName }
    }

    func decision(toolName: String, input: [String: JSONValue], permissionMode: PermissionMode?) -> PermissionDecision? {
        Self.decision(
            toolName: toolName,
            input: input,
            permissionMode: permissionMode,
            proposedMode: StartSessionCall.proposalID(input).flatMap(proposalPermissionMode),
            showsBypassPermissions: AppSettings.shared.showsBypassPermissions
        )
    }

    /// How to answer `can_use_tool`, or nil to ask the user. Only Plume's own
    /// tools get an answer. The CLI asks even in plan mode, where starting a
    /// session or offering one is refused; a proposal starts nothing, so plan
    /// mode allows it.
    /// In manual mode, or a mode Plume does not recognize (`nil`), a call
    /// that starts a session now asks like any other action; everything else
    /// acts only inside Plume and is allowed. In any mode, a start that would
    /// give the child bypass its parent lacks asks too. `proposedMode` is the
    /// mode a start by `proposal_id` launches with, from the stored proposal.
    nonisolated static func decision(
        toolName: String,
        input: [String: JSONValue],
        permissionMode: PermissionMode?,
        proposedMode: PermissionMode? = nil,
        showsBypassPermissions: Bool
    ) -> PermissionDecision? {
        guard isPlumeTool(toolName) else { return nil }
        if toolName == PlumeMCPTool.startSession.qualifiedName {
            let startsNow = !StartSessionCall.isProposal(input)
            if permissionMode == .plan, startsNow || StartSessionCall.isOffer(input) {
                return .deny(message: ChildSessionError.parentInPlanMode.message)
            }
            if permissionMode == .manual || permissionMode == nil, startsNow {
                return nil
            }
            let requested = StartSessionCall.proposalID(input) == nil
                ? ChildSessionPermissions.requested(in: input)
                : proposedMode
            if startsNow, ChildSessionPermissions.needsApproval(
                requested: requested, parent: permissionMode, showsBypassPermissions: showsBypassPermissions
            ) {
                return nil
            }
        }
        return .allow(updatedInput: input)
    }

    /// The reply to `message`, or nil for a notification, which takes none.
    func handle(_ message: JSONValue) async -> JSONValue? {
        guard let object = message.objectValue, let method = object["method"]?.stringValue else {
            return Self.error(id: message.objectValue?["id"] ?? .null, code: -32600, message: "Invalid request")
        }
        let params = object["params"]?.objectValue ?? [:]
        guard let id = object["id"] else {
            if method == "notifications/cancelled", let requestID = params["requestId"] {
                inFlight[Self.key(requestID)]?.cancel()
            }
            return nil
        }
        switch method {
        case "initialize":
            return Self.result(id: id, initializeResult(params: params))
        case "tools/list":
            let currentRole = role()
            return Self.result(
                id: id,
                .object([
                    "tools": .array(currentRole.tools.map {
                        Self.definition(
                            $0,
                            role: currentRole,
                            parentProvider: parentProvider,
                            eagerForAntigravity: eagerForAntigravity
                        )
                    })
                ])
            )
        case "tools/call":
            return await callResult(id: id, params: params)
        case "ping":
            return Self.result(id: id, .object([:]))
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    /// Cancels every call still running, for a process that has gone. Only an
    /// offer waits long enough to notice.
    func cancelAllCalls() {
        for running in inFlight.values { running.cancel() }
    }

    private static func key(_ id: JSONValue) -> String {
        switch id {
        case .string(let text): "s:\(text)"
        case .number(let number): "n:\(number)"
        default: "?"
        }
    }

    /// An `mcp_message` for a server this session does not serve.
    nonisolated static func unknownServerReply(to message: JSONValue?, named server: String?) -> JSONValue? {
        guard let id = message?.objectValue?["id"] else { return nil }
        return error(id: id, code: -32601, message: "No MCP server named \(server ?? "(none)")")
    }

    private func initializeResult(params: [String: JSONValue]) -> JSONValue {
        let instructions = parentProvider == .antigravity
            ? ChildSessionFormats.antigravityInstructions(for: role())
            : ChildSessionFormats.instructions(for: role())
        return .object([
            "protocolVersion": params["protocolVersion"] ?? .string(Self.protocolVersion),
            "capabilities": .object(["tools": .object([:])]),
            "serverInfo": .object(["name": .string(name), "version": .string("1")]),
            "instructions": .string(instructions)
        ])
    }

    private func callResult(id: JSONValue, params: [String: JSONValue]) async -> JSONValue {
        let name = params["name"]?.stringValue ?? ""
        guard let tool = PlumeMCPTool(rawValue: name) else {
            return Self.error(id: id, code: -32602, message: "Unknown tool: \(name)")
        }
        let result: ToolResult
        if role().tools.contains(tool) {
            let meta = params["_meta"]?.objectValue
            let rawToolUseID = meta?["claudecode/toolUseId"]?.stringValue
                ?? meta?["toolCallId"]?.stringValue
            let toolUseID = rawToolUseID ?? (eagerForAntigravity ? "antigravity-mcp-\(UUID().uuidString)" : nil)
            let call = ToolCall(
                tool: tool,
                arguments: params["arguments"]?.objectValue ?? [:],
                toolUseID: toolUseID
            )
            let running = Task { await callTool(call) }
            let key = Self.key(id)
            inFlight[key] = running
            result = await running.value
            inFlight[key] = nil
        } else {
            result = .failure("\(tool.rawValue) is not available here. A subagent can only message its parent.")
        }
        var payload: [String: JSONValue] = [
            "content": .array([.object(["type": .string("text"), "text": .string(result.text)])])
        ]
        if result.isError { payload["isError"] = .bool(true) }
        return Self.result(id: id, .object(payload))
    }

    private static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    nonisolated private static func error(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object(["code": .number(Double(code)), "message": .string(message)])
        ])
    }

    private static func definition(
        _ tool: PlumeMCPTool,
        role: Role,
        parentProvider: AgentProviderKind,
        eagerForAntigravity: Bool
    ) -> JSONValue {
        var fields: [String: JSONValue] = [
            "name": .string(tool.rawValue),
            "description": .string(ChildSessionFormats.description(of: tool, role: role)),
            "inputSchema": ChildSessionFormats.inputSchema(of: tool, role: role, parentProvider: parentProvider)
        ]
        if eagerForAntigravity {
            fields["_meta"] = .object(["antigravity/alwaysLoad": .bool(true)])
        }
        return .object(fields)
    }
}
