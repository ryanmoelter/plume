import Foundation

/// The markdown a block draws as selectable prose in the chat, which is
/// what find searches. `ChatPieceSplitter` builds its pieces from these
/// texts, and the conversation search index stores them, off the main actor.
nonisolated enum ChatBlockProse {
    /// Nil for a block that draws no prose. A send the turn is parked on
    /// draws as a plain tool call row, which only the live chat can tell,
    /// so this keeps its text.
    static func markdown(of block: ChatBlock) -> String? {
        switch block {
        case .markdown(let text):
            return text
        case .toolCall(let call):
            return call.deliveredSend?.message
        case .injected(let kind, let text):
            if let command = kind.slashCommandLine { return command.line }
            guard let link = AgentPeerLink(receiving: kind), link.joinsMessage else { return nil }
            return receivedText(of: kind, text)
        case .thinking, .notice, .image:
            return nil
        }
    }

    /// Another agent's message, as its bubble shows it.
    static func receivedText(of kind: InjectedContent, _ text: String) -> String {
        if case .sideSessionEvent(let event) = kind { return AgentPeerLink.messageText(of: event) }
        return kind.bodyText(text)
    }
}
