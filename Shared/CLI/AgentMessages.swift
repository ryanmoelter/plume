import Foundation

/// An open agent tab, as `plume agent list` reports it.
nonisolated struct AgentListing: Codable, Equatable, Sendable {
    /// Its tab's ID, which `plume agent message` accepts in place of the name.
    var id: UUID
    /// What its tab shows. Not unique.
    var name: String
    /// An `AgentProviderKind` raw value.
    var provider: String
    var task: String
    var taskID: UUID
    /// A `TaskStatus` raw value.
    var status: String
    /// `status` as Plume words it.
    var statusLabel: String
    var isCaller: Bool
    var canReceive: Bool
    /// Why it can't, when `canReceive` is false.
    var reason: String?

    static let isCallerReason = "it is this agent"
}

/// How a message reached its recipient.
nonisolated enum AgentDeliveryState: String, Codable, Sendable {
    case sent
    /// It goes out within seconds, with others that arrive by then.
    case soon
    /// Until the running turn ends.
    case queued
    /// Until the recipient's next turn, which nothing starts on its behalf.
    case held
}

/// Why a held message starts no turn.
nonisolated enum AgentHoldReason: String, Codable, Sendable {
    case stoppedByUser
    case planAwaitsAnswer
    case quiet
}

nonisolated struct AgentMessageReceipt: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var delivery: AgentDeliveryState
    /// Nil unless `delivery` is `held`, or when Plume can't tell why it is.
    var holdReason: AgentHoldReason?
    /// Whether it waits for the user's own message, because the recipient may
    /// act without asking them. Not an `AgentHoldReason`, which an older
    /// `plume` would fail to decode.
    var needsUser: Bool?

    var text: String { text(for: .commandLine) }

    func text(for surface: AgentCommandSurface) -> String {
        let recipient = "\"\(name)\" (\(id.uuidString))"
        if needsUser == true {
            return "Held for \(recipient), because it may act without asking the user; it reads the message with the next one the user sends it. Don't send it again. \(Self.lostOnQuit)"
        }
        return switch delivery {
        case .sent: "Sent to \(recipient)."
        case .soon: "Sent to \(recipient); it reads the message within a few seconds."
        case .queued: "Queued for \(recipient); it reads the message when its current turn ends."
        case .held: "Held for \(recipient)\(because(surface)); it reads the message \(whenHeldIsRead). \(Self.lostOnQuit)"
        }
    }

    private static let lostOnQuit = "If Plume quits first, the message is lost."

    private var whenHeldIsRead: String {
        holdReason == .planAwaitsAnswer
            ? "with the user's feedback on the plan, or after the turn their answer starts"
            : "with its next turn, and this message doesn't start one"
    }

    /// The recipient a receipt's text names, for a chat that kept only the text.
    static func recipient(in text: String) -> (id: UUID, name: String)? {
        let pattern = /(?:Sent to|Queued for|Held for) "(.*)" \(([0-9A-F-]{36})\)/.dotMatchesNewlines()
        guard let match = text.prefixMatch(of: pattern), let id = UUID(uuidString: String(match.2)) else { return nil }
        return (id, String(match.1))
    }

    private func because(_ surface: AgentCommandSurface) -> String {
        switch holdReason {
        case .stoppedByUser: ", because the user stopped it"
        case .planAwaitsAnswer: ", because its plan waits for the user's answer"
        case .quiet: ", because you sent it with \(surface.quietOption)"
        case nil: ""
        }
    }
}

nonisolated extension CLIRequest {
    struct ListAgents: Codable, Equatable, Sendable {
        /// The calling tab, which the list marks.
        var tabID: UUID?
    }

    struct MessageAgent: Codable, Equatable, Sendable {
        /// The calling tab, whose agent the message is from.
        var tabID: UUID
        /// An agent's ID, or its name in full, in any case.
        var to: String
        var text: String
        /// Holds the text for the recipient's next turn instead of waking it.
        var quiet: Bool
        /// The calling tab's `PLUME_TAB_SECRET`. Without it the message still
        /// goes, marked unverified.
        var secret: String?

        /// What a call that names no agent or carries no text is told.
        static func missing(to: String?, text: String?) -> String? {
            if to?.isEmpty ?? true { return "an agent's name or id is required" }
            return text?.isEmpty ?? true ? "a message is required" : nil
        }
    }
}

nonisolated enum AgentListText {
    /// One line per agent: a `*` on the caller, then the ID, name, provider,
    /// status and task.
    static func text(_ agents: [AgentListing]) -> String {
        guard !agents.isEmpty else { return "No agent tabs are open" }
        return agents.map { agent in
            // The caller is marked already.
            let isReachable = agent.canReceive || agent.reason == AgentListing.isCallerReason
            let facts = [agent.name, agent.provider, agent.statusLabel, "task: \(agent.task)"]
                + (agent.isCaller ? ["this agent"] : [])
                + (isReachable ? [] : ["can't receive: \(agent.reason ?? "unavailable")"])
            return "\(agent.isCaller ? "*" : " ") \(agent.id.uuidString)  " + facts.map(oneLine).joined(separator: " · ")
        }.joined(separator: "\n")
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}

nonisolated extension CLICommandLine {
    static let agentUsage = """
        usage: plume agent list [--json]
               plume agent message <name|id> <text> [--quiet]
        """

    static func parseAgent(_ arguments: [String]) throws -> CLIInvocation {
        switch arguments.first {
        case "list": return try parseAgentList(arguments.dropFirst())
        case "message": return try parseAgentMessage(arguments.dropFirst())
        case "-h", "--help": throw CLIUsageError(message: nil, usage: agentUsage)
        default: throw CLIUsageError(message: "expected 'agent list' or 'agent message'", usage: agentUsage)
        }
    }

    private static func parseAgentList(_ arguments: ArraySlice<String>) throws -> CLIInvocation {
        var json = false
        for argument in arguments {
            switch argument {
            case "--json": json = true
            case "-h", "--help": throw CLIUsageError(message: nil, usage: agentUsage)
            default: throw CLIUsageError(message: "unexpected argument '\(argument)'", usage: agentUsage)
            }
        }
        return .agentList(json: json)
    }

    /// Message text may start with a dash, as a list does, so only a dashed
    /// argument with no space in it reads as an option. `--` ends them.
    private static func parseAgentMessage(_ arguments: ArraySlice<String>) throws -> CLIInvocation {
        var positionals: [String] = []
        var quiet = false
        var takesOptions = true
        for argument in arguments {
            guard takesOptions, argument.hasPrefix("-"), !argument.contains(where: \.isWhitespace) else {
                positionals.append(argument)
                continue
            }
            switch argument {
            case "--quiet": quiet = true
            case "--": takesOptions = false
            case "-h", "--help": throw CLIUsageError(message: nil, usage: agentUsage)
            default: throw CLIUsageError(message: "unexpected argument '\(argument)'", usage: agentUsage)
            }
        }
        positionals = positionals.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let missing = CLIRequest.MessageAgent.missing(to: positionals.first, text: positionals.dropFirst().first) {
            throw CLIUsageError(message: missing, usage: agentUsage)
        }
        guard positionals.count == 2 else {
            throw CLIUsageError(message: "too many arguments; quote the name and the message", usage: agentUsage)
        }
        return .agentMessage(to: positionals[0], text: positionals[1], quiet: quiet)
    }
}
