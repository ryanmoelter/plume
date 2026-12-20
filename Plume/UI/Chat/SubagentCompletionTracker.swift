import Foundation
import Observation

/// Remembers when Plume first saw each subagent finish, so a finished row can
/// linger in the live list before folding into the completed section.
///
/// Keyed by tab then by subagent id, and shared, because the chat view is
/// unmounted whenever the user selects another task: held in the view, both
/// the memory of when a row finished and the timer that moves it would be
/// thrown away, and coming back would restart every countdown.
///
/// The clock starts from the observation, never from the transcript's mtime:
/// a relaunch re-reads files that finished days ago, and dating them by their
/// own timestamps would collapse every row the instant the list appeared.
/// Nothing here is persisted for the same reason.
///
/// Only a finish this store *watched happen* earns a linger. A subagent
/// already finished on the first read of its tab is pre-completed and folds
/// away at once: resuming a conversation observes every one of them in the
/// same instant, and lingering them all would fill the live list with work
/// that ended days ago.
@MainActor
@Observable
final class SubagentCompletionTracker {
    static let shared = SubagentCompletionTracker()

    /// How long a finished subagent stays among the live rows, long enough to
    /// see it land.
    static let lingerDuration: Duration = .seconds(30)

    struct Key: Hashable {
        let tabID: UUID
        let subagentID: String
    }

    /// A tab's native subagents and its Plume subagents publish separately,
    /// and each read replaces only its own source's rows.
    enum Source: Hashable {
        case native
        case plume
    }

    private struct SourceKey: Hashable {
        let tabID: UUID
        let source: Source
    }

    struct Badge: Identifiable, Equatable {
        let id: Key
        let title: String
        let status: TaskStatus
    }

    private var badges: [UUID: [Badge]] = [:]
    private var sourceBadges: [SourceKey: [Badge]] = [:]
    private var completedAt: [Key: ContinuousClock.Instant] = [:]
    private var timers: [Key: Task<Void, Never>] = [:]
    /// Subagents that were already finished the first time their tab was
    /// read. They are settled from the start rather than lingering.
    private var preCompleted: Set<Key> = []
    /// Tabs this store has read at least once, which is what makes the next
    /// read's finishes observed transitions rather than history.
    private var readTabs: Set<SourceKey> = []
    /// Bumped when a linger elapses. `hasSettled` reads a clock rather than
    /// stored state, so without an observable change to depend on, SwiftUI
    /// would have no reason to re-render when the moment arrives.
    private var settledGeneration = 0
    private let linger: Duration

    init(linger: Duration = SubagentCompletionTracker.lingerDuration) {
        self.linger = linger
    }

    /// Records the current statuses and starts a timer for each newly
    /// finished subagent. Call from `.onChange`/`.task` — never from `body`,
    /// which would make the render invalidate itself.
    func observe(
        _ subagents: [SubagentTranscript], tabID: UUID, historicalIDs: Set<String> = [], source: Source = .native
    ) {
        let rows = subagents.compactMap { subagent -> Badge? in
            if subagent.status == .notStarted, historicalIDs.contains(subagent.id) { return nil }
            return Badge(id: Key(tabID: tabID, subagentID: subagent.id), title: subagent.title, status: subagent.status)
        }
        let sourceKey = SourceKey(tabID: tabID, source: source)
        sourceBadges[sourceKey] = rows
        let combined = (sourceBadges[SourceKey(tabID: tabID, source: .native)] ?? [])
            + (sourceBadges[SourceKey(tabID: tabID, source: .plume)] ?? [])
        if badges[tabID] != combined { badges[tabID] = combined }
        let finished = Set(subagents.filter { isFinished($0.status) }.map { Key(tabID: tabID, subagentID: $0.id) })

        if readTabs.insert(sourceKey).inserted {
            preCompleted.formUnion(finished)
            return
        }

        // Codex can hydrate finished children one at a time after the first read.
        preCompleted.formUnion(finished.filter { historicalIDs.contains($0.subagentID) })
        for key in finished where completedAt[key] == nil && !preCompleted.contains(key) {
            completedAt[key] = .now
            // The timer lives here rather than in the view for the same reason
            // the instants do: a view's `.task` is cancelled on unmount, so a
            // row whose linger elapsed off screen would never move.
            timers[key] = Task { [weak self, linger] in
                try? await Task.sleep(for: linger)
                guard !Task.isCancelled else { return }
                // Republishes so the row moves once its linger elapses; the
                // value it reads is already stored.
                self?.expire(key)
            }
        }

        // A subagent that went back to work earns a fresh linger if it
        // finishes again. One absent from a read keeps its state: while a
        // session moves between project directories, a read can find its
        // `subagents/` not there yet.
        let unfinished = Set(subagents.map { Key(tabID: tabID, subagentID: $0.id) }).subtracting(finished)
        for key in unfinished {
            completedAt.removeValue(forKey: key)
            timers.removeValue(forKey: key)?.cancel()
        }
        preCompleted.subtract(unfinished)
    }

    /// Whether a finished subagent has lingered long enough to move into the
    /// completed section.
    func hasSettled(_ subagent: SubagentTranscript, tabID: UUID) -> Bool {
        hasSettled(Key(tabID: tabID, subagentID: subagent.id), status: subagent.status)
    }

    func visibleBadges(forTab tabID: UUID) -> [Badge] {
        (badges[tabID] ?? []).filter { !hasSettled($0.id, status: $0.status) }
    }

    private func hasSettled(_ key: Key, status: TaskStatus) -> Bool {
        _ = settledGeneration
        guard isFinished(status) else { return false }
        if preCompleted.contains(key) { return true }
        guard let since = completedAt[key] else { return false }
        return since.duration(to: .now) >= linger
    }

    /// When a row's linger started, so a test can assert the clock without
    /// waiting one out.
    func completionInstant(forSubagentID subagentID: String, tabID: UUID) -> ContinuousClock.Instant? {
        completedAt[Key(tabID: tabID, subagentID: subagentID)]
    }

    /// Drops a closed tab's rows, alongside the other per-tab stores a delete
    /// clears.
    func forget(tabID: UUID) {
        badges.removeValue(forKey: tabID)
        for key in sourceBadges.keys where key.tabID == tabID { sourceBadges.removeValue(forKey: key) }
        for key in completedAt.keys where key.tabID == tabID {
            completedAt.removeValue(forKey: key)
            timers.removeValue(forKey: key)?.cancel()
        }
        preCompleted.subtract(preCompleted.filter { $0.tabID == tabID })
        readTabs = readTabs.filter { $0.tabID != tabID }
    }

    private func expire(_ key: Key) {
        timers.removeValue(forKey: key)
        settledGeneration += 1
    }

    private func isFinished(_ status: TaskStatus) -> Bool {
        status == .done || status == .error || status == .interrupted
    }
}
