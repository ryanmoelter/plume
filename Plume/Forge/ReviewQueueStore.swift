import Foundation
import Observation

/// The open GitHub pull requests waiting on the viewer, across the projects
/// in Settings ▸ Projects, for Home's Reviews section.
///
/// One `gh api graphql` request answers every group. An answer stands for
/// `cacheLifetime`; a failed fetch keeps the last answer and waits longer
/// before asking again with each consecutive failure.
@MainActor
@Observable
final class ReviewQueueStore {
    static let shared = ReviewQueueStore.makeShared()

    static let cacheLifetime: TimeInterval = 120
    /// Half of `cacheLifetime`, so an answer is at most one tick past its
    /// lifetime.
    static let pollInterval: TimeInterval = 60

    /// A project whose origin is on GitHub.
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
    /// The last fetch's failure, cleared by the next success.
    private(set) var failureMessage: String?
    private(set) var isFetching = false

    @ObservationIgnored private var askedAt: Date?
    @ObservationIgnored private var askedFor: [Repository] = []
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var generation = 0

    @ObservationIgnored private let run: Runner
    @ObservationIgnored private let resolve: Resolver
    @ObservationIgnored private let now: () -> Date

    init(
        run: @escaping Runner = { try await GHCommand.run(arguments: $0, in: NSHomeDirectory(), timeout: .seconds(20)) },
        resolve: @escaping Resolver = ReviewQueueStore.resolveGitHubRepositories,
        now: @escaping () -> Date = Date.init
    ) {
        self.run = run
        self.resolve = resolve
        self.now = now
    }

    /// Whether Home shows the section at all: only once some project is on
    /// GitHub.
    var hasRepositories: Bool { !repositories.isEmpty }

    /// The project a pull request's repository is cloned in, if any.
    func root(for reference: PullRequestReference) -> String? {
        repositories.first { $0.nameWithOwner == "\(reference.owner)/\(reference.repo)" }?.root
    }

    /// Resolves `repoPaths` (every task's repositories) and the configured
    /// projects to GitHub repositories, then fetches if due.
    func track(repoPaths: [String], configuration: ProjectsConfiguration) async {
        let resolved = await resolve(repoPaths, configuration)
        guard !Task.isCancelled else { return }
        if repositories != resolved { repositories = resolved }
        refreshIfDue()
    }

    /// Fetches when the repositories changed since the last ask, or the last
    /// answer has outlived `cacheLifetime`, or a failure's backoff has ended.
    func refreshIfDue() {
        guard !repositories.isEmpty, !isFetching else { return }
        if askedFor == repositories, let askedAt {
            let wait = failures > 0 ? LinkedPullRequestStore.backoff(afterFailures: failures) : Self.cacheLifetime
            guard now().timeIntervalSince(askedAt) >= wait else { return }
        }
        guard let request = ReviewQueueQuery.request(repositories: repositories.map(\.nameWithOwner)) else { return }
        if askedFor != repositories { queue = nil }
        askedFor = repositories
        askedAt = now()
        isFetching = true
        generation += 1
        let generation = generation
        let run = run
        Task {
            let result: Result<ReviewQueue?, any Error>
            do {
                result = .success(try ReviewQueueQuery.decode(try await run(request.arguments)))
            } catch {
                // gh exits non-zero when any search errors, with the rest
                // of the answer still on stdout. An empty partial answer
                // could hide every pull request, so it counts as a failure.
                if let output = (error as? ForgeError)?.output,
                   let partial = (try? ReviewQueueQuery.decode(output)) ?? nil, !partial.isEmpty {
                    result = .success(partial)
                } else {
                    result = .failure(error)
                }
            }
            finish(generation, result)
        }
    }

    private func finish(_ generation: Int, _ result: Result<ReviewQueue?, any Error>) {
        guard generation == self.generation else { return }
        isFetching = false
        switch result {
        case .success(let answer?):
            failures = 0
            failureMessage = nil
            if queue != answer { queue = answer }
        case .success(nil):
            recordFailure("GitHub returned no results")
        case .failure(let error):
            recordFailure((error as? ForgeError)?.message ?? error.localizedDescription)
        }
    }

    private func recordFailure(_ message: String) {
        failures += 1
        failureMessage = message
    }

    /// Every project root among `repoPaths` and the configured projects,
    /// kept when its forge resolves to GitHub and its origin names a GitHub
    /// repository. Runs git, so it hops off the main actor.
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
                      let slug = origin.flatMap(PullRequestCheckout.repositorySlug(fromRemoteURL:)),
                      seen.insert(slug).inserted
                else { return nil }
                return Repository(root: root, nameWithOwner: slug)
            }
        }.value
    }

    private static func makeShared() -> ReviewQueueStore {
        #if DEBUG
        if let fixture = ReviewQueueFixture.fromEnvironment() { return fixture.store() }
        #endif
        return ReviewQueueStore()
    }
}
