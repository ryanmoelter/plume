import SwiftUI

extension ChatTabView {
    /// The recovery banner explains this error, unless the process is gone
    /// and the generic banner's Reconnect is the way out.
    func isErrorCoveredByRecovery(_ error: String) -> Bool {
        guard let session = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession,
              !session.hasExited
        else { return false }
        return session.turnRecovery.covers(error: error)
    }

    /// Through the composer's own path, so the tab remembers the mode for
    /// its next launch.
    func switchToManualMode() {
        let session = AgentSessionManager.shared.existingSession(for: tab.id)
        ComposerSettings(session: session, tab: tab, defaults: .resolved(task: task))
            .setPermissionMode(.manual)
    }
}
