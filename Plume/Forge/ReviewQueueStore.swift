import Foundation
import Observation

/// The open GitHub pull requests waiting on the viewer, across the projects
/// in Settings ▸ Projects, for Home's Reviews section.
///
/// One `gh api graphql` request per `ReviewQueueQuery.chunkSize` projects
/// answers every group, run and decoded off the main actor. An answer
/// stands for `cacheLifetime`; a failed fetch keeps the last answer and
/// waits longer before asking again with each consecutive failure. A search
/// GitHub refuses keeps that search's last pull requests.
@MainActor
@Observable
final class ReviewQueueStore {
    static let shared = ReviewQueueStore.makeShared()

    static let cacheLifetime: TimeInterval = 120
    /// Half of `cacheLifetime`, so an answer is at most one tick past its
    /// lifetime.
    static let pollInterval: TimeInterval = 60

    /// A project whose origin is on github.com.
    nonisolated struct Repository: Equatable, Hashable, Sendable {
        /// Nil for a fixture repository, which has no folder.
        let root: String?
        /// `owner/name`, lowercased.
        let nameWithOwner: String
    }

    typealias Runner = @Sendable (_ arguments: [String]) async throws -> Data
    typealias Resolver = @Sendable (_ roots: [String], _ configuration: ProjectsConfiguration) async -> [Repository]

    private(set) var repositories: [Repository] = []
    /// Nil until the first answer arrives.
    private(set) var queue: ReviewQueue?
    /// Why the last fetch failed, or why some of its searches did. Cleared
    /// by a fetch whose every search succeeds.
    private(set) var failureMessage: String?
    /// Whether the last answer is missing some searches, whose rows are the
    /// previous answer's.
    private(set) var isPartial = false
    /// Whether the last fetch failed outright, so `queue` is an older answer.
    private(set) var isStale = false
    private(set) var isFetching = false

    /// Called after each fetch settles, for tests.
    @ObservationIgnored var didFetch: (() -> Void)?

    @ObservationIgnored private var askedAt: Date?
    @ObservationIgnored private var askedFor: [Repository] = []
    @ObservationIgnored private var lastPulls: [ReviewQueueSearch: [ReviewQueue.PullRequest]] = [:]
    @ObservationIgnored private var failures = 0
    /// Whether GitHub refused every search of the last answer, which no
    /// quick retry will change, so its backoff never undercuts
    /// `cacheLifetime`.
    @ObservationIgnored private var refusedEverySearch = false

    @ObservationIgnored private let run: Runner
    @ObservationIgnored private let resolve: Resolver
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let isEnabled: @MainActor () -> Bool

    /// `isEnabled` is the Review lab: while it reads false the store neither
    /// resolves projects nor asks GitHub anything.
    init(
        run: @escaping Runner = { try await GHCommand.run(arguments: $0, in: NSHomeDirectory(), timeout: .seconds(20)) },
        resolve: @escaping Resolver = ReviewQueueStore.resolveGitHubRepositories,
        now: @escaping () -> Date = Date.init,
        isEnabled: @escaping @MainActor () -> Bool = { true }
    ) {
        self.run = run
        self.resolve = resolve
        self.now = now
        self.isEnabled = isEnabled
    }

    /// Read in a view body, this observes the Review lab setting.
    var isLabEnabled: Bool { isEnabled() }

    var hasRepositories: Bool { !repositories.isEmpty }

    /// Whether Home shows the section at all: only with the Review lab on,
    /// and once some project is on GitHub.
    var showsQueue: Bool { isLabEnabled && hasRepositories }
    /// False until `track` first resolves, so an empty `repositories` can
    /// still mean "not looked yet".
    private(set) var hasResolved = false

    /// The project a pull request's repository is cloned in, if any.
    func root(for reference: PullRequestReference) -> String? {
        repositories.first { $0.nameWithOwner == "\(reference.owner)/\(reference.repo)" }?.root
    }

    /// Resolves `repoPaths` (the repositories of every task that isn't
    /// archived) and the configured projects to GitHub repositories, then
    /// fetches if due. An archived task's repositories are left out.
    func track(repoPaths: [String], configuration: ProjectsConfiguration) async {
        guard isEnabled() else { return }
        let resolved = await resolve(repoPaths, configuration)
        guard !Task.isCancelled else { return }
        if repositories != resolved { repositories = resolved }
        if !hasResolved { hasResolved = true }
        refreshIfDue()
    }

    /// Fetches when the repositories changed since the last ask, or the last
    /// answer has outlived `cacheLifetime`, or a failure's backoff has ended.
    func refreshIfDue() {
        guard isEnabled(), !repositories.isEmpty, !isFetching else { return }
        if askedFor == repositories, let askedAt {
            let backoff = LinkedPullRequestStore.backoff(afterFailures: failures)
            let wait = failures == 0 ? Self.cacheLifetime : refusedEverySearch ? max(backoff, Self.cacheLifetime) : backoff
            guard now().timeIntervalSince(askedAt) >= wait else { return }
        }
        let names = repositories.map(\.nameWithOwner)
        if askedFor != repositories {
            queue = nil
            isPartial = false
            isStale = false
            failureMessage = nil
            failures = 0
            refusedEverySearch = false
        }
        askedFor = repositories
        askedAt = now()
        isFetching = true
        let run = run
        Task {
            let result = await Task.detached(priority: .utility) {
                await ReviewQueueQuery.fetch(repositories: names, run: run)
            }.value
            finish(result, names: names)
        }
    }

    private func finish(_ result: Result<ReviewQueueAnswer, ReviewQueueFetchError>, names: [String]) {
        isFetching = false
        defer { didFetch?() }
        switch result {
        case .success(let answer):
            let searches = ReviewQueueQuery.searches(repositories: names)
            refusedEverySearch = Set(searches).isSubset(of: answer.failed)
            failures = refusedEverySearch ? failures + 1 : 0
            isStale = false
            let (queue, pulls) = answer.queue(searches: searches, previous: lastPulls)
            lastPulls = pulls
            if self.queue != queue { self.queue = queue }
            isPartial = !answer.failed.isEmpty
            failureMessage = isPartial ? answer.errorMessage ?? "GitHub refused some searches" : nil
        case .failure(let error):
            refusedEverySearch = false
            recordFailure(error.message)
        }
        // The projects changed while this fetch ran.
        if askedFor != repositories { refreshIfDue() }
    }

    private func recordFailure(_ message: String) {
        failures += 1
        isStale = queue != nil
        failureMessage = message
    }

    /// Whether `originURL` is on github.com itself, which is where `gh api
    /// graphql` sends the query. An enterprise host also sniffs as GitHub.
    nonisolated static func isGitHubDotCom(originURL: String?) -> Bool {
        guard let host = GitLabQuery.hostname(originURL: originURL)?.lowercased() else { return false }
        return host == "github.com" || host == "www.github.com" || host == "ssh.github.com"
            || host.hasPrefix("ssh.github.com:")
    }

    /// Every project root among `repoPaths` and the configured projects,
    /// kept when its forge resolves to GitHub and its origin names a
    /// repository on github.com. Runs git, so it hops off the main actor.
    nonisolated static func resolveGitHubRepositories(
        repoPaths: [String],
        configuration: ProjectsConfiguration
    ) async -> [Repository] {
        await Task.detached(priority: .utility) {
            let roots = Set(repoPaths.compactMap(ProjectRoot.containing)).union(configuration.repositories.keys)
            var seen = Set<String>()
            return roots.sorted().compactMap { root -> Repository? in
                let origin = GitRunner.originURL(in: ProjectRoot.repositoryDirectory(forRoot: root))
                let override = configuration.settings(forRepository: root).forge
                guard ForgeKind.resolving(originURL: origin, override: override) == .github,
                      isGitHubDotCom(originURL: origin),
                      let slug = origin.flatMap(PullRequestCheckout.repositorySlug(fromRemoteURL:)),
                      seen.insert(slug).inserted
                else { return nil }
                return Repository(root: root, nameWithOwner: slug)
            }
        }.value
    }

    private static func makeShared() -> ReviewQueueStore {
        let isEnabled: @MainActor () -> Bool = { AppSettings.shared.labsReviewEnabled }
        // The test host opens Home at launch, and must never run `gh`.
        if NSClassFromString("XCTestCase") != nil {
            return ReviewQueueStore(
                run: { _ in throw ForgeError(message: "GitHub is unavailable in tests") },
                resolve: { _, _ in [] },
                isEnabled: isEnabled
            )
        }
        #if DEBUG
        if let fixture = ReviewQueueFixture.fromEnvironment() { return fixture.store(isEnabled: isEnabled) }
        #endif
        return ReviewQueueStore(isEnabled: isEnabled)
    }
}
