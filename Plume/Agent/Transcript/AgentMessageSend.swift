import Foundation

/// A tool call that sends another agent a message: `SendMessage` to one of
/// this session's subagents, Plume's `send_message` to a child or parent
/// session, or Codex's `plume_message_agent` to any open agent.
nonisolated struct AgentMessageSend: Equatable {
    enum Channel: Equatable {
        case subagent
        case session
    }

    static let subagentToolName = "SendMessage"

    let channel: Channel
    /// A subagent's id or name, or a session id or `"parent"`, as the call
    /// wrote it.
    let to: String
    let message: String
    /// The recipient's name when the message went out, where the result says.
    var recipientName: String?

    /// `result` names the recipient by ID where the call may have used a name.
    init?(name: String, input: [String: JSONValue], result: String? = nil) {
        var messageKey = "message"
        var recipient: (id: UUID, name: String)?
        if name == Self.subagentToolName {
            channel = .subagent
        } else if PlumeMCPTool.sendMessage.matches(name) {
            channel = .session
        } else if name == CodexAgentTool.messageAgent.rawValue {
            channel = .session
            messageKey = "text"
            recipient = result.flatMap(AgentMessageReceipt.recipient(in:))
        } else {
            return nil
        }
        guard let to = input["to"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !to.isEmpty,
              let message = input[messageKey]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty
        else { return nil }
        self.to = recipient?.id.uuidString ?? to
        recipientName = recipient?.name
        self.message = message
    }

    /// Whether two sends reach the same agent, so one recipient row can
    /// stand for both.
    func sharesRecipient(with other: AgentMessageSend) -> Bool {
        channel == other.channel && to == other.to
    }
}
