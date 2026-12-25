import Foundation

/// The dynamic tools that stand in for `plume agent` and `plume quota watch`
/// in a Codex tab, whose sandbox blocks the CLI's socket.
nonisolated enum CodexAgentTool: String, CaseIterable, Sendable {
    case listAgents = "plume_list_agents"
    case messageAgent = "plume_message_agent"
    case watchQuota = "plume_watch_quota"
    case unwatchQuota = "plume_unwatch_quota"
}

/// Which of the two an answer is worded for.
nonisolated enum AgentCommandSurface: Sendable {
    case commandLine
    case codexTool

    var listAgents: String {
        switch self {
        case .commandLine: "run 'plume agent list'"
        case .codexTool: "call \(CodexAgentTool.listAgents.rawValue)"
        }
    }

    var quietOption: String {
        switch self {
        case .commandLine: "--quiet"
        case .codexTool: "quiet"
        }
    }
}
