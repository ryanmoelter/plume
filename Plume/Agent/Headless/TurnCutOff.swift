import Foundation
import SwiftData

/// Ties a headless Claude tab's `TurnRecovery` to the tab. It records the
/// running turn in `TaskTab.turnInFlightSince`, which a quit or crash leaves
/// set, and it resumes an early stop whose process is gone by relaunching.
///
/// A tab's first launch after Plume relaunches finds a turn the relaunch cut
/// off from that flag, and shows the stopped-early banner. With the setting
/// on, it also resumes the turn on its own, if the turn was active within
/// `recentWindow`.
@MainActor
enum TurnCutOff {
    static let recentWindow: TimeInterval = 30 * 60

    /// Tabs whose flag this run has read. Only a tab's first launch can find
    /// a turn from before the relaunch; a later one would find this run's.
    private static var checkedTabs: Set<UUID> = []

    static func attach(to session: HeadlessSession, tab: TaskTab, isResuming: Bool) {
        let recovery = session.turnRecovery
        recovery.recordTurnInFlight = { [weak tab] since in
            guard let tab, tab.turnInFlightSince != since else { return }
            tab.turnInFlightSince = since
            // A crash runs no autosave.
            try? tab.modelContext?.save()
        }
        recovery.send = { [weak session, weak tab] prompt in
            guard let session else { return }
            guard session.hasExited, let tab, let task = tab.task else {
                session.submit(text: prompt)
                return
            }
            // The relaunch carries the queue to the new process.
            session.requeue([QueuedMessage(parts: [.user([.text(prompt)])])])
            AgentLauncher.relaunchHeadless(task: task, tab: tab)
        }
        guard checkedTabs.insert(tab.id).inserted, isResuming, !session.hasExited,
              let since = tab.turnInFlightSince
        else { return }
        recovery.show(.stoppedEarly(.cutOffByRelaunch), error: nil, allowsAutoContinue: false)
        let transcriptPath = tab.sessionJSONLPath
        Task {
            let modified = await modificationDate(ofFileAt: transcriptPath)
            guard recovery.reason == .stoppedEarly(.cutOffByRelaunch),
                  isRecent(turnStarted: since, transcriptModified: modified, now: Date())
            else { return }
            recovery.autoContinueIfAllowed()
        }
    }

    /// The flag says only when the turn began. The transcript's last write is
    /// its last sign of life, which for a long turn is much later.
    static func isRecent(turnStarted: Date, transcriptModified: Date?, now: Date) -> Bool {
        let lastActive = max(turnStarted, transcriptModified ?? turnStarted)
        return now.timeIntervalSince(lastActive) <= recentWindow
    }

    private nonisolated static func modificationDate(ofFileAt path: String?) async -> Date? {
        guard let path else { return nil }
        return await Task.detached {
            (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }.value
    }
}
