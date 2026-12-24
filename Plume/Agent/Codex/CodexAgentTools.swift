import Foundation

/// `plume agent` and `plume quota watch` as Codex dynamic tools. The work and
/// its wording are `CLICommandHandler`'s; the caller is the tab the session
/// belongs to. `docs/codex-protocol.md` is the reference.
@MainActor
struct CodexAgentTools {
    let tab: TaskTab
    var handler: CLICommandHandler = .shared

    nonisolated enum Call: Equatable {
        case list
        case message(to: String, text: String, quiet: Bool)
        case watchQuota(thresholds: [Int]?, quiet: Bool)
        case unwatchQuota
    }

    nonisolated struct Refusal: Error, Equatable {
        let message: String
    }

    /// What decides whether the calling agent may message without asking.
    nonisolated struct CallerSettings: Equatable {
        var profile: String?
        var approvalPolicy: JSONValue?
        var approvalsReviewer: String?
        var isPlanning = false
    }

    /// In order of strictness.
    nonisolated enum Gate: Int, Comparable {
        case allow
        /// Allowed, unless the recipient may do more than the sender.
        case allowToLimitedAgent
        case ask
        case refuse

        static func < (one: Gate, other: Gate) -> Bool { one.rawValue < other.rawValue }
    }

    enum Decision {
        case run(Call)
        case ask(Approval)
        case refuse(String)
    }

    /// A message that waits for the user.
    struct Approval {
        /// What runs once the user allows it.
        var call: Call
        /// What an allowed call answers instead of running.
        var refusal: String?
        var description: String?
        /// Why the user is asked, when their settings alone don't say.
        var reason: String?
        let title = "Message another agent"
        let declinedText = "The user declined to send this message."
    }

    // MARK: - Definitions

    /// A subagent's CLI commands act for the agent that started it, which owns the quota watch.
    private var tools: [CodexAgentTool] {
        tab.isPlumeSubagent ? [.listAgents, .messageAgent] : CodexAgentTool.allCases
    }

    var definitions: [JSONValue] {
        tools.map { tool in
            .object([
                "type": .string("function"),
                "name": .string(tool.rawValue),
                "description": .string(description(of: tool)),
                "inputSchema": Self.inputSchema(of: tool)
            ])
        }
    }

    private func description(of tool: CodexAgentTool) -> String {
        switch tool {
        case .listAgents:
            "List the agents open in Plume, in every task: ID, name, provider, status and task. "
                + (tab.isPlumeSubagent ? "A * marks the agent that started you." : "A * marks you.")
        case .messageAgent:
            "Send text to another agent open in Plume, whatever its provider or task. Use it when the user asks you to, or when that agent needs a fact to do its work. Each message starts a turn there, which costs quota, so send no greetings or progress reports, and write text that stands alone. The result says whether it was sent, queued or held. Don't wait or poll: an answer arrives as a message of its own. "
                + (tab.isPlumeSubagent
                    ? "The message is from the agent that started you, which gets any answer. To reach that agent itself, use plume_send_message."
                    : "For a session you started, or the one that started you, use plume_send_message.")
        case .watchQuota:
            "Get a message as the quota this tab runs on is used up. Call it before long or unattended work. The watch ends when the shortest usage window resets. Calling it again replaces its settings."
        case .unwatchQuota:
            "Stop this tab's quota alerts, and drop any you haven't read."
        }
    }

    private static func inputSchema(of tool: CodexAgentTool) -> JSONValue {
        switch tool {
        case .listAgents, .unwatchQuota:
            ChildSessionFormats.schema(required: [], properties: [:])
        case .messageAgent:
            ChildSessionFormats.schema(required: ["to", "text"], properties: [
                "to": ChildSessionFormats.string("The agent's ID from plume_list_agents, or its whole name. Use the ID when several agents share the name."),
                "text": ChildSessionFormats.string("The message. The other agent can't see this conversation."),
                "quiet": ChildSessionFormats.boolean("Hold the message for that agent's next turn instead of starting one now.")
            ])
        case .watchQuota:
            ChildSessionFormats.schema(required: [], properties: [
                "at": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("integer"), "minimum": .number(1), "maximum": .number(100)]),
                    "minItems": .number(1),
                    "description": .string("Percentages used to alert at, such as [70, 90]. Omit for \(defaultLevels).")
                ]),
                "quiet": ChildSessionFormats.boolean("Never start a turn for an alert. If you are idle, it comes with your next one.")
            ])
        }
    }

    private static var defaultLevels: String {
        QuotaWatch.defaultThresholds.sorted().map(String.init).joined(separator: ", ")
    }

    // MARK: - Calls

    func tool(_ params: JSONValue) -> CodexAgentTool? {
        guard params["namespace"] == nil || params["namespace"] == .null else { return nil }
        return params["tool"]?.stringValue.flatMap(CodexAgentTool.init(rawValue:))
    }

    func parse(_ tool: CodexAgentTool, _ arguments: JSONValue?) -> Result<Call, Refusal> {
        guard tools.contains(tool) else { return .failure(.init(message: QuotaWatchCommand.subagentRefusal)) }
        let arguments = (arguments?.objectValue ?? [:]).filter { $0.value != .null }
        let known: Set<String> = switch tool {
        case .listAgents, .unwatchQuota: []
        case .messageAgent: ["to", "text", "quiet"]
        case .watchQuota: ["at", "quiet"]
        }
        if let extra = arguments.keys.sorted().first(where: { !known.contains($0) }) {
            return .failure(.init(message: "unexpected argument '\(extra)'"))
        }
        if let quiet = arguments["quiet"], quiet.boolValue == nil {
            return .failure(.init(message: "quiet takes true or false"))
        }
        let quiet = arguments["quiet"]?.boolValue ?? false
        switch tool {
        case .listAgents:
            return .success(.list)
        case .messageAgent:
            let to = arguments["to"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let text = arguments["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let missing = CLIRequest.MessageAgent.missing(to: to, text: text) { return .failure(.init(message: missing)) }
            return .success(.message(to: to, text: text, quiet: quiet))
        case .watchQuota:
            guard let at = arguments["at"] else { return .success(.watchQuota(thresholds: nil, quiet: quiet)) }
            guard let thresholds = QuotaWatchCommand.thresholds((at.arrayValue ?? []).map(Self.wholeNumber)) else {
                return .failure(.init(message: "at takes percentages from 1 to 100, such as [70, 90]"))
            }
            return .success(.watchQuota(thresholds: thresholds, quiet: quiet))
        case .unwatchQuota:
            return .success(.unwatchQuota)
        }
    }

    private static func wholeNumber(_ value: JSONValue) -> Int? {
        guard case .number(let number) = value else { return nil }
        return Int(exactly: number)
    }

    func run(_ approval: Approval) -> PlumeMCPServer.ToolResult {
        approval.refusal.map { .failure($0) } ?? run(approval.call)
    }

    func run(_ call: Call) -> PlumeMCPServer.ToolResult {
        guard tab.isSessionOpen else { return .failure("This session's tab is closed.") }
        let tabID = tab.cliTabID
        let response: CLIResponse
        let text: String?
        switch call {
        case .list:
            response = handler.listAgents(.init(tabID: tabID))
            text = response.agents.map(AgentListText.text)
        case .message(let to, let message, let quiet):
            response = handler.messageAgent(.init(tabID: tabID, to: to, text: message, quiet: quiet), surface: .codexTool)
            text = response.agentReceipt?.text(for: .codexTool)
        case .watchQuota(let thresholds, let quiet):
            response = handler.watchQuota(.init(tabID: tabID, thresholds: thresholds, quiet: quiet))
            text = response.quotaWatch?.text()
        case .unwatchQuota:
            response = handler.unwatchQuota(.init(tabID: tabID))
            text = response.endedQuotaWatch.map(QuotaWatchCommand.endedText(wasWatching:))
        }
        guard response.ok, let text else { return .failure(response.error ?? "Plume returned no answer") }
        return .success(text)
    }

    // MARK: - Approval

    /// Only a message can ask. The other tools read a list, or change nothing
    /// but the caller's own quota alerts.
    func decide(_ call: Call, running: CallerSettings?, selected: CallerSettings) -> Decision {
        guard case .message(let to, let text, let quiet) = call else { return .run(call) }
        switch Self.messageGate(running: running, selected: selected) {
        case .allow:
            return .run(call)
        case .allowToLimitedAgent:
            // With no agent to reach, running the call only answers why.
            guard case .success(let recipient) = handler.messageRecipient(to),
                  AgentMessaging.Obstacle(of: recipient) == nil
            else { return .run(call) }
            guard let reason = Self.reasonToAsk(RecipientAccess(of: recipient), of: recipient) else {
                return .run(.message(to: recipient.id.uuidString, text: text, quiet: quiet))
            }
            var approval = approval(to: recipient.id.uuidString, text: text, quiet: quiet)
            approval.reason = reason
            return .ask(approval)
        case .ask:
            return .ask(approval(to: to, text: text, quiet: quiet))
        case .refuse:
            return .refuse("Codex's approval policy doesn't let this agent ask to leave its sandbox, and this tool needs that approval. Only the user can change it.")
        }
    }

    /// The stricter of the running turn's settings and the selected ones, so a
    /// change counts mid-turn. `running` is nil for a turn Plume didn't start.
    nonisolated static func messageGate(running: CallerSettings?, selected: CallerSettings) -> Gate {
        max(messageGate(running ?? .init(approvalPolicy: selected.approvalPolicy)), messageGate(selected))
    }

    /// Codex never reviews a client's tools. Its `auto_review` setting only
    /// tells Plume that the user doesn't want to approve each action.
    nonisolated private static func messageGate(_ settings: CallerSettings) -> Gate {
        let policy = settings.approvalPolicy
        let granular = policy?["granular"]
        if settings.profile == AgentPermissionPreset.codexDangerFullAccess.id {
            return ["on-request", "never"].contains(policy?.stringValue) || granular != nil ? .allow : .ask
        }
        if policy?.stringValue == "never" || granular?["sandbox_approval"] == .bool(false) { return .refuse }
        let mayAsk = policy?.stringValue == "on-request" || granular?["sandbox_approval"] == .bool(true)
        guard settings.profile == AgentPermissionPreset.codexWorkspace.id, mayAsk,
              settings.approvalsReviewer == "auto_review", !settings.isPlanning
        else { return .ask }
        return .allowToLimitedAgent
    }

    private static func reasonToAsk(_ access: RecipientAccess, of recipient: TaskTab) -> String? {
        let name = "“\(TitleStore.shared.chipTitle(for: recipient))”"
        switch access {
        case .limited:
            return nil
        case .unrestricted:
            let mode = recipient.provider == .codex
                ? AgentPermissionPreset.codexDangerFullAccess.label : PermissionMode.bypassPermissions.label
            return "Plume asks because \(name) is in \(mode), so it can act on this message without asking you."
        case .unknown:
            return "Plume asks because it can't tell what \(name) may do without asking you."
        }
    }

    private func approval(to: String, text: String, quiet: Bool) -> Approval {
        // Decided now, because a name could mean another agent by the time the user answers.
        switch handler.messageRecipient(to) {
        case .success(let recipient):
            let task = recipient.task.map { ", in the task “\(TitleStore.shared.displayTitle(for: $0))”" } ?? ""
            return .init(
                call: .message(to: recipient.id.uuidString, text: text, quiet: quiet),
                description: "To “\(TitleStore.shared.chipTitle(for: recipient))”\(task)"
            )
        case .failure(let refusal):
            return .init(
                call: .message(to: to, text: text, quiet: quiet),
                refusal: refusal.message(for: .codexTool),
                description: "No single open agent matches this name or ID, so nothing will be sent."
            )
        }
    }
}
