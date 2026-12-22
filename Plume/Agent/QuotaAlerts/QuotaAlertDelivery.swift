import Foundation

extension ChildSessionCoordinator {
    /// Reaches a working agent after its current tool call where the provider
    /// allows it, and leaves the user's queue alone. Everything else waits
    /// and wakes as `deliver` decides. A quiet alert starts no turn.
    func deliverQuotaAlert(_ note: ChildSessionWakePolicy.Note, to tab: TaskTab, isQuiet: Bool) async {
        if HostMessageDelivery.isWorking(tab) {
            let message = HostMessage(
                display: [.text(ChildSessionFormats.summary(ofNotes: note.text))],
                wire: [.text(note.text)],
                origin: .outsideNotes([note])
            )
            let session = AgentSessionManager.shared.existingSession(for: tab.id)
            // Antigravity takes nothing into a running prompt.
            if let claude = session as? HeadlessSession {
                if claude.steer(message, startsNoTurn: isQuiet) { return }
            } else if let codex = session as? CodexSession {
                if await codex.steer(message) { return }
            }
        }
        // The watch may have ended while Codex answered.
        guard tab.isSessionOpen, QuotaWatchCoordinator.canWatch(tab) else { return }
        // The policy forgets an interrupt when Plume quits; the status does not.
        let isInterrupted = StatusEngine.shared.ownStatus(forTab: tab.id) == .interrupted
        deliver(note, to: tab, wakes: !isQuiet && !isInterrupted && HostMessageDelivery.canReach(tab))
    }
}
