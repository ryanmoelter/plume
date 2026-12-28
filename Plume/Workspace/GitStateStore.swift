import Foundation
import Observation

/// Keeps each watched directory's `GitState` current.
///
/// The answer changes from outside Plume — commits, fetches and edits all
/// happen in a terminal — so neither a watcher nor a poll is enough alone. A
/// watcher on `.git` catches commits, branch switches and fetches promptly;
/// a slow poll underneath catches working-tree edits, which touch no file
/// inside `.git`.
@MainActor
@Observable
final class GitStateStore {
    static let shared = GitStateStore()

    /// Every tick runs one `git status` per watched directory, and a sidebar
    /// of worktrees watches dozens, so the sweep is priced per minute. The
    /// `.git` watcher still reports everything but working-tree edits promptly.
    static let pollInterval: TimeInterval = 60

    /// Long enough to collapse the burst of `.git` writes a single commit,
    /// checkout or fetch makes, short enough to feel immediate.
    static let debounce: Duration = .milliseconds(250)

    private struct Watch {
        var watcher: FileWatcher?
        var refCount: Int
    }

    /// Bookkeeping, deliberately not what rows read: `@Observable` tracks a
    /// whole dictionary, so a refcount or watcher write here would invalidate
    /// every row even when its answer is unchanged.
    @ObservationIgnored private var watches: [String: Watch] = [:]
    /// What the rows read, written only when the answer actually changes.
    ///
    /// Outlives a directory's watch. A sidebar row releases its watch when it
    /// scrolls out of the lazy list or its task is deselected, and it remounts
    /// often; dropping the answer there would blank the branch on every switch
    /// until a `git` call refilled it.
    private var states: [String: GitState] = [:]
    /// The last branch `git` reported per directory. A deleted worktree makes
    /// `git` fail and clears its state, but this stays.
    private var lastKnownBranches: [String: String] = [:]
    @ObservationIgnored private var pollTimer: Timer?
#if DEBUG
    /// Seeded states, for directories that have no repository on disk — a
    /// real `git` call there fails and would clear the fixture's branch.
    @ObservationIgnored private var fixtureStates: [String: GitState] = [:]

    var watchedDirectories: Set<String> { Set(watches.keys) }
#endif
    /// Cancels each directory's debounced refresh.
    @ObservationIgnored private var pending: [String: Task<Void, Error>] = [:]
    @ObservationIgnored private var inFlight: [String: Task<Void, Never>] = [:]
    /// Directories to read once more when their read in flight ends.
    @ObservationIgnored private var askedAgain: Set<String> = []

    @ObservationIgnored private let readState: @MainActor (String) async -> GitState?
    @ObservationIgnored private let sleep: @MainActor (Duration) async -> Void
    @ObservationIgnored private let polls: Bool
    @ObservationIgnored var makeWatcher: (URL, @escaping () -> Void) -> FileWatcher? = {
        FileWatcher(url: $0, onChange: $1)
    }

    init(
        readState: (@MainActor (String) async -> GitState?)? = nil,
        polls: Bool = true,
        sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.readState = readState ?? { await GitService.shared.state(in: $0) }
        self.polls = polls
        self.sleep = sleep
    }

    func isWatching(_ directory: String) -> Bool { watches[directory] != nil }

    func state(for directory: String?) -> GitState? {
        guard let directory else { return nil }
        return states[directory]
    }

    func lastKnownBranch(for directory: String?) -> String? {
        guard let directory else { return nil }
        return lastKnownBranches[directory]
    }

    /// Begins watching a directory, or takes another reference to one already
    /// watched. Balance every call with `release(_:)`.
    func watch(_ directory: String) {
        if var existing = watches[directory] {
            existing.refCount += 1
            watches[directory] = existing
            return
        }

#if DEBUG
        if let seeded = fixtureStates[directory] {
            watches[directory] = Watch(watcher: nil, refCount: 1)
            publish(seeded, for: directory)
            return
        }
#endif
        watches[directory] = Watch(watcher: nil, refCount: 1)
        refresh(directory)
        startWatching(directory)
        startPollingIfNeeded()
    }

    func release(_ directory: String) {
        guard var existing = watches[directory] else { return }
        existing.refCount -= 1
        if existing.refCount <= 0 {
            existing.watcher?.stop()
            pending.removeValue(forKey: directory)?.cancel()
            watches.removeValue(forKey: directory)
        } else {
            watches[directory] = existing
        }
        if watches.isEmpty {
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }

    /// Watching the git directory catches the ref and index writes a commit,
    /// checkout or fetch makes. Working-tree edits touch none of them, which
    /// is what the poll is for.
    ///
    /// It comes from `rev-parse --absolute-git-dir` rather than
    /// `<root>/.git`: in a linked worktree that path is a pointer file that
    /// never changes, so watching it would leave the worktree's state as
    /// stale as the poll.
    private func startWatching(_ directory: String) {
        Task {
            guard let resolved = await GitService.shared.gitDirectory(containing: directory) else {
                return
            }
            let gitDirectory = URL(fileURLWithPath: resolved)
            guard FileManager.default.fileExists(atPath: gitDirectory.path) else { return }
            // The watch may have been dropped while the probe was running.
            guard watches[directory] != nil else { return }

            // Debounced: an agent working in the repo writes to `.git` — index,
            // lock files, refs, logs — many times a second, and each write would
            // otherwise spawn its own `git status`.
            let watcher = makeWatcher(gitDirectory) { [weak self] in
                Task { @MainActor in self?.scheduleRefresh(directory) }
            }
            watcher?.start()
            watches[directory]?.watcher = watcher
        }
    }

    private func startPollingIfNeeded() {
        guard polls, pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshAll() }
        }
    }

    private func refreshAll() {
        for directory in watches.keys { refresh(directory) }
    }

    @discardableResult
    func scheduleRefresh(_ directory: String) -> Task<Void, Error> {
        pending[directory]?.cancel()
        let task = Task<Void, Error> { [weak self, sleep] in
            await sleep(Self.debounce)
            try Task.checkCancellation()
            guard let self, watches[directory] != nil else { return }
            refresh(directory)
        }
        pending[directory] = task
        return task
    }

    /// Runs `git` on `GitService`, then publishes on the main actor.
    private func refresh(_ directory: String) {
#if DEBUG
        guard fixtureStates[directory] == nil else { return }
#endif
        // One `git` process per directory at a time. Without this a slow
        // repository would queue a subprocess per event behind the debounce.
        // The read in flight may predate the change being reported.
        guard inFlight[directory] == nil else {
            askedAgain.insert(directory)
            return
        }
        inFlight[directory] = Task {
            let state = await readState(directory)
            inFlight[directory] = nil
            let readAgain = askedAgain.remove(directory) != nil
            guard watches[directory] != nil else { return }
            publish(state, for: directory)
            if readAgain { refresh(directory) }
        }
    }

    func refreshInProgress(_ directory: String) -> Task<Void, Never>? { inFlight[directory] }

    /// The `.git` watcher fires on every write inside `.git`, and an agent
    /// working in the repo makes many that leave the answer unchanged.
    /// Assigning anyway would invalidate every view reading `states`.
    private func publish(_ state: GitState?, for directory: String) {
        if let branch = state?.branch, lastKnownBranches[directory] != branch {
            lastKnownBranches[directory] = branch
        }
        guard states[directory] != state else { return }
        states[directory] = state
    }

#if DEBUG
    /// Publishes `state` for `directory` with no `git` call, for the sidebar
    /// fixture catalog. Seeding before the row watches is what keeps the
    /// branch stable; `refresh` skips these directories thereafter.
    func seedFixture(directory: String, state: GitState) {
        fixtureStates[directory] = state
        if watches[directory] != nil { publish(state, for: directory) }
    }
#endif

    /// Drops a directory's watch whatever its refcount, and its last-known
    /// state, for a task being deleted out from under the row (and the
    /// startup warm pass) that took it.
    func forget(directory: String) {
        watches.removeValue(forKey: directory)?.watcher?.stop()
        pending.removeValue(forKey: directory)?.cancel()
        states.removeValue(forKey: directory)
        lastKnownBranches.removeValue(forKey: directory)
        if watches.isEmpty {
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }

    /// Drops every watch. For tests.
    func reset() {
        for watch in watches.values { watch.watcher?.stop() }
        for task in pending.values { task.cancel() }
        pending.removeAll()
        inFlight.removeAll()
        askedAgain.removeAll()
        watches.removeAll()
        states.removeAll()
        lastKnownBranches.removeAll()
#if DEBUG
        fixtureStates.removeAll()
#endif
        pollTimer?.invalidate()
        pollTimer = nil
    }
}
