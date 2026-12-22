import Foundation

/// The other agent in a message between agents, as the row beside the
/// message's bubble names it.
///
/// It holds only what the transcript says, so a piece's cache key stays put
/// while the other agent's status changes. `AgentPeerRow` looks the agent up
/// when it draws.
nonisolated struct AgentPeerLink: Equatable {
    enum Direction: Equatable {
        /// This agent sent the message.
        case to
        /// The other agent sent it.
        case from
    }

    enum Peer: Equatable {
        /// One of this session's subagents, by id or by the description it
        /// was spawned with. Nil when the message did not say which.
        case subagent(String?)
        /// A Plume session, by session id or `"parent"`. `isParent` is nil
        /// when only the session's own tab can tell.
        case session(String?, isParent: Bool?)
        /// A Plume session that messaged this one without being its parent
        /// or its child.
        case unrelatedSession(String?)
        /// A session Plume cannot reach, such as a Claude Code Desktop peer.
        case unknown
    }

    var direction: Direction
    var peer: Peer
    /// What to call the other agent when it cannot be looked up.
    var name: String?
    /// What the other agent did, for a message it sent: "Finished a turn".
    var event: String?
    /// Whether a bubble sits against the row, which the connector joins.
    var joinsMessage = true

    /// The parent's row sits above the message and a child's below it,
    /// whichever way the message travels. Any other agent's row sits where
    /// the message starts from: above a message received, below one sent.
    ///
    /// A message sent to a Plume session that is neither parent nor child
    /// reads as one to a child, since only its tab can tell the two apart
    /// and a piece's place can't wait on that. One received says so itself.
    var sitsAbove: Bool {
        switch peer {
        case .session(let id, let isParent): isParent ?? (id == Self.parentAlias)
        case .subagent: false
        case .unrelatedSession, .unknown: direction == .from
        }
    }

    /// "To subagent", "From parent". A session that is neither this one's
    /// parent nor its child reads as another session.
    func relation(isParent: Bool? = nil, isRelated: Bool = true) -> String {
        (direction == .to ? "To " : "From ") + relationNoun(isParent: isParent, isRelated: isRelated)
    }

    func relationNoun(isParent: Bool? = nil, isRelated: Bool = true) -> String {
        switch peer {
        case .subagent: "subagent"
        case .session(let id, let known):
            !isRelated ? "another session"
                : (isParent ?? known ?? (id == Self.parentAlias)) ? "parent" : "child session"
        case .unrelatedSession, .unknown: "another session"
        }
    }

    static let parentAlias = "parent"

    /// The row's title when the other agent cannot be looked up. A session
    /// is named by its id, which no one should read.
    var fallbackTitle: String {
        if let name { return name }
        switch peer {
        case .subagent: return "A subagent"
        case .session, .unrelatedSession: return "Another session"
        case .unknown: return "Another agent"
        }
    }

    /// A message sent through one of the send tools.
    init(sending send: AgentMessageSend) {
        direction = .to
        switch send.channel {
        case .subagent: peer = .subagent(send.to)
        case .session: peer = .session(send.to, isParent: send.to == Self.parentAlias ? true : nil)
        }
        name = send.channel == .subagent ? send.to.trimmedNonEmpty : send.recipientName?.trimmedNonEmpty
    }

    /// A message another agent sent, from the block that carries it. Nil for
    /// any other injected content, and for a `.other` note: its text is
    /// written for the model, so it draws as one line instead.
    init?(receiving kind: InjectedContent) {
        direction = .from
        switch kind {
        case .agentMessage(let name, let subagentID):
            let id = subagentID?.trimmedNonEmpty
            peer = subagentID == nil ? .unknown : .subagent(id)
            self.name = name ?? id
            event = "Message"
        case .sideSessionEvent(let event) where event.isFromSession:
            peer = event.fromUnrelated ? .unrelatedSession(event.sessionID) : .session(event.sessionID, isParent: event.fromParent)
            name = event.displayName
            self.event = Self.eventText(event.kind)
            joinsMessage = !Self.messageText(of: event).isEmpty
        default:
            return nil
        }
    }

    init(direction: Direction, peer: Peer, name: String? = nil, event: String? = nil, joinsMessage: Bool = true) {
        self.direction = direction
        self.peer = peer
        self.name = name
        self.event = event
        self.joinsMessage = joinsMessage
    }

    /// The note's text as markdown. A turn's report arrives on one line, its
    /// line breaks written as `ChildSessionFormats.newlineMark`.
    static func messageText(of event: SideSessionEvent) -> String {
        event.text
            .replacingOccurrences(of: String(ChildSessionFormats.newlineMark), with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func eventText(_ kind: SideSessionEvent.Kind) -> String {
        switch kind {
        case .turnFinished: "Finished a turn"
        case .message: "Message"
        case .proposalStarted: "Started from its proposal"
        case .offerStarted: "Started from its offer"
        case .quotaAlert, .other: "Update"
        }
    }
}
