import Foundation
import Observation

/// A message from another agent, or a quota alert, that waits in Plume and
/// has reached no session yet.
struct WaitingAgentMessage: Identifiable, Equatable {
    let id: UUID
    let text: String
    /// Whether it waits for the user's next message rather than for a turn
    /// to end.
    let isHeld: Bool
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

extension ChildSessionWakePolicy {
    /// In the order they go out: those a turn's end delivers, then the held.
    var waitingMessages: [WaitingAgentMessage] {
        func messages(_ notes: [Note], isHeld: Bool) -> [WaitingAgentMessage] {
            notes.compactMap { note in
                note.waitingID.map {
                    .init(id: $0, text: ChildSessionFormats.summary(ofNotes: note.text), isHeld: isHeld)
                }
            }
        }
        return messages(waking, isHeld: isInterrupted) + messages(held, isHeld: true)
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
