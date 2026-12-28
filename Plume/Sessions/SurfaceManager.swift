import Foundation
import GhosttyTerminal
import Observation
import os

/// Owns every live terminal, keyed by tab ID.
///
/// Sessions outlive the views that show them: SwiftUI mounts and unmounts
/// `TerminalTabView` freely as tabs and tasks change, and the process keeps
/// running because the session holds the platform view that owns the surface.
/// Nothing in this class is persisted — SwiftData holds the tab, this holds
/// the running terminal.
@MainActor
@Observable
final class SurfaceManager {
    static let shared = SurfaceManager()

    private var sessions: [UUID: TerminalSession] = [:]
    @ObservationIgnored private var closeCounts: [UUID: Int] = [:]
    @ObservationIgnored private let detachedTicker: DetachedSurfaceTicker

    init(detachedTicker: DetachedSurfaceTicker = DetachedSurfaceTicker()) {
        self.detachedTicker = detachedTicker
    }

    /// The session for a tab, created on first request.
    ///
    /// `options` apply only when the session is created; changing them later
    /// would mean a new surface, discarding scrollback and killing the
    /// process, so an existing session is returned untouched.
    func session(for id: UUID, options: @autoclosure () -> TerminalSurfaceOptions) -> TerminalSession {
        if let existing = sessions[id] {
            if existing.state.configuration.command != options().command {
                Log.ghostty.error(
                    "Tab \(id, privacy: .public) already has a surface running a different command; the new one is ignored"
                )
            }
            return existing
        }

        let session = TerminalSession(id: id, options: options())
        session.onBell = { [weak session] in
            guard let session else { return }
            TerminalAlerts.shared.bellRang(in: session)
        }
        session.onDesktopNotification = { [weak session] notification in
            guard let session else { return }
            TerminalAlerts.shared.desktopNotificationArrived(notification, in: session)
        }
        session.onTitleReport = { [weak session] in
            guard let session else { return }
            TerminalHistoryStore.shared.commandBoundaryReached(in: session)
        }
        sessions[id] = session
        detachedTicker.start { [weak self] in
            guard let self else { return false }
            return DetachedSurfaceTicker.needsTick(attachment: sessions.values.lazy.map(\.isHostedInWindow))
        }
        Log.ghostty.info("Created surface for tab \(id, privacy: .public)")
        return session
    }

    func existingSession(for id: UUID) -> TerminalSession? {
        sessions[id]
    }

    var recordingSessions: [TerminalSession] {
        sessions.values.filter(\.recordsHistory)
    }

    /// How often this tab's terminal was closed, whether or not one was
    /// running. A caller that awaits before creating a session compares it, so
    /// a tab closed or archived meanwhile gets no shell.
    func closeCount(for id: UUID) -> Int {
        closeCounts[id, default: 0]
    }

    var activeSessionCount: Int {
        sessions.count
    }

    /// Tears down a tab's terminal. Call when the tab or its task is deleted,
    /// never merely because the tab scrolled out of view.
    func closeSession(for id: UUID) {
        closeCounts[id, default: 0] += 1
        CodexTerminalMonitor.shared.stop(tabID: id)
        guard let session = sessions.removeValue(forKey: id) else { return }
        // A title still on its way would save the output of a closed tab.
        session.recordsHistory = false
        session.onTitleReport = nil
        session.releaseHostedView()
        if sessions.isEmpty { detachedTicker.stop() }
        Log.ghostty.info("Closed surface for tab \(id, privacy: .public)")
    }

    func closeAll() {
        CodexTerminalMonitor.shared.stopAll()
        for session in sessions.values {
            session.releaseHostedView()
        }
        sessions.removeAll()
        detachedTicker.stop()
    }
}
