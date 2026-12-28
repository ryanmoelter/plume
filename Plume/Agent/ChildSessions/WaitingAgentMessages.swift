import Foundation
import Observation

/// A note from another agent, or from Plume, that waits in Plume and has
/// reached no session yet.
nonisolated struct WaitingAgentMessage: Identifiable, Equatable {
    enum Kind: Equatable {
        /// What another agent wrote, a child session's turn report included.
        /// `sender` is nil when the message names none.
        case message(sender: Sender?)
        /// What happened to another session, or to a message, in Plume's words.
        case event(SideSessionEvent.Kind, sender: Sender?)
        case quotaAlert
    }

    struct Sender: Equatable {
        /// Any text the sender's title holds, so a view must never let it
        /// pass for the relation.
        let name: String
        var relation: Relation?

        /// Puts the relation first, where a name can't imitate it.
        var accessibilityLabel: String {
            "From \(relation?.noun ?? "another session"), named “\(name)”"
        }
    }

    enum Relation: Equatable {
        case parent
        case childSession

        var noun: String {
            switch self {
            case .parent: "parent"
            case .childSession: "child session"
            }
        }

        var title: String {
            switch self {
            case .parent: "Parent"
            case .childSession: "Child session"
            }
        }

        var symbol: String {
            switch self {
            case .parent: "arrow.turn.left.up"
            case .childSession: "arrow.turn.down.right"
            }
        }
    }

    /// What sends it.
    enum Timing: Equatable {
        case whenAgentIsFree
        /// A child session's report also waits for the other children, which
        /// can be long after the agent is free.
        case whenChildSessionsAreFree
        case withNextMessage
        /// Approving a plan with no feedback carries nothing.
        case withPlanFeedback

        var caption: String {
            switch self {
            case .whenAgentIsFree: "Sends when the agent is free"
            case .whenChildSessionsAreFree: "Sends when the agent and its child sessions are free"
            case .withNextMessage: "Sends with your next message"
            case .withPlanFeedback: "Sends with your next message or plan feedback"
            }
        }
    }

    let id: UUID
    let kind: Kind
    /// All of it, since removing the message discards all of it.
    let text: String
    let timing: Timing
    var isRemovable = true

    /// Nothing wakes the agent while a plan waits.
    func timing(awaitingPlanAnswer: Bool) -> Timing {
        awaitingPlanAnswer ? .withPlanFeedback : timing
    }
}

/// What waits for each tab, for its chat to show.
@MainActor
@Observable
final class WaitingAgentMessages {
    private(set) var byTab: [UUID: [WaitingAgentMessage]] = [:]

    func update(from policies: [UUID: ChildSessionWakePolicy]) {
        let waiting = policies.compactMapValues { policy in
            let messages = policy.waitingMessages
            return messages.isEmpty ? nil : messages
        }
        if waiting != byTab { byTab = waiting }
    }
}

nonisolated extension ChildSessionWakePolicy {
    /// In the order one turn delivers them: the held, then those that wake.
    var waitingMessages: [WaitingAgentMessage] {
        (held + waking).compactMap { WaitingAgentMessage($0, timing: $0.needsUser ? .withNextMessage : timing) }
    }

    /// The same for every note but those that need the user, because whatever
    /// starts the turn takes all the others.
    private var timing: WaitingAgentMessage.Timing {
        if isInterrupted || waking.isEmpty { return .withNextMessage }
        return waking.contains { $0.kind != .turnReport } ? .whenAgentIsFree : .whenChildSessionsAreFree
    }
}

nonisolated extension WaitingAgentMessage {
    /// Nil for a note with no `waitingID`.
    init?(_ note: ChildSessionWakePolicy.Note, timing: Timing) {
        guard let id = note.waitingID else { return nil }
        self.id = id
        self.timing = timing
        isRemovable = note.isRemovable
        guard let event = ChildSessionFormats.events(inNotes: note.text).first else {
            (kind, text) = (.message(sender: nil), note.text)
            return
        }
        let text = AgentPeerLink.messageText(of: event)
        self.text = switch event.kind {
        case .messageRemoved: event.sentence
        default: text.isEmpty ? AgentPeerLink.eventText(event.kind) : text
        }
        kind = switch event.kind {
        case .quotaAlert: .quotaAlert
        case .turnFinished, .message: text.isEmpty ? .event(event.kind, sender: Self.sender(of: event)) : .message(sender: Self.sender(of: event))
        case .proposalStarted, .offerStarted: .event(event.kind, sender: Self.sender(of: event))
        // The line names the session itself.
        case .messageRemoved, .other: .event(event.kind, sender: nil)
        }
    }

    private static func sender(of event: SideSessionEvent) -> Sender? {
        guard event.isFromSession, let name = event.displayName else { return nil }
        let relation: Relation? = event.fromUnrelated ? nil : event.fromParent ? .parent : .childSession
        return Sender(name: name, relation: relation)
    }
}
