import Foundation

/// A tool call that sends another agent a message: `SendMessage` to one of
/// this session's subagents, or Plume's `send_message` to a child or parent
/// session.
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

    init?(name: String, input: [String: JSONValue]) {
        if name == Self.subagentToolName {
            channel = .subagent
        } else if PlumeMCPTool.sendMessage.matches(name) {
            channel = .session
        } else {
            return nil
        }
        guard let to = input["to"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !to.isEmpty,
              let message = input["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty
        else { return nil }
        self.to = to
        self.message = message
    }

    /// Whether two sends reach the same agent, so one recipient row can
    /// stand for both.
    func sharesRecipient(with other: AgentMessageSend) -> Bool {
        channel == other.channel && to == other.to
    }
}
