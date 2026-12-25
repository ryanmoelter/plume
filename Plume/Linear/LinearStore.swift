import AppKit
import Foundation
import Observation
import os
import Synchronization

/// Where `TranscriptStore` reports the Linear tool calls it finds.
protocol LinearActivitySink: AnyObject {
    func replaceActivity(tabID: UUID, evidence: [LinearEvidence])
    /// Identifiers the conversation's prose names, unfiltered by team key.
    func replaceMentions(tabID: UUID, identifiers: [String])
    func forgetActivity(tabID: UUID)
}

/// The last rate-limit headers per account. The client reports them from
/// whatever thread the response lands on, so a lock rather than an actor hop
/// keeps the budget current before the fetch's own result is handled.
nonisolated final class LinearRateLimitBook: Sendable {
    private let limits = Mutex<[String: LinearRateLimit]>([:])

    func record(_ limit: LinearRateLimit, orgID: String) {
        limits.withLock { $0[orgID] = limit }
    }

    func limit(orgID: String) -> LinearRateLimit? {
        limits.withLock { $0[orgID] }
    }

    func remove(orgID: String) {
        limits.withLock { _ = $0.removeValue(forKey: orgID) }
    }

    func removeAll() {
        limits.withLock { $0.removeAll() }
    }
}

/// One identifier's state, boxed so a row is invalidated only by the issues
/// it reads.
@MainActor
@Observable
private final class LinearStateBox {
    var value: LinearIssueFetchState?
}

/// One tab's agent activity, boxed for the same reason as `LinearStateBox`.
@MainActor
@Observable
private final class LinearActivityBox {
    var evidence: [LinearEvidence] = []
    var mentions: [String] = []
}

/// Keeps every wanted Linear issue's state current across all connected
/// workspaces, and folds agent activity into each tab's links.
///
/// Each workspace keeps a `LinearSyncCache` on disk, refreshed by a delta
/// sync of the issues updated since its cursor; rows read from it. Only an
/// identifier the cache lacks, or one due for verification, is looked up by
/// identifier, and only in the workspaces whose catalog has its team key,
/// batched per workspace with one request in flight each. A state outlives
/// its last owner, so a row a lazy list recycles comes back showing it rather
/// than loading. `docs/linear-sync.md` has the design.
@MainActor
@Observable
final class LinearStore: LinearActivitySink {
    static let shared = LinearStore(cacheDirectory: AppPaths.applicationSupport.appending(path: "linear"))

    static let syncInterval: TimeInterval = 45
    /// Activation syncs closer together than this are skipped, so switching
    /// apps back and forth spends no budget.
    static let activationSyncInterval: TimeInterval = 15
    /// How long a lookup's answer stands before a sync asks again. The delta
    /// sync sees every change but a permanent deletion, which only a lookup
    /// can find.
    static let verifyInterval: TimeInterval = 30 * 60
    /// Pages per delta sync. A longer delta resets the cache to what it fetched.
    static let maxDeltaPages = 5
    static let initialBackoff: TimeInterval = 30
    static let maxBackoff: TimeInterval = 15 * 60
    static let catalogMaxAge: TimeInterval = 6 * 60 * 60
    /// How often a manual link naming an unknown team key may refetch one
    /// workspace's catalog.
    static let catalogDemandInterval: TimeInterval = 5 * 60

    let accounts: LinearAccounts

#if DEBUG
    var browserFixture = LinearBrowserFixture.fromEnvironment()
#endif

    var isBrowserFixture: Bool {
#if DEBUG
        browserFixture != nil
#else
        false
#endif
    }

    var browserAccounts: [LinearAccount] {
#if DEBUG
        if let browserFixture { return [browserFixture.account] }
#endif
        return accounts.accounts
    }

    /// What rows read. Each box is written only when its value changes, and
    /// is kept once made so a view observing it never loses it.
    @ObservationIgnored private var stateBoxes: [String: LinearStateBox] = [:]
    @ObservationIgnored private var activityBoxes: [UUID: LinearActivityBox] = [:]
    private var catalogs: [String: LinearCatalog] = [:]
    private var accountStatuses: [String: LinearAccountStatus] = [:]
    private(set) var teamKeys: Set<String> = []

    /// Persists agent-started issues on the tab, returning false when no
    /// task owns it yet. Setting it reports anything already seen.
    @ObservationIgnored var onAgentStarted: ((UUID, Set<String>) -> Bool)? {
        didSet { reportStartedForEveryTab() }
    }

    @ObservationIgnored private var wantsByOwner: [UUID: Set<String>] = [:]
    @ObservationIgnored private var wantCounts: [String: Int] = [:]
    /// The workspace that answered with the issue, so a key two workspaces
    /// share is queried in both only until one finds it.
    @ObservationIgnored private var issueOwner: [String: String] = [:]
    @ObservationIgnored private var notFoundBy: [String: Set<String>] = [:]
    /// When a workspace last answered for the identifier, so a row coming
    /// back within `verifyInterval` does not refetch.
    @ObservationIgnored private var answeredAt: [String: Date] = [:]
    @ObservationIgnored private var pending: [String: Set<String>] = [:]
    @ObservationIgnored private var scheduled: Set<String> = []
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var catalogInFlight: Set<String> = []
    @ObservationIgnored private var caches: [String: LinearSyncCache] = [:]
    private var tabIssueCacheRevision = 0
    @ObservationIgnored private var cacheLoads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var syncInFlight: Set<String> = []
    @ObservationIgnored private var syncFailures: [String: Int] = [:]
    @ObservationIgnored private var syncBackoffUntil: [String: Date] = [:]
    @ObservationIgnored private var diskSequence = 0
    @ObservationIgnored private var catalogFetchedAt: [String: Date] = [:]
    @ObservationIgnored private var lastCatalogDemand: [String: Date] = [:]
    @ObservationIgnored private var unauthorized: Set<String> = []
    @ObservationIgnored private var pausedUntil: [String: Date] = [:]
    @ObservationIgnored private var lastSyncedAt: [String: Date] = [:]
    /// Bumped when an account's key changes or it is removed, so a request
    /// sent with the old key never applies its answer.
    private(set) var keyRevisions: [String: Int] = [:]
    @ObservationIgnored private var clients: [String: LinearClient] = [:]
    @ObservationIgnored private let rateLimits = LinearRateLimitBook()
    /// Write calls seen per tab, counted, so only a new one triggers an early
    /// refetch.
    @ObservationIgnored private var seenWrites: [UUID: [LinearEvidence: Int]] = [:]
    @ObservationIgnored private var reportedStarted: [UUID: Set<String>] = [:]
    @ObservationIgnored private var decodedLinks: [UUID: (data: Data?, links: LinearTaskLinks)] = [:]
    @ObservationIgnored private var branchCandidates: [String: [String]] = [:]
    @ObservationIgnored private var work: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextWorkID = 0
    @ObservationIgnored private var syncTimer: Timer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var isStarted = false

    @ObservationIgnored private let disk: LinearCacheDisk?
    @ObservationIgnored private let now: () -> Date

    init(
        accounts: LinearAccounts? = nil,
        cacheDirectory: URL?,
        now: @escaping () -> Date = Date.init
    ) {
        let accounts = accounts ?? LinearAccounts()
        self.accounts = accounts
        disk = cacheDirectory.map { LinearCacheDisk(directory: $0) }
        self.now = now
        accounts.onChange = { [weak self] change in self?.accountsDidChange(change) }
    }

    // MARK: - Reading

    var isConfigured: Bool {
#if DEBUG
        if !fixtureTeamKeys.isEmpty { return true }
#endif
        return !accounts.accounts.isEmpty
    }

    func state(for identifier: String) -> LinearIssueFetchState? {
        stateBox(for: identifier.uppercased()).value
    }

    func issueTabTarget(identifier: String, url: URL) -> IssueTabTarget? {
        guard url.host == "linear.app", let slug = url.pathComponents.dropFirst().first,
              let account = browserAccounts.first(where: { $0.urlKey == slug }),
              let cache = caches[account.orgID], let id = cache.issueID(identifier: identifier),
              let issue = cache.issue(identifier: identifier)
        else { return nil }
        var target = IssueTabTarget(orgID: account.orgID, issueID: id, identifier: issue.identifier)
        target.lastStatus = tabIssueStatus(for: target)
        return target
    }

    func tabIssueStatus(for target: IssueTabTarget) -> IssueTabTarget.Status? {
        _ = tabIssueCacheRevision
        guard let cache = caches[target.orgID], let row = cache.issues[target.issueID],
              let issue = cache.issue(id: target.issueID) else { return nil }
        let issueWithProgress = issue.resolvingProgress(in: catalogs[target.orgID].map { [$0] } ?? [])
        return IssueTabTarget.Status(issueWithProgress, updatedAt: row.updatedAt)
    }

    func loadTabIssueCache(orgID: String) async {
        await ensureLoaded(orgID: orgID)
    }

    func accountStatus(orgID: String) -> LinearAccountStatus {
        accountStatuses[orgID] ?? .unknown
    }

    func catalog(orgID: String) -> LinearCatalog? {
        catalogs[orgID]
    }

    /// `issue` with its started progress read from the catalog of the
    /// workspace that answered with it, or of the first one defining its team.
    private func resolvingProgress(_ issue: LinearIssue, requestedAs identifier: String) -> LinearIssue {
        let owner = issueOwner[identifier]
        return issue.resolvingProgress(in: owner.map { id in orderedCatalogs.filter { $0.orgID == id } } ?? orderedCatalogs)
    }

    private func resolvingProgress(_ state: LinearIssueFetchState, requestedAs identifier: String) -> LinearIssueFetchState {
        switch state {
        case .issue(let issue): .issue(resolvingProgress(issue, requestedAs: identifier))
        case .stale(let issue, let reason): .stale(resolvingProgress(issue, requestedAs: identifier), reason: reason)
        default: state
        }
    }

    /// Not observable: read it when showing it.
    func rateLimit(orgID: String) -> LinearRateLimit? {
        rateLimits.limit(orgID: orgID)
    }

    /// Every issue the tab links, classified, from its own activity,
    /// branches and stored links alone. A view may call it from `body`: it
    /// writes only unobserved caches.
    func links(for tab: TaskTab, in task: WorkTask) -> [LinkedLinearIssue] {
        links(for: tab, branches: task.linearBranches(of: tab))
    }

    func links(for tab: TaskTab, branches: [String]) -> [LinkedLinearIssue] {
        let scope = LinearAccountScope.allowedOrgIDs(
            repositories: Self.scopeRepositories(of: tab),
            configuration: AppSettings.shared.projectsConfiguration
        )
        return scoped(unscopedLinks(for: tab, branches: branches), to: scope)
    }

    /// A tab outside any repository takes its task's.
    static func scopeRepositories(of tab: TaskTab) -> [String] {
        tab.repoPath.map { [$0] } ?? tab.task?.tabRepositories ?? []
    }

    /// Whether the issue is working on the tab, ignoring the project's
    /// workspace scope.
    func isWorking(_ identifier: String, on tab: TaskTab, in task: WorkTask) -> Bool {
        let id = identifier.uppercased()
        return unscopedLinks(for: tab, branches: task.linearBranches(of: tab))
            .contains { $0.identifier == id && $0.role == .working }
    }

    /// The task's top-level agent tabs' links, one entry per issue. A child
    /// session's links stay on the child.
    func links(for task: WorkTask) -> [LinkedLinearIssue] {
        links(for: task) { task.linearBranches(of: $0) }
    }

    func links(for task: WorkTask, branches: (TaskTab) -> [String]) -> [LinkedLinearIssue] {
        let tabs = TaskStore.topLevelAgentTabs(of: task)
        guard !tabs.isEmpty else { return legacyLinks(for: task) }
        return Self.union(tabs.map { links(for: $0, branches: branches($0)) })
    }

    /// A task with no agent tab has no tab to hold links or agent activity.
    /// It shows what its branches name and the pins in `WorkTask.integrationsData`
    /// that the migration could not move.
    func legacyLinks(for task: WorkTask) -> [LinkedLinearIssue] {
        let scope = LinearAccountScope.allowedOrgIDs(
            repositories: task.tabRepositories,
            configuration: AppSettings.shared.projectsConfiguration
        )
        return scoped(
            resolvedLinks(
                evidence: [],
                mentions: [],
                branches: task.legacyLinearBranches,
                links: links(of: task.id, data: task.integrationsData)
            ),
            to: scope
        )
    }

    /// Working beats mentioned; sources and subagents combine.
    nonisolated static func union(_ lists: [[LinkedLinearIssue]]) -> [LinkedLinearIssue] {
        var order: [String] = []
        var merged: [String: LinkedLinearIssue] = [:]
        for issue in lists.joined() {
            guard let existing = merged[issue.identifier] else {
                order.append(issue.identifier)
                merged[issue.identifier] = issue
                continue
            }
            var subagents = existing.subagents
            for subagent in issue.subagents where !subagents.contains(subagent) { subagents.append(subagent) }
            merged[issue.identifier] = LinkedLinearIssue(
                identifier: issue.identifier,
                role: existing.role == .working || issue.role == .working ? .working : existing.role,
                sources: existing.sources.union(issue.sources),
                subagents: subagents,
                touchedByMainAgent: existing.touchedByMainAgent || issue.touchedByMainAgent,
                createdByAgent: existing.createdByAgent || issue.createdByAgent
            )
        }
        return order.compactMap { merged[$0] }
    }

    /// The team keys of the workspaces that `repositories`' projects allow,
    /// the scope `links(for:in:)` applies to a tab's `scopeRepositories`.
    func teamKeys(
        forRepositories repositories: [String],
        configuration: ProjectsConfiguration = AppSettings.shared.projectsConfiguration
    ) -> Set<String> {
        guard let scope = LinearAccountScope.allowedOrgIDs(repositories: repositories, configuration: configuration)
        else { return teamKeys }
        return scope.reduce(into: []) { $0.formUnion(catalogs[$1]?.teamKeys ?? []) }
    }

    private func scoped(_ links: [LinkedLinearIssue], to scope: [String]?) -> [LinkedLinearIssue] {
        guard let scope else { return links }
        let catalogs = orderedCatalogs.filter { scope.contains($0.orgID) }
        return links.filter {
            !LinearAccounts.owners(ofTeamKey: LinearIdentifier.teamKey(of: $0.identifier), catalogs: catalogs).isEmpty
        }
    }

    private func unscopedLinks(for tab: TaskTab, branches: [String]) -> [LinkedLinearIssue] {
        let box = activityBox(for: tab.id)
        return resolvedLinks(
            evidence: box.evidence,
            mentions: box.mentions,
            branches: branches,
            links: links(of: tab.id, data: tab.integrationsData)
        )
    }

    private func resolvedLinks(
        evidence: [LinearEvidence],
        mentions: [String],
        branches: [String],
        links: LinearTaskLinks
    ) -> [LinkedLinearIssue] {
        var candidates: [String] = []
        for branch in branches {
            for candidate in identifiers(inBranch: branch) where !candidates.contains(candidate) {
                candidates.append(candidate)
            }
        }
        return LinearLinkResolver.resolve(
            evidence: evidence,
            mentions: mentions,
            branchIdentifiers: candidates,
            links: links,
            catalogs: allCatalogs
        )
    }

    private func links(of ownerID: UUID, data: Data?) -> LinearTaskLinks {
        if let cached = decodedLinks[ownerID], cached.data == data { return cached.links }
        let links = TaskIntegrations.decode(data).linear ?? LinearTaskLinks()
        decodedLinks[ownerID] = (data, links)
        return links
    }

    private func identifiers(inBranch branch: String) -> [String] {
        if let cached = branchCandidates[branch] { return cached }
        let candidates = LinearIdentifier.candidates(inBranch: branch)
        branchCandidates[branch] = candidates
        return candidates
    }

    private func stateBox(for identifier: String) -> LinearStateBox {
        if let box = stateBoxes[identifier] { return box }
        let box = LinearStateBox()
        stateBoxes[identifier] = box
        return box
    }

    private func activityBox(for tabID: UUID) -> LinearActivityBox {
        if let box = activityBoxes[tabID] { return box }
        let box = LinearActivityBox()
        activityBoxes[tabID] = box
        return box
    }

    private func currentState(_ identifier: String) -> LinearIssueFetchState? {
        stateBoxes[identifier]?.value
    }

    private func refreshTeamKeys() {
        var keys = catalogs.values.reduce(into: Set<String>()) { $0.formUnion($1.teamKeys) }
#if DEBUG
        keys.formUnion(fixtureTeamKeys)
#endif
        if keys != teamKeys { teamKeys = keys }
    }

    /// Catalogs in account order, which is the order a shared team key's
    /// workspaces are tried in.
    private var orderedCatalogs: [LinearCatalog] {
        accounts.accounts.compactMap { catalogs[$0.orgID] }
    }

    private var allCatalogs: [LinearCatalog] {
#if DEBUG
        guard !fixtureTeamKeys.isEmpty else { return orderedCatalogs }
        let fixture = LinearCatalog(
            orgID: "fixture",
            teams: fixtureTeamKeys.sorted().map { LinearTeam(id: $0, key: $0, name: $0, states: []) },
            fetchedAt: .distantPast
        )
        return orderedCatalogs + [fixture]
#else
        orderedCatalogs
#endif
    }

    // MARK: - Lifecycle

    /// Loads the disk caches, refreshes catalogs in the background, and
    /// starts syncing. Call once at launch.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        for account in accounts.accounts {
            let orgID = account.orgID
            track { [self] in await ensureLoaded(orgID: orgID) }
            refreshCatalog(orgID: orgID)
        }

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopSyncing() }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncOnActivation()
                    self?.startSyncing()
                }
            },
        ]
        startSyncing()
    }

    private func startSyncing() {
        guard syncTimer == nil else { return }
        // A scheduled timer fires on the main run loop.
        syncTimer = Timer.scheduledTimer(withTimeInterval: Self.syncInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
    }

    private func stopSyncing() {
        syncTimer?.invalidate()
        syncTimer = nil
    }

    /// One sync tick: refreshes stale catalogs and runs a delta sync for
    /// every account with budget to spare and no backoff pending.
    func sync() {
        sync(skippingAccountsSyncedWithin: 0)
    }

    func syncOnActivation() {
        sync(skippingAccountsSyncedWithin: Self.activationSyncInterval)
    }

    private func sync(skippingAccountsSyncedWithin minimumAge: TimeInterval) {
        for account in accounts.accounts {
            let orgID = account.orgID
            if let last = lastSyncedAt[orgID], now().timeIntervalSince(last) < minimumAge { continue }
            lastSyncedAt[orgID] = now()
            let fetchedAt = catalogFetchedAt[orgID] ?? .distantPast
            if now().timeIntervalSince(fetchedAt) >= Self.catalogMaxAge { refreshCatalog(orgID: orgID) }
            guard blocker(orgID: orgID) == nil, !isLowOnBudget(orgID: orgID) else { continue }
            if let until = syncBackoffUntil[orgID], until > now() { continue }
            syncIssues(orgID: orgID)
        }
    }

    // MARK: - Wants

    /// Replaces what `owner` wants fetched. An empty set releases it.
    func setWanted(_ identifiers: Set<String>, owner: UUID) {
        let wanted = Set(identifiers.map { $0.uppercased() })
        let previous = wantsByOwner[owner] ?? []
        guard wanted != previous else { return }
        wantsByOwner[owner] = wanted.isEmpty ? nil : wanted

        for identifier in previous.subtracting(wanted) { release(identifier) }
        var added: [String] = []
        for identifier in wanted.subtracting(previous) {
            wantCounts[identifier, default: 0] += 1
            if wantCounts[identifier] == 1 { added.append(identifier) }
        }
        var lookups: [String] = []
        for identifier in added where !isFixture(identifier) {
            if targets(for: identifier).isEmpty {
                lookups.append(identifier)
                continue
            }
            if publishFromCache(identifier) { continue }
            let current = currentState(identifier)
            if current == nil || current == .noWorkspace { publish(.loading, for: identifier) }
            if !isFresh(identifier) { lookups.append(identifier) }
        }
        request(lookups)
    }

    /// Stops fetching an identifier no one wants, keeping its last state.
    private func release(_ identifier: String) {
        guard let count = wantCounts[identifier] else { return }
        if count > 1 {
            wantCounts[identifier] = count - 1
            return
        }
        wantCounts.removeValue(forKey: identifier)
        notFoundBy.removeValue(forKey: identifier)
    }

    private func isFresh(_ identifier: String) -> Bool {
        guard currentState(identifier) != nil, let answered = answeredAt[identifier] else { return false }
        return now().timeIntervalSince(answered) < Self.verifyInterval
    }

    /// The first target workspace whose cache holds `identifier`.
    private func cachedIssue(_ identifier: String) -> (orgID: String, issue: LinearIssue)? {
        for orgID in targets(for: identifier) {
            if let issue = caches[orgID]?.issue(identifier: identifier) { return (orgID, issue) }
        }
        return nil
    }

    /// Publishes the cached issue, marked stale while its workspace cannot be
    /// asked. False when no target's cache has it.
    private func publishFromCache(_ identifier: String) -> Bool {
        guard let (orgID, issue) = cachedIssue(identifier) else { return false }
        issueOwner[identifier] = orgID
        notFoundBy.removeValue(forKey: identifier)
        if let blocker = blocker(orgID: orgID) {
            publish(.stale(issue, reason: blocker.localizedDescription), for: identifier)
        } else {
            publish(.issue(issue), for: identifier)
        }
        return true
    }

    /// Fetches a manual link's team key's catalogs, for a key no catalog has
    /// yet. Each workspace answers at most once per `catalogDemandInterval`.
    func refreshCatalogIfUnknown(teamKey: String) {
        guard !teamKeys.contains(teamKey.uppercased()) else { return }
        for account in accounts.accounts {
            let orgID = account.orgID
            if let last = lastCatalogDemand[orgID], now().timeIntervalSince(last) < Self.catalogDemandInterval { continue }
            lastCatalogDemand[orgID] = now()
            refreshCatalog(orgID: orgID)
        }
    }

    // MARK: - Fetching

    private func targets(for identifier: String) -> [String] {
        let owners = LinearAccounts.owners(
            ofTeamKey: LinearIdentifier.teamKey(of: identifier),
            catalogs: orderedCatalogs
        )
        if let owner = issueOwner[identifier], owners.contains(owner) { return [owner] }
        return owners
    }

    private func request(_ identifiers: some Sequence<String>) {
        for identifier in identifiers {
            let targets = targets(for: identifier)
            guard !targets.isEmpty else {
                publish(.noWorkspace, for: identifier)
                continue
            }
            if issueOwner[identifier] == nil { notFoundBy[identifier] = [] }
            for orgID in targets {
                pending[orgID, default: []].insert(identifier)
                scheduleFetch(orgID: orgID)
            }
        }
    }

    /// One fetch per account per turn of the run loop, however many rows asked.
    private func scheduleFetch(orgID: String) {
        guard scheduled.insert(orgID).inserted else { return }
        track { [self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            scheduled.remove(orgID)
            fetch(orgID: orgID)
        }
    }

    private func fetch(orgID: String) {
        // Anything still pending is picked up when the request in flight ends.
        guard !inFlight.contains(orgID) else { return }
        let identifiers = (pending.removeValue(forKey: orgID) ?? [])
            .filter { wantCounts[$0] != nil && targets(for: $0).contains(orgID) }
            .sorted()
        guard !identifiers.isEmpty else { return }

        if blocker(orgID: orgID) != nil {
            for identifier in identifiers { publishIfUnanswerable(identifier) }
            return
        }

        inFlight.insert(orgID)
        let generation = generation(orgID: orgID)
        let client = client(for: orgID)
        track { [self] in
            let result: Result<[String: LinearIssueLookup], Error>
            do {
                result = .success(try await client.fetchIssues(identifiers))
            } catch {
                result = .failure(error)
            }
            guard isCurrent(generation, orgID: orgID) else { return }
            inFlight.remove(orgID)
            switch result {
            case .success(let byIdentifier):
                setStatus(.connected, orgID: orgID)
                for identifier in identifiers {
                    switch byIdentifier[identifier] {
                    case .found(let snapshot):
                        applyFound(snapshot, identifier: identifier, orgID: orgID)
                    case .failed(let message):
                        applyFailure(LinearError.failed(message), identifier: identifier, orgID: orgID)
                    case .notFound, nil:
                        applyNotFound(identifier: identifier, orgID: orgID)
                    }
                }
                saveIssues(orgID: orgID)
                tabIssueCacheRevision &+= 1
            case .failure(let error):
                record(error, orgID: orgID)
                for identifier in identifiers {
                    applyFailure(error, identifier: identifier, orgID: orgID)
                }
            }
            if !(pending[orgID]?.isEmpty ?? true) { scheduleFetch(orgID: orgID) }
        }
    }

    private func applyFound(_ snapshot: LinearIssueSnapshot, identifier: String, orgID: String) {
        caches[orgID, default: LinearSyncCache(orgID: orgID)].upsert(snapshot, requestedAs: identifier)
        guard wantCounts[identifier] != nil else { return }
        if let owner = issueOwner[identifier], owner != orgID { return }
        issueOwner[identifier] = orgID
        notFoundBy.removeValue(forKey: identifier)
        answeredAt[identifier] = now()
        publish(.issue(caches[orgID]?.issue(identifier: identifier) ?? snapshot.issue), for: identifier)
    }

    private func applyFailure(_ error: any Error, identifier: String, orgID: String) {
        guard wantCounts[identifier] != nil else { return }
        if let owner = issueOwner[identifier], owner != orgID { return }
        publishFailure(error, for: identifier)
    }

    private func applyNotFound(identifier: String, orgID: String) {
        caches[orgID]?.removeIssue(identifier: identifier)
        guard wantCounts[identifier] != nil else { return }
        if let owner = issueOwner[identifier] {
            guard owner == orgID else { return }
            // The issue moved or was deleted; ask the other workspaces again.
            issueOwner.removeValue(forKey: identifier)
            notFoundBy[identifier] = [orgID]
            let others = targets(for: identifier).filter { $0 != orgID }
            guard others.isEmpty else {
                for other in others {
                    pending[other, default: []].insert(identifier)
                    scheduleFetch(orgID: other)
                }
                return
            }
        } else {
            notFoundBy[identifier, default: []].insert(orgID)
        }
        publishIfUnanswerable(identifier)
    }

    /// Once every target has said not found or cannot be asked, publishes
    /// `.notFound` or the first blocker. Until then a shared team key waits
    /// for the workspaces still answering.
    private func publishIfUnanswerable(_ identifier: String) {
        let targets = targets(for: identifier)
        guard !targets.isEmpty else { return }
        let notFound = notFoundBy[identifier] ?? []
        var firstBlocker: LinearError?
        for orgID in targets where !notFound.contains(orgID) {
            guard let blocker = blocker(orgID: orgID) else { return }
            firstBlocker = firstBlocker ?? blocker
        }
        if let firstBlocker {
            publishFailure(firstBlocker, for: identifier)
        } else {
            answeredAt[identifier] = now()
            publish(.notFound, for: identifier)
        }
    }

    private func publishFailure(_ error: any Error, for identifier: String) {
        if let issue = currentState(identifier)?.issue {
            publish(.stale(issue, reason: error.localizedDescription), for: identifier)
        } else {
            publish(.failing(error), for: identifier)
        }
    }

    /// Why an account cannot be asked right now, if it cannot.
    private func blocker(orgID: String) -> LinearError? {
        if unauthorized.contains(orgID) { return .unauthorized }
        if let until = pausedUntil[orgID] {
            if until > now() { return .rateLimited(until: until) }
            pausedUntil.removeValue(forKey: orgID)
            if case .rateLimited = accountStatus(orgID: orgID) { setStatus(.connected, orgID: orgID) }
        }
        return nil
    }

    /// Below a tenth of the budget, polls wait for the reset so a row the
    /// user just opened still has requests to spend.
    private func isLowOnBudget(orgID: String) -> Bool {
        guard let limit = rateLimits.limit(orgID: orgID), now() < limit.resetAt else { return false }
        return limit.remaining * 10 < limit.limit
    }

    private func record(_ error: any Error, orgID: String) {
        switch error as? LinearError {
        case .unauthorized:
            unauthorized.insert(orgID)
            setStatus(.unauthorized, orgID: orgID)
        case .rateLimited(let until):
            pausedUntil[orgID] = until
            setStatus(.rateLimited(until: until), orgID: orgID)
        case .failed(let message):
            setStatus(.failed(message), orgID: orgID)
        case nil:
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            setStatus(.failed(error.localizedDescription), orgID: orgID)
        }
    }

    private func client(for orgID: String) -> LinearClient {
        if let client = clients[orgID] { return client }
        let book = rateLimits
        let client = accounts.makeClient(orgID: orgID) { book.record($0, orgID: orgID) }
        clients[orgID] = client
        return client
    }

    func browserRequest<Result: Sendable>(
        orgID: String,
        snapshots: (Result) -> [LinearIssueSnapshot] = { _ in [] },
        perform: (any LinearIssueBrowsing) async throws -> Result
    ) async throws -> Result {
        guard browserAccounts.contains(where: { $0.orgID == orgID }) else {
            throw LinearError.failed("This Linear workspace is no longer connected.")
        }
#if DEBUG
        if let browserFixture { return try await perform(browserFixture) }
#endif
        if let error = blocker(orgID: orgID) { throw error }
        let generation = generation(orgID: orgID)
        await ensureLoaded(orgID: orgID)
        // A deferred Keychain lookup could submit this viewer's draft under a replacement key.
        let key = await Task.detached(priority: .userInitiated) { [secrets = accounts.secrets] in
            secrets.read(account: orgID)
        }.value
        guard isCurrent(generation, orgID: orgID) else { throw CancellationError() }
        let client = accounts.clientFactory({ key }, { [book = rateLimits] in book.record($0, orgID: orgID) })
        guard let browser = client as? any LinearIssueBrowsing else {
            throw LinearError.failed("This client cannot browse Linear issues.")
        }
        do {
            let response = try await perform(browser)
            guard isCurrent(generation, orgID: orgID) else { throw CancellationError() }
            mergeSearchHits(snapshots(response), orgID: orgID)
            return response
        } catch {
            guard isCurrent(generation, orgID: orgID) else { throw CancellationError() }
            switch error as? LinearError {
            case .unauthorized, .rateLimited: record(error, orgID: orgID)
            default: break
            }
            throw error
        }
    }

    // MARK: - Catalogs

    func refreshCatalog(orgID: String) {
        guard !unauthorized.contains(orgID), catalogInFlight.insert(orgID).inserted else { return }
        let generation = generation(orgID: orgID)
        let client = client(for: orgID)
        let fetchedAt = now()
        track { [self] in
            let result: Result<LinearCatalog, Error>
            do {
                result = .success(try await client.fetchCatalog())
            } catch {
                result = .failure(error)
            }
            guard isCurrent(generation, orgID: orgID) else { return }
            catalogInFlight.remove(orgID)
            switch result {
            case .success(let fetched):
                let catalog = LinearCatalog(
                    orgID: orgID, teams: fetched.teams, fetchedAt: fetchedAt, viewerID: fetched.viewerID)
                setStatus(.connected, orgID: orgID)
                install(catalog)
                save(catalog)
            case .failure(let error):
                record(error, orgID: orgID)
            }
        }
    }

    private func install(_ catalog: LinearCatalog) {
        catalogFetchedAt[catalog.orgID] = catalog.fetchedAt
        caches[catalog.orgID]?.install(catalog)
        let installed = catalogs[catalog.orgID]
        guard installed?.teams != catalog.teams || installed?.viewerID != catalog.viewerID else { return }
        catalogs[catalog.orgID] = catalog
        refreshTeamKeys()
        catalogsDidChange()
    }

    /// A catalog decides both routing and whether a requested state means
    /// "started", so a change re-evaluates every want and every tab.
    private func catalogsDidChange() {
        var routable: [String] = []
        for identifier in wantCounts.keys where !isFixture(identifier) {
            if targets(for: identifier).isEmpty {
                publish(.noWorkspace, for: identifier)
            } else if publishFromCache(identifier) {
                continue
            } else if let current = currentState(identifier), current.issue != nil {
                publish(current, for: identifier)
            } else if currentState(identifier) == nil || currentState(identifier) == .noWorkspace {
                publish(.loading, for: identifier)
                routable.append(identifier)
            }
        }
        request(routable)
        reportStartedForEveryTab()
    }

    // MARK: - Delta sync

    private func syncIssues(orgID: String) {
        guard syncInFlight.insert(orgID).inserted else { return }
        let generation = generation(orgID: orgID)
        let client = client(for: orgID)
        track { [self] in
            await ensureLoaded(orgID: orgID)
            guard isCurrent(generation, orgID: orgID) else { return }
            let since = (caches[orgID] ?? LinearSyncCache(orgID: orgID)).deltaLowerBound(now: now())
            let result: Result<LinearDelta, Error>
            do {
                result = .success(try await LinearDelta.fetch(from: client, since: since, maxPages: Self.maxDeltaPages))
            } catch {
                result = .failure(error)
            }
            guard isCurrent(generation, orgID: orgID) else { return }
            syncInFlight.remove(orgID)
            switch result {
            case .success(let delta):
                syncFailures.removeValue(forKey: orgID)
                syncBackoffUntil.removeValue(forKey: orgID)
                setStatus(.connected, orgID: orgID)
                caches[orgID, default: LinearSyncCache(orgID: orgID)]
                    .applyDelta(delta.issues, complete: delta.isComplete, queriedFrom: since)
                saveIssues(orgID: orgID)
                republishWanted(orgID: orgID)
                verifyWanted(orgID: orgID)
            case .failure(let error):
                record(error, orgID: orgID)
                if case .failed? = error as? LinearError { backOff(orgID: orgID) }
                for identifier in wantedIdentifiers(targeting: orgID) where issueOwner[identifier] == orgID {
                    publishFailure(error, for: identifier)
                }
            }
        }
    }

    private func wantedIdentifiers(targeting orgID: String) -> [String] {
        wantCounts.keys.filter { !isFixture($0) && targets(for: $0).contains(orgID) }
    }

    private func republishWanted(orgID: String) {
        tabIssueCacheRevision &+= 1
        for identifier in wantedIdentifiers(targeting: orgID) { _ = publishFromCache(identifier) }
    }

    /// Looks up what the cache cannot vouch for: wanted identifiers it lacks
    /// whose last answer has expired, ones it held until this sync dropped
    /// them, and cached ones not verified within `verifyInterval`.
    private func verifyWanted(orgID: String) {
        let cache = caches[orgID]
        var lookups: [String] = []
        for identifier in wantedIdentifiers(targeting: orgID) {
            let isCached = cache?.issueID(identifier: identifier) != nil
            let wasDropped = !isCached && issueOwner[identifier] == orgID
            let isMissing = !isCached && cachedIssue(identifier) == nil
            if wasDropped || ((isCached || isMissing) && !isFresh(identifier)) {
                lookups.append(identifier)
            }
        }
        guard !lookups.isEmpty else { return }
        pending[orgID, default: []].formUnion(lookups)
        scheduleFetch(orgID: orgID)
    }

    private func backOff(orgID: String) {
        let failures = syncFailures[orgID, default: 0] + 1
        syncFailures[orgID] = failures
        let delay = min(Self.maxBackoff, Self.initialBackoff * pow(2, Double(failures - 1)))
        syncBackoffUntil[orgID] = now().addingTimeInterval(delay)
    }

    // MARK: - Disk

    /// Reads a workspace's catalog and issue cache once, folding them under
    /// whatever the network has already answered.
    private func ensureLoaded(orgID: String) async {
        guard let disk else { return }
        if let load = cacheLoads[orgID] {
            await load.value
            return
        }
        let load = Task { [weak self] in
            async let catalog = disk.loadCatalog(orgID: orgID)
            async let issues = disk.loadIssues(orgID: orgID)
            let loaded = await (catalog, issues)
            guard let self, !Task.isCancelled,
                  self.accounts.accounts.contains(where: { $0.orgID == orgID })
            else { return }
            self.installLoaded(orgID: orgID, catalog: loaded.0, issues: loaded.1)
        }
        cacheLoads[orgID] = load
        await load.value
    }

    private func installLoaded(orgID: String, catalog: LinearCatalog?, issues: LinearSyncCache?) {
        if let issues {
            var merged = issues
            if let held = caches[orgID] {
                merged = held
                merged.absorb(issues)
            }
            caches[orgID] = merged
        }
        if let catalog, catalogs[orgID] == nil {
            install(catalog)
            if !catalog.hasStatePositions {
                catalogFetchedAt[orgID] = .distantPast
                refreshCatalog(orgID: orgID)
            }
        } else if let catalog = catalogs[orgID] {
            caches[orgID]?.install(catalog)
        }
        if issues != nil { republishWanted(orgID: orgID) }
    }

    private func save(_ catalog: LinearCatalog) {
        guard let disk else { return }
        let sequence = nextDiskSequence()
        track { await disk.save(catalog, sequence: sequence) }
    }

    /// Prunes to what is worth keeping, then writes off the main thread.
    private func saveIssues(orgID: String) {
        guard let disk, var cache = caches[orgID] else { return }
        cache.prune(keeping: Set(wantCounts.keys), now: now())
        caches[orgID] = cache
        let sequence = nextDiskSequence()
        track { await disk.save(cache, sequence: sequence) }
    }

    private func nextDiskSequence() -> Int {
        diskSequence += 1
        return diskSequence
    }

    // MARK: - Accounts

    private func accountsDidChange(_ change: LinearAccounts.Change) {
        switch change {
        case .keyChanged(let orgID):
            invalidate(orgID: orgID)
            rateLimits.remove(orgID: orgID)
            setStatus(.unknown, orgID: orgID)
            refreshCatalog(orgID: orgID)
            request(wantCounts.keys.filter { !isFixture($0) && targets(for: $0).contains(orgID) })
        case .removed(let orgID):
            invalidate(orgID: orgID)
            catalogFetchedAt.removeValue(forKey: orgID)
            pending.removeValue(forKey: orgID)
            clients.removeValue(forKey: orgID)
            rateLimits.remove(orgID: orgID)
            accountStatuses.removeValue(forKey: orgID)
            let owned = issueOwner.filter { $0.value == orgID }.keys
            for identifier in owned { issueOwner.removeValue(forKey: identifier) }
            for (identifier, box) in stateBoxes where wantCounts[identifier] == nil && !isFixture(identifier) {
                box.value = nil
            }
            caches.removeValue(forKey: orgID)
            cacheLoads.removeValue(forKey: orgID)?.cancel()
            if let disk {
                let sequence = nextDiskSequence()
                track { await disk.remove(orgID: orgID, sequence: sequence) }
            }
            if catalogs.removeValue(forKey: orgID) != nil {
                refreshTeamKeys()
                catalogsDidChange()
            }
            // A shared key still waiting on the removed workspace's answer
            // would otherwise sit at loading until the next poll.
            let waiting = wantCounts.keys.filter {
                !isFixture($0) && issueOwner[$0] == nil && currentState($0) == .loading
            }
            request(Set(owned.filter { wantCounts[$0] != nil } + waiting).sorted())
        }
    }

    /// Forgets everything the old key learned and drops its requests in
    /// flight, whose answers `isCurrent` then discards.
    private func invalidate(orgID: String) {
        keyRevisions[orgID, default: 0] += 1
        inFlight.remove(orgID)
        catalogInFlight.remove(orgID)
        syncInFlight.remove(orgID)
        syncFailures.removeValue(forKey: orgID)
        syncBackoffUntil.removeValue(forKey: orgID)
        unauthorized.remove(orgID)
        pausedUntil.removeValue(forKey: orgID)
        lastCatalogDemand.removeValue(forKey: orgID)
        lastSyncedAt.removeValue(forKey: orgID)
        answeredAt.removeAll()
        runningSearches.removeValue(forKey: orgID)
        queuedSearches.removeValue(forKey: orgID)
        searchedAt = searchedAt.filter { $0.key.orgID != orgID }
        searchPausedUntil.removeValue(forKey: orgID)
        searchHits.removeValue(forKey: orgID)
    }

    private func generation(orgID: String) -> Int {
        keyRevisions[orgID, default: 0]
    }

    /// Whether a completion may apply: neither cancelled by `reset` nor sent
    /// with a key since changed or removed.
    private func isCurrent(_ generation: Int, orgID: String) -> Bool {
        !Task.isCancelled && self.generation(orgID: orgID) == generation
    }

    private func setStatus(_ status: LinearAccountStatus, orgID: String) {
        guard accountStatus(orgID: orgID) != status else { return }
        accountStatuses[orgID] = status
    }

    // MARK: - Mentions

    /// How long a search's answer stands before the same search is sent again.
    static let searchMemory: TimeInterval = 60
    static let maxSearchHits = 500

    private struct SearchKey: Hashable {
        let orgID: String
        let search: LinearMentionSearch
    }

    /// What searches found this session, per workspace by identifier. Kept
    /// apart from the cache because a save prunes any hit older than the
    /// cache's retention, which is most of what a search finds.
    @ObservationIgnored private var searchHits: [String: [String: LinearIssueSnapshot]] = [:]
    @ObservationIgnored private var searchedAt: [SearchKey: Date] = [:]
    @ObservationIgnored private var searchPausedUntil: [String: Date] = [:]
    @ObservationIgnored private var runningSearches: [String: RunningSearch] = [:]
    /// The latest search that arrived while one was running, per workspace,
    /// and the task that sends it once the running one finishes.
    @ObservationIgnored private var queuedSearches: [String: QueuedSearch] = [:]
    @ObservationIgnored private var nextQueuedSearchID = 0

    private struct RunningSearch {
        let search: LinearMentionSearch
        let task: Task<Void, Never>
    }

    private struct QueuedSearch {
        var search: LinearMentionSearch
        let id: Int
        let run: Task<Void, Never>
    }

    /// Every cached issue and search hit, ranked against a mention query off
    /// the main actor. Starts reading any workspace's disk cache not yet
    /// loaded, so a later call sees it.
    func mentionCandidates(
        matching query: String,
        limit: Int = LinearMentionMatcher.defaultLimit,
        allowing orgIDs: [String]? = nil
    ) async -> [RankedMention] {
        var sources: [MentionSource] = []
        for account in LinearAccountScope.filter(accounts.accounts, allowing: orgIDs) {
            let orgID = account.orgID
            if disk != nil, cacheLoads[orgID] == nil {
                track { [self] in await ensureLoaded(orgID: orgID) }
            }
            sources.append(MentionSource(
                cache: caches[orgID],
                hits: searchHits[orgID] ?? [:],
                catalog: catalogs[orgID]
            ))
        }
        let isBare = query.trimmingCharacters(in: .whitespaces).isEmpty
        return await Task.detached(priority: .userInitiated) {
            LinearMentionMatcher.matches(query, in: Self.mentionIssues(sources, assignedToViewer: isBare), limit: limit)
        }.value
    }

    /// The cached issue or search hit `identifier` names, with no request.
    /// What is known of an issue without a request: its published state,
    /// the sync cache, or a search hit.
    func knownIssue(identifier: String) -> LinearIssue? {
        let identifier = identifier.uppercased()
        if let issue = state(for: identifier)?.issue { return issue }
        if let (orgID, issue) = cachedIssue(identifier) {
            return issue.resolvingProgress(in: catalogs[orgID].map { [$0] } ?? [])
        }
        for account in accounts.accounts {
            if let hit = searchHits[account.orgID]?[identifier] {
                return hit.issue.resolvingProgress(in: catalogs[account.orgID].map { [$0] } ?? [])
            }
        }
        return nil
    }

    func mentionIssue(identifier: String) -> MentionCandidate.LinearIssue? {
        let identifier = identifier.uppercased()
        if let (orgID, _) = cachedIssue(identifier), let cache = caches[orgID],
           let id = cache.issueID(identifier: identifier), let issue = cache.issues[id] {
            return MentionCandidate.LinearIssue(issue, state: cache.states[issue.stateID], catalog: catalogs[orgID])
        }
        for account in accounts.accounts {
            if let hit = searchHits[account.orgID]?[identifier] {
                return MentionCandidate.LinearIssue(hit, catalog: catalogs[account.orgID])
            }
        }
        return nil
    }

    private nonisolated struct MentionSource: Sendable {
        let cache: LinearSyncCache?
        let hits: [String: LinearIssueSnapshot]
        let catalog: LinearCatalog?
    }

    /// With `assignedToViewer`, only the open issues assigned to the API
    /// key's user, which is nothing until the catalog knows who that is.
    private nonisolated static func mentionIssues(
        _ sources: [MentionSource],
        assignedToViewer: Bool
    ) -> [MentionCandidate.LinearIssue] {
        var seen = Set<String>()
        var issues: [MentionCandidate.LinearIssue] = []
        for source in sources {
            let viewerID = source.catalog?.viewerID
            if assignedToViewer, viewerID == nil { continue }
            if let cache = source.cache {
                for issue in cache.issues.values where seen.insert(issue.identifier).inserted {
                    if assignedToViewer, issue.assigneeID != viewerID { continue }
                    issues.append(MentionCandidate.LinearIssue(issue, state: cache.states[issue.stateID], catalog: source.catalog))
                }
            }
            for (identifier, snapshot) in source.hits where seen.insert(identifier).inserted {
                if assignedToViewer, snapshot.assignee?.id != viewerID { continue }
                issues.append(MentionCandidate.LinearIssue(snapshot, catalog: source.catalog))
            }
        }
        return assignedToViewer ? issues.filter(\.isOpen) : issues
    }

    /// Asks Linear for what the cache may lack: a title search, or a lookup
    /// of an exact identifier no cache holds. Returns once the requests that
    /// carry this query have finished, including one that waits behind a
    /// search already running; a later query that replaces it in that queue
    /// is the one it waits for.
    func searchIssues(_ query: String, allowing orgIDs: [String]? = nil) async {
        guard let search = LinearMentionSearch.parse(query, teamKeys: teamKeys) else { return }
        var started: [Task<Void, Never>] = []
        switch search {
        case .identifier(let identifier):
            guard cachedIssue(identifier) == nil,
                  !searchHits.values.contains(where: { $0[identifier] != nil })
            else { return }
            for orgID in targets(for: identifier) where orgIDs?.contains(orgID) ?? true {
                if let task = startSearch(search, orgID: orgID) { started.append(task) }
            }
        case .text(let term, let keys):
            let wholeQuery = query.trimmingCharacters(in: .whitespaces)
            for account in LinearAccountScope.filter(accounts.accounts, allowing: orgIDs) {
                let orgID = account.orgID
                let owned = keys.filter((catalogs[orgID]?.teamKeys ?? []).contains)
                // A workspace without the team reads the first word as part
                // of the title.
                let search: LinearMentionSearch = keys.isEmpty || !owned.isEmpty
                    ? .text(term: term, teamKeys: owned)
                    : .text(term: wholeQuery, teamKeys: [])
                if let task = startSearch(search, orgID: orgID) { started.append(task) }
            }
        }
        for task in started { await task.value }
    }

    private func startSearch(_ search: LinearMentionSearch, orgID: String) -> Task<Void, Never>? {
        guard blocker(orgID: orgID) == nil, !isLowOnBudget(orgID: orgID) else { return nil }
        if let until = searchPausedUntil[orgID] {
            guard until <= now() else { return nil }
            searchPausedUntil.removeValue(forKey: orgID)
        }
        let key = SearchKey(orgID: orgID, search: search)
        if let running = runningSearches[orgID], running.search == search { return running.task }
        if let at = searchedAt[key], now().timeIntervalSince(at) < Self.searchMemory { return nil }
        if let running = runningSearches[orgID] { return queue(search, behind: running.task, orgID: orgID) }
        searchedAt[key] = now()
        let generation = generation(orgID: orgID)
        let client = client(for: orgID)
        let task = track { [self] in
            let result: Result<[LinearIssueSnapshot], Error>
            do {
                switch search {
                case .text(let term, let teamKeys):
                    result = .success(try await client.searchIssues(
                        term: term, teamKeys: teamKeys, first: LinearQuery.searchPageSize))
                case .identifier(let identifier):
                    let lookups = try await client.fetchIssues([identifier])
                    if case .found(let snapshot)? = lookups[identifier] {
                        result = .success([snapshot])
                    } else {
                        result = .success([])
                    }
                }
            } catch {
                result = .failure(error)
            }
            // Hits merged into a cache not yet read from disk would be saved
            // over it.
            await ensureLoaded(orgID: orgID)
            guard isCurrent(generation, orgID: orgID) else { return }
            runningSearches.removeValue(forKey: orgID)
            switch result {
            case .success(let snapshots):
                setStatus(.connected, orgID: orgID)
                mergeSearchHits(snapshots, orgID: orgID)
            case .failure(let error):
                searchedAt.removeValue(forKey: key)
                recordSearchFailure(error, orgID: orgID)
            }
        }
        runningSearches[orgID] = RunningSearch(search: search, task: task)
        return task
    }

    /// Search has its own rate limit, so a rate-limited search pauses only
    /// searches, and any other failure is dropped: a mention is optional, and
    /// neither should stop the workspace's sync or mark it failed.
    private func recordSearchFailure(_ error: any Error, orgID: String) {
        switch error as? LinearError {
        case .unauthorized:
            record(error, orgID: orgID)
        case .rateLimited(let until):
            searchPausedUntil[orgID] = until
        case .failed, nil:
            break
        }
    }

    private func queue(
        _ search: LinearMentionSearch,
        behind running: Task<Void, Never>,
        orgID: String
    ) -> Task<Void, Never> {
        if let queued = queuedSearches[orgID] {
            queuedSearches[orgID]?.search = search
            return queued.run
        }
        nextQueuedSearchID += 1
        let id = nextQueuedSearchID
        let run = track { [self] in
            await running.value
            guard let queued = queuedSearches[orgID], queued.id == id else { return }
            queuedSearches.removeValue(forKey: orgID)
            await startSearch(queued.search, orgID: orgID)?.value
        }
        queuedSearches[orgID] = QueuedSearch(search: search, id: id, run: run)
        return run
    }

    /// Search hits go through `upsert` like any lookup: each is current as
    /// of now, so the cursor rule holds, and a newer snapshot already held
    /// wins.
    private func mergeSearchHits(_ snapshots: [LinearIssueSnapshot], orgID: String) {
        guard !snapshots.isEmpty else { return }
        var hits = searchHits[orgID] ?? [:]
        let wanted = Set(wantCounts.keys)
        var before = caches[orgID] ?? LinearSyncCache(orgID: orgID)
        before.prune(keeping: wanted, now: now())
        var merged = before
        for snapshot in snapshots {
            merged.upsert(snapshot)
            hits[snapshot.issue.identifier.uppercased()] = snapshot
        }
        merged.prune(keeping: wanted, now: now())
        caches[orgID] = merged
        if hits.count > Self.maxSearchHits {
            let newest = hits.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(Self.maxSearchHits)
            hits = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        searchHits[orgID] = hits
        if merged.issues != before.issues || merged.aliases != before.aliases { saveIssues(orgID: orgID) }
        republishWanted(orgID: orgID)
    }

    // MARK: - Agent activity

    func replaceActivity(tabID: UUID, evidence: [LinearEvidence]) {
        let box = activityBox(for: tabID)
        if box.evidence != evidence { box.evidence = evidence }

        // A write counts once its result is in, so the refetch reads what it wrote.
        var writes: [LinearEvidence: Int] = [:]
        for item in evidence where item.isWrite && item.outcome == .succeeded {
            writes[item, default: 0] += 1
        }
        let seen = seenWrites[tabID] ?? [:]
        let fresh = writes.filter { $0.value > seen[$0.key, default: 0] }.keys
        seenWrites[tabID] = writes.isEmpty ? nil : writes
        let refetch = Set(fresh.map { $0.identifier.uppercased() })
            .filter { wantCounts[$0] != nil && !isFixture($0) }
        request(refetch.sorted())

        reportStarted(tabID: tabID)
    }

    func replaceMentions(tabID: UUID, identifiers: [String]) {
        let box = activityBox(for: tabID)
        if box.mentions != identifiers { box.mentions = identifiers }
    }

    func forgetActivity(tabID: UUID) {
        if let box = activityBoxes[tabID], !box.evidence.isEmpty { box.evidence = [] }
        if let box = activityBoxes[tabID], !box.mentions.isEmpty { box.mentions = [] }
        seenWrites.removeValue(forKey: tabID)
        reportedStarted.removeValue(forKey: tabID)
        decodedLinks.removeValue(forKey: tabID)
    }

    /// Drops the decoded links of a task or tab that is going away.
    func forgetLinks(ownerID: UUID) {
        decodedLinks.removeValue(forKey: ownerID)
    }

    private func reportStartedForEveryTab() {
        for (tabID, box) in activityBoxes where !box.evidence.isEmpty { reportStarted(tabID: tabID) }
    }

    /// Reports each identifier at most once per tab, counting a report only
    /// once its tab has taken it.
    private func reportStarted(tabID: UUID) {
        guard let onAgentStarted, let evidence = activityBoxes[tabID]?.evidence, !evidence.isEmpty else { return }
        let started = LinearLinkResolver.startedIdentifiers(evidence: evidence, catalogs: allCatalogs)
        let new = started.subtracting(reportedStarted[tabID] ?? [])
        guard !new.isEmpty, onAgentStarted(tabID, new) else { return }
        reportedStarted[tabID, default: []].formUnion(new)
    }

    // MARK: - Bookkeeping

    private func publish(_ state: LinearIssueFetchState, for identifier: String) {
        let state = resolvingProgress(state, requestedAs: identifier)
        guard wantCounts[identifier] != nil, currentState(identifier) != state else { return }
        stateBox(for: identifier).value = state
    }

    @discardableResult
    private func track(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = nextWorkID
        nextWorkID += 1
        let task = Task { [weak self] in
            await operation()
            self?.work.removeValue(forKey: id)
        }
        work[id] = task
        return task
    }

    /// Awaits every fetch in flight, including any they start. For tests.
    func settle() async {
        while !work.isEmpty {
            let pending = work.values
            work.removeAll()
            for task in pending { await task.value }
        }
    }

    /// Drops everything but the accounts. For tests.
    func reset() {
        for task in work.values { task.cancel() }
        work.removeAll()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        stopSyncing()
        isStarted = false
        stateBoxes.removeAll()
        activityBoxes.removeAll()
        catalogs.removeAll()
        accountStatuses.removeAll()
        wantsByOwner.removeAll()
        wantCounts.removeAll()
        issueOwner.removeAll()
        notFoundBy.removeAll()
        answeredAt.removeAll()
        lastSyncedAt.removeAll()
        decodedLinks.removeAll()
        branchCandidates.removeAll()
        pending.removeAll()
        scheduled.removeAll()
        inFlight.removeAll()
        catalogInFlight.removeAll()
        catalogFetchedAt.removeAll()
        caches.removeAll()
        for load in cacheLoads.values { load.cancel() }
        cacheLoads.removeAll()
        syncInFlight.removeAll()
        syncFailures.removeAll()
        syncBackoffUntil.removeAll()
        lastCatalogDemand.removeAll()
        unauthorized.removeAll()
        pausedUntil.removeAll()
        clients.removeAll()
        rateLimits.removeAll()
        seenWrites.removeAll()
        reportedStarted.removeAll()
        searchHits.removeAll()
        searchedAt.removeAll()
        searchPausedUntil.removeAll()
        runningSearches.removeAll()
        queuedSearches.removeAll()
#if DEBUG
        fixtureIdentifiers.removeAll()
        fixtureTeamKeys.removeAll()
#endif
        refreshTeamKeys()
    }

    private func isFixture(_ identifier: String) -> Bool {
#if DEBUG
        fixtureIdentifiers.contains(identifier)
#else
        false
#endif
    }

#if DEBUG
    @ObservationIgnored private var fixtureIdentifiers: Set<String> = []
    private var fixtureTeamKeys: Set<String> = []

    /// Publishes `state` for `identifier` with no network call, for the DEBUG
    /// sidebar fixture catalog. The Issues fixture gets the issue too, so its
    /// row can open it in a tab.
    func seedFixture(identifier: String, state: LinearIssueFetchState) {
        let key = identifier.uppercased()
        fixtureIdentifiers.insert(key)
        stateBox(for: key).value = state
        guard let browserFixture, case .issue(let issue) = state,
              let snapshot = LinearBrowserFixture.linkedSnapshot(issue) else { return }
        let orgID = browserFixture.account.orgID
        caches[orgID, default: LinearSyncCache(orgID: orgID)].upsert(snapshot)
        track { await browserFixture.addLinked(issue) }
    }

    /// Team keys the fixture catalog treats as known, so its branches and
    /// links resolve without a connected workspace.
    func seedFixtureTeamKeys(_ keys: Set<String>) {
        fixtureTeamKeys.formUnion(keys.map { $0.uppercased() })
        refreshTeamKeys()
    }
#endif
}
