import Foundation

/// Reaches a headless tab's session with text Plume writes, whichever
/// provider runs it. The text may speak for another session, or for no one
/// when `origin` is nil.
///
/// It decides nothing about timing: a caller that must not wake an
/// interrupted tab goes through `ChildSessionCoordinator.deliver`.
@MainActor
enum HostMessageDelivery {
    /// Submits to the tab's running session, or resumes its conversation
    /// first. `carried` goes in front, in the same turn. False when nothing
    /// could take it.
    @discardableResult
    static func submit(
        _ text: String, display: String, origin: HostMessageOrigin? = nil, carrying carried: HostMessage? = nil,
        to tab: TaskTab, in task: WorkTask
    ) -> Bool {
        guard canReach(tab) else { return false }
        let session: any AgentSession
        if let running = runningSession(of: tab) {
            session = running
        } else {
            guard let resumed = AgentLauncher.relaunchHeadless(task: task, tab: tab), !resumed.hasExited
            else { return false }
            session = resumed
        }
        let message = HostMessage(display: [.text(display)], wire: [.text(text)], origin: origin)
        submit([carried, message].compactMap(\.self), to: session)
        return true
    }

    /// Submits `messages` as one turn.
    static func submit(_ messages: [HostMessage], to session: any AgentSession) {
        let message = QueuedMessage(parts: messages.map { .host($0) })
        if let session = session as? HeadlessSession {
            session.submit(message)
        } else if let session = session as? CodexSession {
            session.submit(message)
        } else if let session = session as? AntigravitySession {
            session.submit(message)
        }
    }

    /// Whether the tab runs a session, or has a conversation to resume.
    static func canReach(_ tab: TaskTab) -> Bool {
        guard tab.transport == .headless else { return false }
        return runningSession(of: tab) != nil || tab.agentSessionID?.isEmpty == false
    }

    static func isWorking(_ tab: TaskTab) -> Bool {
        let session = AgentSessionManager.shared.existingSession(for: tab.id)
        return session?.isWorking == true
            || (session as? CodexSession)?.hasPendingParentBrief == true
            || (session as? AntigravitySession)?.hasPendingParentBrief == true
    }

    private static func runningSession(of tab: TaskTab) -> (any AgentSession)? {
        guard let session = AgentSessionManager.shared.existingSession(for: tab.id), !session.hasExited else { return nil }
        return session
    }
}
