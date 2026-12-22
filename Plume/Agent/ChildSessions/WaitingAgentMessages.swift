import Foundation
import Observation

/// A message from another agent, or a quota alert, that waits in Plume and
/// has reached no session yet.
nonisolated struct WaitingAgentMessage: Identifiable, Equatable {
    enum Kind: Equatable {
        /// `sender` is nil when the message names none.
        case message(sender: Sender?)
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
        /// A child session's report wakes the agent once its other children
        /// are done, which can be long after the agent is free.
        case withNextTurn
        case withNextMessage
        case withPlanAnswer

        var caption: String {
            switch self {
            case .whenAgentIsFree: "Sent when the agent is free"
            case .withNextTurn: "Sent with the agent's next turn"
            case .withNextMessage: "Sent with your next message"
            case .withPlanAnswer: "Sent with your answer to the plan"
            }
        }
    }

    let id: UUID
    let kind: Kind
    /// All of it, since removing the message discards all of it.
    let text: String
    let timing: Timing

    /// Every waiting message goes with the user's answer to a plan.
    func timing(awaitingPlanAnswer: Bool) -> Timing {
        awaitingPlanAnswer ? .withPlanAnswer : timing
    }
}

/// What waits for each tab, for its chat to show. A child session's notes are
/// left out.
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
        (held + waking).compactMap { WaitingAgentMessage($0, timing: timing) }
    }

    /// The same for every note, because whatever starts the turn takes all.
    private var timing: WaitingAgentMessage.Timing {
        if isInterrupted || waking.isEmpty { return .withNextMessage }
        return waking.contains { $0.kind != .turnReport } ? .whenAgentIsFree : .withNextTurn
    }
}

nonisolated extension WaitingAgentMessage {
    /// Nil for a child session's note, which the chat doesn't show.
    init?(_ note: ChildSessionWakePolicy.Note, timing: Timing) {
        guard let id = note.waitingID else { return nil }
        self.id = id
        self.timing = timing
        guard let event = ChildSessionFormats.events(inNotes: note.text).first else {
            (kind, text) = (.message(sender: nil), note.text)
            return
        }
        kind = event.kind == .quotaAlert ? .quotaAlert : .message(sender: Self.sender(of: event))
        text = AgentPeerLink.messageText(of: event)
    }

    private static func sender(of event: SideSessionEvent) -> Sender? {
        guard event.isFromSession, let name = event.displayName else { return nil }
        let relation: Relation? = event.fromUnrelated ? nil : event.fromParent ? .parent : .childSession
        return Sender(name: name, relation: relation)
    }
}

extension ChildSessionCoordinator {
    /// Removes a queued message for the user. The messages from other agents
    /// in it are gone for good, while a child session's notes go back to
    /// being held.
    func removeQueuedMessage(at index: Int, from session: any AgentSession, tabID: UUID) {
        let queue = AgentLauncher.queue(of: session)
        guard queue.indices.contains(index) else { return }
        let ids = queue[index].parts.hosts.waitingIDs
        session.removeQueuedMessage(at: index)
        removeWaitingMessages(ids, from: tabID)
    }

    /// `removeQueuedMessage(at:from:tabID:)` for one the CLI holds unread.
    func removeDeliveringMessage(_ message: DeliveringMessage, from session: HeadlessSession, tabID: UUID) {
        let ids = message.turn.hosts.waitingIDs
        // First, so an exit before the CLI answers can't bring them back.
        removeWaitingMessages(ids, from: tabID)
        session.withdrawDeliveringMessage(id: message.id) { [weak self] _ in
            self?.removeWaitingMessages(ids, from: tabID)
        }
    }
}

private extension [HostMessage] {
    /// The messages these show the user. A preamble's are not shown.
    var waitingIDs: Set<UUID> {
        Set(flatMap { host -> [UUID] in
            switch host.origin {
            case .notes(let notes), .outsideNotes(let notes, _): notes.compactMap(\.waitingID)
            case .preamble, .fromParent, nil: []
            }
        })
    }
}
