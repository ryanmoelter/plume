import SwiftUI

extension ChatTabView {
    /// The recovery banner explains this error. Once the process is gone,
    /// only an early stop's banner does, because its Resume reconnects; any
    /// other leaves the generic banner's Reconnect as the way out.
    func isErrorCoveredByRecovery(_ error: String) -> Bool {
        guard let session = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession
        else { return false }
        let recovery = session.turnRecovery
        if session.hasExited, recovery.reason?.isStoppedEarly != true { return false }
        return recovery.covers(error: error)
    }

    /// Through the composer's own path, so the tab remembers the mode for
    /// its next launch.
    func switchToManualMode() {
        let session = AgentSessionManager.shared.existingSession(for: tab.id)
        ComposerSettings(session: session, tab: tab, defaults: .resolved(task: task))
            .setPermissionMode(.manual)
    }
}
