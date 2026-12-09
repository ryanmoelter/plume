import Foundation
import Observation

/// Keeps each watched checkout's stack current: which tracked branches share
/// its branch's stack, which need a restack, and their pull requests.
///
/// Read only. `plume stack` owns the state file, so this store never writes
/// it, and never runs a command that changes a branch.
///
/// Local state refreshes when the checkout's `GitState` changes, when the
/// state directory changes, and on a slow poll for refs moved elsewhere. Pull
/// requests come from one forge lookup for the whole stack, after the local
/// state, so the branches show without waiting on the network.
@MainActor
@Observable
final class StackStore {
    static let shared = StackStore()

    /// Catches a parent branch moved from another checkout, which touches
    /// nothing this checkout's watchers see.
    static let pollInterval: TimeInterval = 60
    static let forgePollInterval = PullRequestStore.pollInterval
    /// Collapses the burst of writes one `plume stack` command makes.
    static let debounce: Duration = .milliseconds(250)

    private struct Watch {
        var refCount: Int
        var fetchesPullRequests: Bool
        var watcher: FileWatcher?
        var originURL: String?
        var forge: ForgeKind = .none
        /// The branches the last forge lookup asked about.
        var fetchedMembers: [String]?
    }

    /// Bookkeeping, kept apart from what views read: `@Observable` tracks a
    /// whole dictionary.
    @ObservationIgnored private var watches: [String: Watch] = [:]
    /// Outlive a watch, so a chat remounting after a tab switch shows its
    /// stack at once rather than after the next read.
    private var snapshots: [String: StackSnapshot] = [:]
    private var pullRequestMaps: [String: [String: PullRequest]] = [:]
    private var forges: [String: ForgeKind] = [:]
    /// Each checkout's `<common-dir>/stack`, once a read has found it. Kept
    /// past a watch, so a remount of a checkout with no stacks runs no git.
    @ObservationIgnored private var stateDirectories: [String: String] = [:]
    /// Checkouts the last read found outside any repository. The poll skips
    /// them; a new watch or a `GitState` change reads again.
    @ObservationIgnored private var notRepositories: Set<String> = []

    @ObservationIgnored private var loading: Set<String> = []
    @ObservationIgnored private var reloadRequested: Set<String> = []
    @ObservationIgnored private var fetching: Set<String> = []
    @ObservationIgnored private var pending: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var work: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextWorkID = 0
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var forgePollTimer: Timer?

    @ObservationIgnored var configuration: @MainActor () -> ProjectsConfiguration = { AppSettings.shared.projectsConfiguration }
    @ObservationIgnored private let load: @Sendable (String, ProjectsConfiguration) async -> StackLoad
    @ObservationIgnored private let client: @MainActor (ForgeKind, String?) -> (any ForgeClient)?

    init(
        load: @escaping @Sendable (String, ProjectsConfiguration) async -> StackLoad = StackStore.loadWithGit,
        client: @escaping @MainActor (ForgeKind, String?) -> (any ForgeClient)? = StackStore.forgeClient
    ) {
        self.load = load
        self.client = client
    }

    nonisolated static let loadWithGit: @Sendable (String, ProjectsConfiguration) async -> StackLoad = { directory, configuration in
        await Task.detached(priority: .utility) {
            StackSnapshotLoader.load(directory: directory, configuration: configuration)
        }.value
    }

    static func forgeClient(kind: ForgeKind, originURL: String?) -> (any ForgeClient)? {
#if DEBUG
        if let fake = FakeStackForgeClient.shared { return fake }
#endif
        switch kind {
        case .github:
            return GitHubForgeClient.shared
        case .gitlab:
            guard let host = GitLabQuery.hostname(originURL: originURL),
                  let project = GitLabQuery.fullPath(originURL: originURL)
            else { return nil }
            return GitLabForgeClient(host: host, project: project)
        case .none:
            return nil
        }
    }

    func snapshot(for directory: String?) -> StackSnapshot? {
        directory.flatMap { snapshots[$0] }
    }

    /// Nil until a lookup has answered.
    func pullRequests(for directory: String?) -> [String: PullRequest]? {
        directory.flatMap { pullRequestMaps[$0] }
    }

    func forge(for directory: String?) -> ForgeKind? {
#if DEBUG
        if FakeStackForgeClient.shared != nil { return .github }
#endif
        return directory.flatMap { forges[$0] }
    }

    /// Begins watching a checkout, or takes another reference to one already
    /// watched. Balance every call with `release(_:)`.
    func watch(_ directory: String, fetchesPullRequests: Bool) {
        if var existing = watches[directory] {
            existing.refCount += 1
            watches[directory] = existing
            setFetchesPullRequests(fetchesPullRequests, for: directory)
            return
        }
        watches[directory] = Watch(refCount: 1, fetchesPullRequests: fetchesPullRequests)
        notRepositories.remove(directory)
        refreshIfStackMayExist(directory)
        startPollingIfNeeded()
    }

    func release(_ directory: String) {
        guard var existing = watches[directory] else { return }
        existing.refCount -= 1
        if existing.refCount <= 0 {
            existing.watcher?.stop()
            pending.removeValue(forKey: directory)?.cancel()
            reloadRequested.remove(directory)
            watches.removeValue(forKey: directory)
        } else {
            watches[directory] = existing
        }
        if watches.isEmpty { stopPolling() }
    }

    func setFetchesPullRequests(_ fetches: Bool, for directory: String) {
        guard var watch = watches[directory], watch.fetchesPullRequests != fetches else { return }
        watch.fetchesPullRequests = fetches
        watch.fetchedMembers = nil
        watches[directory] = watch
        if fetches { fetchPullRequests(directory) }
    }

    /// A checkout's `GitState` changed: its branch, upstream, ahead/behind
    /// counts or dirtiness. An amend or reset that changes none of those goes
    /// unseen until the poll.
    func gitStateDidChange(for directory: String) {
        guard watches[directory] != nil else { return }
        notRepositories.remove(directory)
        scheduleRefresh(directory)
    }

    private func scheduleRefresh(_ directory: String) {
        guard watches[directory] != nil else { return }
        pending[directory]?.cancel()
        pending[directory] = Task { [debounce = Self.debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, watches[directory] != nil else { return }
            pending[directory] = nil
            refreshIfStackMayExist(directory)
        }
    }

    /// Skips the git read for a checkout outside any repository, and while a
    /// known state directory is missing and there is no stack to clear. Checking for the directory runs no git, so a
    /// repository that starts using stacks is still noticed on the next poll.
    private func refreshIfStackMayExist(_ directory: String) {
        if notRepositories.contains(directory) { return }
        if let stateDirectory = stateDirectories[directory],
           snapshots[directory] == nil,
           !FileManager.default.fileExists(atPath: stateDirectory) {
            return
        }
        refresh(directory)
    }

    private func refresh(_ directory: String) {
        guard !loading.contains(directory) else {
            reloadRequested.insert(directory)
            return
        }
        loading.insert(directory)
        let configuration = configuration()
        track { [self] in
            let result = await load(directory, configuration)
            loading.remove(directory)
            let reloads = reloadRequested.remove(directory) != nil
            guard watches[directory] != nil else { return }
            apply(result, for: directory)
            if reloads { refresh(directory) }
        }
    }

    private func apply(_ result: StackLoad, for directory: String) {
        if let stateDirectory = result.stateDirectory {
            stateDirectories[directory] = stateDirectory
        } else {
            notRepositories.insert(directory)
        }
        if watches[directory]?.originURL != result.originURL || watches[directory]?.forge != result.forge {
            watches[directory]?.fetchedMembers = nil
        }
        watches[directory]?.originURL = result.originURL
        watches[directory]?.forge = result.forge
        if forges[directory] != result.forge { forges[directory] = result.forge }
        if result.stateDirectoryExists, let stateDirectory = result.stateDirectory, watches[directory]?.watcher == nil {
            startWatching(stateDirectory, for: directory)
        }
        if result.isRebasing { return }
        if snapshots[directory] != result.snapshot { snapshots[directory] = result.snapshot }
        guard let snapshot = result.snapshot else {
            if pullRequestMaps[directory] != nil { pullRequestMaps[directory] = nil }
            watches[directory]?.fetchedMembers = nil
            return
        }
        if watches[directory]?.fetchedMembers != Self.lookedUp(in: snapshot) { fetchPullRequests(directory) }
    }

    /// Created only once the directory exists, so a repository that never
    /// uses stacks costs no watcher.
    private func startWatching(_ stateDirectory: String, for directory: String) {
        let watcher = FileWatcher(url: URL(fileURLWithPath: stateDirectory), createsFile: false) { [weak self] in
            Task { @MainActor in self?.scheduleRefresh(directory) }
        }
        watcher.start()
        watches[directory]?.watcher = watcher
    }

    private func fetchPullRequests(_ directory: String) {
        guard let watch = watches[directory], watch.fetchesPullRequests,
              let snapshot = snapshots[directory],
              !fetching.contains(directory),
              let client = client(watch.forge, watch.originURL)
        else { return }
        let members = Self.lookedUp(in: snapshot)
        watches[directory]?.fetchedMembers = members
        guard !members.isEmpty else {
            if pullRequestMaps[directory] != [:] { pullRequestMaps[directory] = [:] }
            return
        }
        fetching.insert(directory)
        track { [self] in
            let result = try? await client.fetchPullRequests(forBranches: members, in: directory)
            fetching.remove(directory)
            guard watches[directory] != nil else { return }
            // A failed lookup keeps the last answer rather than blanking it.
            if let result {
                let map = result.compactMapValues(\.self)
                if pullRequestMaps[directory] != map { pullRequestMaps[directory] = map }
            }
            if let latest = snapshots[directory], Self.lookedUp(in: latest) != members { fetchPullRequests(directory) }
        }
    }

    private static func lookedUp(in snapshot: StackSnapshot) -> [String] {
        snapshot.pushed.intersection(snapshot.branches.keys).sorted(by: StackJSON.codePointPrecedes)
    }

    private func startPollingIfNeeded() {
        if pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    for directory in self.watches.keys { self.refreshIfStackMayExist(directory) }
                }
            }
        }
        if forgePollTimer == nil {
            forgePollTimer = Timer.scheduledTimer(withTimeInterval: Self.forgePollInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    for directory in self.watches.keys { self.fetchPullRequests(directory) }
                }
            }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        forgePollTimer?.invalidate()
        forgePollTimer = nil
    }

    private func track(_ operation: @escaping @MainActor () async -> Void) {
        let id = nextWorkID
        nextWorkID += 1
        work[id] = Task { [weak self] in
            await operation()
            self?.work.removeValue(forKey: id)
        }
    }

    /// Awaits every read and lookup in flight, including any they start.
    /// For tests.
    func settle() async {
        while !work.isEmpty {
            let pending = work.values
            work.removeAll()
            for task in pending { await task.value }
        }
    }

    /// Drops every watch and answer. For tests.
    func reset() {
        for watch in watches.values { watch.watcher?.stop() }
        for task in pending.values { task.cancel() }
        for task in work.values { task.cancel() }
        pending.removeAll()
        work.removeAll()
        watches.removeAll()
        snapshots.removeAll()
        pullRequestMaps.removeAll()
        forges.removeAll()
        stateDirectories.removeAll()
        notRepositories.removeAll()
        loading.removeAll()
        reloadRequested.removeAll()
        fetching.removeAll()
        stopPolling()
    }
}
