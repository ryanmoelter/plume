import Foundation
import SwiftData

/// Ties a headless Claude tab's `TurnRecovery` to the tab. It keeps the tab's
/// `TurnInFlightMarkers` entry while a turn runs, and it resumes an early stop
/// whose process is gone by relaunching.
///
/// A tab's first launch to start after Plume relaunches finds a turn the relaunch cut
/// off from that marker, and shows the stopped-early banner. With the setting
/// on, it also resumes the turn on its own, if the turn was active within
/// `recentWindow`.
@MainActor
enum TurnCutOff {
    static let recentWindow: TimeInterval = 30 * 60

    /// Tabs whose marker this run has read. Only a tab's first launch to start
    /// can find a turn from before the relaunch; a later one would find this
    /// run's.
    private static var checkedTabs: Set<UUID> = []

    /// The returned task reads the marker and shows what it finds.
    @discardableResult
    static func attach(
        to session: HeadlessSession,
        tab: TaskTab,
        isResuming: Bool,
        markers: TurnInFlightMarkers = .shared,
        relaunch: @escaping @MainActor (TaskTab) -> Void = TurnCutOff.relaunchHeadless(_:)
    ) -> Task<Void, Never>? {
        let tabID = tab.id
        let recovery = session.turnRecovery
        recovery.recordTurnInFlight = { since in markers.record(since, tabID: tabID) }
        recovery.send = { [weak session, weak tab] prompt in
            guard let session else { return }
            let continuing = QueuedMessage(parts: [.plume([.text(prompt)])], isRecoveryContinue: true)
            guard session.hasExited, let tab else {
                session.submit(continuing)
                return
            }
            // The relaunch carries the queue to the new process. A message
            // already queued is the user moving on, so it goes instead.
            if session.queue.isEmpty { session.requeue([continuing]) }
            relaunch(tab)
        }
        guard !session.hasExited, checkedTabs.insert(tabID).inserted, isResuming else { return nil }
        let sessionID = tab.agentSessionID
        return Task { [weak session] in
            guard let since = await markers.start(tabID: tabID) else { return }
            let modified = await transcriptModificationDate(sessionID: sessionID)
            // A message the user sent meanwhile has moved the conversation on.
            guard let session, !session.hasExited, !session.isWorking, session.turnRecovery.reason == nil else { return }
            recovery.show(.stoppedEarly(.cutOffByRelaunch), error: nil, allowsAutoContinue: false)
            if isRecent(turnStarted: since, transcriptModified: modified, now: Date()) {
                recovery.autoContinueIfAllowed()
            }
        }
    }

    /// The marker says only when the turn began. The transcript's last write
    /// is its last sign of life, which for a long turn is much later.
    static func isRecent(turnStarted: Date, transcriptModified: Date?, now: Date) -> Bool {
        let lastActive = max(turnStarted, transcriptModified ?? turnStarted)
        return now.timeIntervalSince(lastActive) <= recentWindow
    }

    static func relaunchHeadless(_ tab: TaskTab) {
        guard let task = tab.task else { return }
        AgentLauncher.relaunchHeadless(task: task, tab: tab)
    }

    /// Found by session id, since `EnterWorktree` moves a live transcript
    /// away from the path the tab stored.
    private nonisolated static func transcriptModificationDate(sessionID: String?) async -> Date? {
        guard let sessionID else { return nil }
        return await Task.detached {
            guard let path = SessionJSONLReader.locateTranscript(sessionID: sessionID) else { return nil }
            return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }.value
    }
}
