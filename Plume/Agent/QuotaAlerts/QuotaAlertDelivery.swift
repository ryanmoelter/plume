import Foundation

struct QuotaAlertBeingDelivered {
    let note: ChildSessionWakePolicy.Note
    var isQuiet: Bool
}

extension ChildSessionCoordinator {
    /// Reaches a working agent after its current tool call where the provider
    /// allows it, and leaves the user's queue alone. Everything else waits
    /// and wakes as `deliver` decides. A quiet alert starts no turn.
    ///
    /// `withdrawQuotaAlerts` reaches the alert from the moment this returns.
    func deliverQuotaAlert(_ note: ChildSessionWakePolicy.Note, to tab: TaskTab, isQuiet: Bool) -> Task<Void, Never> {
        let tabID = tab.id
        quotaAlertsBeingDelivered[tabID, default: []].append(.init(note: note, isQuiet: isQuiet))
        return Task {
            guard let alert = takeAlertBeingDelivered(note, to: tabID), QuotaWatchCoordinator.canWatch(tab) else { return }
            deliverQuotaAlertNow(note, to: tab, isQuiet: alert.isQuiet)
        }
    }

    /// Nil once the watch has ended or a newer alert has replaced it.
    private func takeAlertBeingDelivered(_ note: ChildSessionWakePolicy.Note, to tabID: UUID) -> QuotaAlertBeingDelivered? {
        guard var alerts = quotaAlertsBeingDelivered[tabID], let index = alerts.firstIndex(where: { $0.note == note })
        else { return nil }
        let alert = alerts.remove(at: index)
        quotaAlertsBeingDelivered[tabID] = alerts.isEmpty ? nil : alerts
        return alert
    }

    private func deliverQuotaAlertNow(_ note: ChildSessionWakePolicy.Note, to tab: TaskTab, isQuiet: Bool) {
        if HostMessageDelivery.isWorking(tab) {
            let message = HostMessage(notes: [note], wakes: !isQuiet)
            let session = AgentSessionManager.shared.existingSession(for: tab.id)
            // Antigravity takes nothing into a running prompt.
            if let claude = session as? HeadlessSession {
                if claude.steer(message) { return }
            } else if let codex = session as? CodexSession {
                if codex.steerAfterToolCall(message) { return }
            }
        }
        // The policy forgets an interrupt when Plume quits; the status does not.
        let isInterrupted = StatusEngine.shared.ownStatus(forTab: tab.id) == .interrupted
        deliver(note, to: tab, wakes: !isQuiet && !isInterrupted && HostMessageDelivery.canReach(tab))
    }
}
