import Foundation

extension ChildSessionCoordinator {
    /// Reaches a working agent after its current tool call where the provider
    /// allows it, and leaves the user's queue alone. Everything else waits
    /// and wakes as `deliver` decides. A quiet alert starts no turn.
    ///
    /// `withdrawQuotaAlerts` reaches the alert from the moment this returns.
    func deliverQuotaAlert(_ note: ChildSessionWakePolicy.Note, to tab: TaskTab, isQuiet: Bool) -> Task<Void, Never> {
        let tabID = tab.id
        quotaAlertsBeingDelivered[tabID, default: []].append(note)
        return Task {
            defer { stopDelivering(note, to: tabID) }
            await deliverIfStillWanted(note, to: tab, isQuiet: isQuiet)
        }
    }

    private func isStillWanted(_ note: ChildSessionWakePolicy.Note, for tab: TaskTab) -> Bool {
        tab.isSessionOpen && QuotaWatchCoordinator.canWatch(tab) && quotaAlertsBeingDelivered[tab.id]?.contains(note) == true
    }

    private func stopDelivering(_ note: ChildSessionWakePolicy.Note, to tabID: UUID) {
        guard var notes = quotaAlertsBeingDelivered[tabID] else { return }
        if let index = notes.firstIndex(of: note) { notes.remove(at: index) }
        quotaAlertsBeingDelivered[tabID] = notes.isEmpty ? nil : notes
    }

    private func deliverIfStillWanted(_ note: ChildSessionWakePolicy.Note, to tab: TaskTab, isQuiet: Bool) async {
        guard isStillWanted(note, for: tab) else { return }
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
        // The watch may have ended, or a newer alert replaced this one, while
        // Codex answered.
        guard isStillWanted(note, for: tab) else { return }
        // The policy forgets an interrupt when Plume quits; the status does not.
        let isInterrupted = StatusEngine.shared.ownStatus(forTab: tab.id) == .interrupted
        deliver(note, to: tab, wakes: !isQuiet && !isInterrupted && HostMessageDelivery.canReach(tab))
    }
}
