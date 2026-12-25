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
/// state, so the branches show without waiting on the network. Checkouts of
/// one repository that want the same branches share that lookup.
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
        /// The branches the last successful forge lookup asked about.
        var fetchedMembers: [String]?
    }

    /// One forge question, whichever checkout asks it.
    private struct Lookup: Hashable {
        var repository: ForgeIdentity
        /// The checkout's common directory. `gh` picks the repository from
        /// all of a clone's remotes, so two clones of one origin may differ.
        var clone: String
        var members: [String]
    }

    private struct Answer {
        /// Nil when the lookup failed.
        var pullRequests: [String: PullRequest]?
        var date: Date
    }

    /// Bookkeeping, kept apart from what views read: `@Observable` tracks a
    /// whole dictionary.
    @ObservationIgnored private var watches: [String: Watch] = [:]
    /// Outlive a watch, so a chat remounting after a tab switch shows its
    /// stack at once rather than after the next read.
    private var snapshots: [String: StackSnapshot] = [:]
    private var pullRequestMaps: [String: [String: PullRequest]] = [:]
    /// The repository each checkout's last pull request lookup failed against.
    private var lookupFailures: [String: ForgeIdentity] = [:]
    /// The repository each checkout's shown pull requests came from.
    @ObservationIgnored private var lookupIdentities: [String: ForgeIdentity] = [:]
    /// Each checkout's repository, as its last read found it.
    private var identities: [String: ForgeIdentity] = [:]
    private var forges: [String: ForgeKind] = [:]
    /// Each checkout's `<common-dir>/stack`, once a read has found it. Kept
    /// past a watch, so a remount of a checkout with no stacks runs no git.
    @ObservationIgnored private var stateDirectories: [String: String] = [:]
    /// Checkouts the last read found outside any repository. The poll skips
    /// them; a new watch or a `GitState` change reads again.
    /// Set in the same pass as the snapshot, so a view reading both sees both.
    @ObservationIgnored private var commonDirectories: [String: String] = [:]
    @ObservationIgnored private var notRepositories: Set<String> = []

    @ObservationIgnored private var loading: Set<String> = []
    @ObservationIgnored private var reloadRequested: Set<String> = []
    /// Queued reloads that came from a poll, which retries a failed lookup.
    @ObservationIgnored private var retryRequested: Set<String> = []
    @ObservationIgnored private var fetching: Set<String> = []
    /// The checkouts waiting on each lookup in flight.
    @ObservationIgnored private var waiting: [Lookup: Set<String>] = [:]
    /// Kept until the poll that asks again, so a watch taken in between
    /// reuses them.
    @ObservationIgnored private var answers: [Lookup: Answer] = [:]
    @ObservationIgnored private var pending: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var work: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextWorkID = 0
    @ObservationIgnored private let pollScheduler: any TimeoutScheduler
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var stackPoll: Poll?
    @ObservationIgnored private var forgePoll: Poll?

    private struct Poll {
        let id: UUID
        let cancel: @Sendable () -> Void
    }

    @ObservationIgnored var configuration: @MainActor () -> ProjectsConfiguration = { AppSettings.shared.projectsConfiguration }
    @ObservationIgnored private let load: @Sendable (String, ProjectsConfiguration) async -> StackLoad
    @ObservationIgnored private let client: @MainActor (ForgeKind, String?) -> (any ForgeClient)?

    init(
        load: @escaping @Sendable (String, ProjectsConfiguration) async -> StackLoad = StackStore.loadWithGit,
        client: @escaping @MainActor (ForgeKind, String?) -> (any ForgeClient)? = StackStore.forgeClient,
        pollScheduler: any TimeoutScheduler = DispatchTimeoutScheduler(clock: .wall),
        now: @escaping () -> Date = Date.init
    ) {
        self.load = load
        self.client = client
        self.pollScheduler = pollScheduler
        self.now = now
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
        return PullRequestStore.forgeClient(kind: kind, originURL: originURL)
    }

#if DEBUG
    @ObservationIgnored private var fixtureDirectories: Set<String> = []

    /// Publishes a GitHub stack for `directory` with no git or `gh` call.
    /// Nothing reads the directory afterwards.
    func seedFixture(directory: String, snapshot: StackSnapshot, pullRequests: [String: PullRequest]) {
        fixtureDirectories.insert(directory)
        snapshots[directory] = snapshot
        pullRequestMaps[directory] = pullRequests
        forges[directory] = .github
    }
#endif

    func snapshot(for directory: String?) -> StackSnapshot? {
        directory.flatMap { snapshots[$0] }
    }

    /// Nil until a lookup has answered.
    func pullRequests(for directory: String?) -> [String: PullRequest]? {
        directory.flatMap { pullRequestMaps[$0] }
    }

    /// A lookup will answer for a branch of a stack, and has not yet.
    func awaitsStackPullRequests(for directory: String?) -> Bool {
        guard let directory, let watch = watches[directory], watch.fetchesPullRequests,
              let snapshot = snapshots[directory], snapshot.branches.count >= 2, !snapshot.pushed.isEmpty,
              pullRequestMaps[directory] == nil, lookupFailures[directory] == nil
        else { return false }
        return client(watch.forge, watch.originURL) != nil
    }

    func pullRequestLookupFailed(for directory: String?) -> Bool {
        directory.map { lookupFailures[$0] != nil } ?? false
    }

    /// The repository the checkout's stack belongs to. Nil under the stack
    /// fixture, so no live pull request ever matches its fake answers.
    func lookupIdentity(for directory: String?) -> ForgeIdentity? {
#if DEBUG
        if FakeStackForgeClient.shared != nil { return nil }
#endif
        return directory.flatMap { identities[$0] }
    }

    func commonDirectory(for directory: String?) -> String? {
        directory.flatMap { commonDirectories[$0] }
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
            retryRequested.remove(directory)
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
        if fetches { fetchPullRequests(directory) } else { clearLookupFailure(for: directory) }
    }

    /// A checkout's `GitState` changed: its branch, upstream, ahead/behind
    /// counts or dirtiness. An amend or reset that changes none of those goes
    /// unseen until the poll.
    ///
    /// Reads with git even while the known state directory is missing, since
    /// the checkout may now belong to another repository.
    func gitStateDidChange(for directory: String) {
        guard watches[directory] != nil else { return }
        notRepositories.remove(directory)
        stateDirectories[directory] = nil
        scheduleRefresh(directory)
    }

    /// The first git state for a watched checkout. It usually adds nothing to
    /// the read `watch` started, unless that read found no repository and
    /// one has since been made.
    func gitStateAppeared(for directory: String) {
        guard notRepositories.contains(directory) else { return }
        gitStateDidChange(for: directory)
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
    /// known state directory is missing and there is no stack to clear.
    /// Checking for the directory runs no git, so a repository that starts
    /// using stacks is still noticed on the next poll.
    private func refreshIfStackMayExist(_ directory: String, retriesFailedLookup: Bool = false) {
        if notRepositories.contains(directory) { return }
        refresh(
            directory,
            unlessMissing: snapshots[directory] == nil ? stateDirectories[directory] : nil,
            retriesFailedLookup: retriesFailedLookup
        )
    }

    private func refresh(_ directory: String, unlessMissing stateDirectory: String? = nil, retriesFailedLookup: Bool = false) {
#if DEBUG
        if fixtureDirectories.contains(directory) { return }
#endif
        guard !loading.contains(directory) else {
            reloadRequested.insert(directory)
            if retriesFailedLookup { retryRequested.insert(directory) }
            return
        }
        loading.insert(directory)
        let configuration = configuration()
        track { [self] in
            if let stateDirectory, await !Self.exists(stateDirectory) {
                loading.remove(directory)
                reloadIfRequested(directory)
                return
            }
            let result = await load(directory, configuration)
            loading.remove(directory)
            guard watches[directory] != nil else {
                reloadRequested.remove(directory)
                retryRequested.remove(directory)
                return
            }
            apply(result, for: directory, retriesFailedLookup: retriesFailedLookup)
            reloadIfRequested(directory)
        }
    }

    private func reloadIfRequested(_ directory: String) {
        let retries = retryRequested.remove(directory) != nil
        guard reloadRequested.remove(directory) != nil, watches[directory] != nil else { return }
        refresh(directory, retriesFailedLookup: retries)
    }

    nonisolated private static func exists(_ path: String) async -> Bool {
        await Task.detached(priority: .utility) { FileManager.default.fileExists(atPath: path) }.value
    }

    /// A failed lookup is retried only when `retriesFailedLookup`, so a forge
    /// that is down isn't asked again on every debounced git change.
    private func apply(_ result: StackLoad, for directory: String, retriesFailedLookup: Bool = false) {
        if let stateDirectory = result.stateDirectory {
            stateDirectories[directory] = stateDirectory
            commonDirectories[directory] = result.commonDirectory
        } else {
            notRepositories.insert(directory)
        }
        let identity = ForgeIdentity(originURL: result.originURL, forge: result.forge)
        if !result.isRebasing {
            // Another repository's pull requests, or its failure, say nothing about this one.
            if let lookedUp = lookupIdentities[directory], lookedUp != identity {
                lookupIdentities[directory] = nil
                if pullRequestMaps[directory] != nil { pullRequestMaps[directory] = nil }
            }
            if let failed = lookupFailures[directory], failed != identity { lookupFailures[directory] = nil }
            if identities[directory] != identity { identities[directory] = identity }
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
            clearLookupFailure(for: directory)
            return
        }
        if watches[directory]?.fetchedMembers != Self.lookedUp(in: snapshot),
           retriesFailedLookup || lookupFailures[directory] == nil {
            fetchPullRequests(directory)
        }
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
        guard !members.isEmpty else {
            watches[directory]?.fetchedMembers = members
            if pullRequestMaps[directory] != [:] { pullRequestMaps[directory] = [:] }
            clearLookupFailure(for: directory)
            return
        }
        let lookup = Lookup(
            repository: ForgeIdentity(originURL: watch.originURL, forge: watch.forge),
            clone: commonDirectories[directory] ?? directory,
            members: members
        )
        if let answer = answers[lookup], isCurrent(answer) {
            publish(answer, to: lookup, for: directory)
            return
        }
        fetching.insert(directory)
        waiting[lookup, default: []].insert(directory)
        guard waiting[lookup]?.count == 1 else { return }
        track { [self] in
            let result = try? await client.fetchPullRequests(forBranches: members, in: directory)
            guard !Task.isCancelled else { return }
            let answer = Answer(pullRequests: result?.compactMapValues(\.self), date: now())
            answers[lookup] = answer
            for directory in waiting.removeValue(forKey: lookup) ?? [] {
                fetching.remove(directory)
                publish(answer, to: lookup, for: directory)
            }
        }
    }

    private func isCurrent(_ answer: Answer) -> Bool {
        let interval = answer.pullRequests == nil ? Self.pollInterval : Self.forgePollInterval
        return now().timeIntervalSince(answer.date) < interval
    }

    private func publish(_ answer: Answer, to lookup: Lookup, for directory: String) {
        guard let watch = watches[directory] else { return }
        guard ForgeIdentity(originURL: watch.originURL, forge: watch.forge) == lookup.repository else {
            fetchPullRequests(directory)
            return
        }
        guard let map = answer.pullRequests else {
            // Keeps the last answer on screen, and unfetched so the next poll retries.
            watches[directory]?.fetchedMembers = nil
            if lookupFailures[directory] != lookup.repository { lookupFailures[directory] = lookup.repository }
            return
        }
        lookupIdentities[directory] = lookup.repository
        watches[directory]?.fetchedMembers = lookup.members
        clearLookupFailure(for: directory)
        if pullRequestMaps[directory] != map { pullRequestMaps[directory] = map }
        if let latest = snapshots[directory], Self.lookedUp(in: latest) != lookup.members { fetchPullRequests(directory) }
    }

    private func clearLookupFailure(for directory: String) {
        if lookupFailures[directory] != nil { lookupFailures[directory] = nil }
    }

    private static func lookedUp(in snapshot: StackSnapshot) -> [String] {
        snapshot.pushed.sorted(by: StackJSON.codePointPrecedes)
    }

    private func startPollingIfNeeded() {
        if stackPoll == nil { scheduleStackPoll() }
        if forgePoll == nil { scheduleForgePoll() }
    }

    private func scheduleStackPoll() {
        let id = UUID()
        stackPoll = Poll(id: id, cancel: pollScheduler.schedule(after: .seconds(Self.pollInterval)) { [weak self] in
            Task { @MainActor in
                guard let self, self.stackPoll?.id == id else { return }
                self.scheduleStackPoll()
                self.pollStacks()
            }
        })
    }

    private func scheduleForgePoll() {
        let id = UUID()
        forgePoll = Poll(id: id, cancel: pollScheduler.schedule(after: .seconds(Self.forgePollInterval)) { [weak self] in
            Task { @MainActor in
                guard let self, self.forgePoll?.id == id else { return }
                self.scheduleForgePoll()
                self.pollForges()
            }
        })
    }

    func pollStacks() {
        answers = answers.filter { $0.value.pullRequests != nil }
        for directory in watches.keys { refreshIfStackMayExist(directory, retriesFailedLookup: true) }
    }

    func pollForges() {
        answers.removeAll()
        for directory in watches.keys { fetchPullRequests(directory) }
    }

    private func stopPolling() {
        stackPoll?.cancel()
        stackPoll = nil
        forgePoll?.cancel()
        forgePoll = nil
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
        while !work.isEmpty || !pending.isEmpty {
            for task in pending.values { await task.value }
            let inFlight = work.values
            work.removeAll()
            for task in inFlight { await task.value }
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
        lookupFailures.removeAll()
        lookupIdentities.removeAll()
        identities.removeAll()
        retryRequested.removeAll()
        forges.removeAll()
        stateDirectories.removeAll()
        commonDirectories.removeAll()
        notRepositories.removeAll()
        loading.removeAll()
        reloadRequested.removeAll()
        fetching.removeAll()
        waiting.removeAll()
        answers.removeAll()
        stopPolling()
    }
}
