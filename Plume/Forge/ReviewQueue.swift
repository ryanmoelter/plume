import Foundation

/// The open pull requests the review queue lists, in its four groups.
nonisolated struct ReviewQueue: Equatable, Sendable {
    enum Group: String, CaseIterable, Sendable {
        /// The viewer's review is requested directly.
        case requested
        /// The viewer opened it.
        case authored
        /// A team the viewer belongs to is requested, and the viewer isn't.
        case team
        /// The viewer has reviewed it, and no earlier group holds it.
        case reviewed

        var title: String {
            switch self {
            case .requested: "Requested from you"
            case .authored: "Yours"
            case .team: "Requested from your team"
            case .reviewed: "Reviewed by you"
            }
        }

        /// Whether its pull requests still need something from the viewer:
        /// a review, or seeing their own through. A reviewed one doesn't
        /// until it is requested again.
        var isActionable: Bool { self != .reviewed }
    }

    struct PullRequest: Equatable, Sendable, Identifiable {
        let reference: PullRequestReference
        /// `owner/name` as GitHub spells it, which `reference` lowercases.
        let nameWithOwner: String
        let entry: MentionCandidate.PullRequestEntry
        let author: String?
        let headRefName: String?
        let baseRefName: String?
        /// Whether the head branch lives in a fork.
        var isCrossRepository = false
        /// The base repository's default branch.
        var defaultBranch: String?

        var id: String { reference.id }

        /// Whether another pull request based on this one's head branch is
        /// stacked on it. A fork's head, or the default branch (a fork PR
        /// from its `main`, or gitflow's `develop` → `main`), is the base of
        /// unrelated work, not a stack.
        var canParentStack: Bool {
            guard let headRefName, !isCrossRepository else { return false }
            return headRefName != defaultBranch
        }
    }

    /// One row: a lone pull request, or a stack of them shown as its bottom
    /// one, which is the one to review first.
    struct Row: Equatable, Sendable, Identifiable {
        let pullRequest: PullRequest
        /// The rest of the stack, nearest the bottom first.
        let stacked: [PullRequest]

        var id: String { pullRequest.id }
        var stackSize: Int { 1 + stacked.count }

        /// Whether `reference` is this row's pull request or one stacked on it.
        func contains(_ reference: PullRequestReference?) -> Bool {
            ([pullRequest] + stacked).contains { $0.reference == reference }
        }

        var updatedAt: Date {
            ([pullRequest] + stacked).compactMap(\.entry.updatedAt).max() ?? .distantPast
        }
    }

    var requested: [Row] = []
    var authored: [Row] = []
    var team: [Row] = []
    var reviewed: [Row] = []

    func rows(in group: Group) -> [Row] {
        switch group {
        case .requested: requested
        case .authored: authored
        case .team: team
        case .reviewed: reviewed
        }
    }

    var isEmpty: Bool { Group.allCases.allSatisfy { rows(in: $0).isEmpty } }

    /// True when no actionable group has rows, whatever the reviewed group holds.
    var hasNothingToReview: Bool { Group.allCases.filter(\.isActionable).allSatisfy { rows(in: $0).isEmpty } }

    /// `teamOrDirect` is every pull request requesting the viewer's review,
    /// directly or through a team. A pull request lands in the first group
    /// that holds it, so the team and reviewed groups keep only what no
    /// earlier group does.
    static func sectioned(
        requested: [PullRequest],
        authored: [PullRequest],
        teamOrDirect: [PullRequest],
        reviewed: [PullRequest]
    ) -> ReviewQueue {
        var seen = Set<PullRequestReference>()
        func claim(_ pulls: [PullRequest]) -> [PullRequest] {
            pulls.filter { seen.insert($0.reference).inserted }
        }
        let requested = claim(requested)
        let authored = claim(authored)
        let team = claim(teamOrDirect)
        let reviewed = claim(reviewed)
        return ReviewQueue(
            requested: stacked(requested), authored: stacked(authored), team: stacked(team), reviewed: stacked(reviewed)
        )
    }

    /// Folds each stack into one row. A pull request is stacked on another of
    /// the same repository when its base branch is that one's head branch.
    /// Rows are most recently updated first.
    static func stacked(_ pulls: [PullRequest]) -> [Row] {
        func repository(_ pull: PullRequest) -> String { "\(pull.reference.host)/\(pull.reference.owner)/\(pull.reference.repo)" }
        var byHead: [String: [Int]] = [:]
        for (index, pull) in pulls.enumerated() {
            if let head = pull.headRefName { byHead["\(repository(pull)):\(head)", default: []].append(index) }
        }
        func parent(of index: Int) -> Int? {
            let pull = pulls[index]
            guard let base = pull.baseRefName,
                  let candidates = byHead["\(repository(pull)):\(base)"]
            else { return nil }
            return candidates.first { $0 != index && pulls[$0].canParentStack }
        }
        var children: [Int: [Int]] = [:]
        var roots: [Int] = []
        for index in pulls.indices {
            if let parent = parent(of: index) {
                children[parent, default: []].append(index)
            } else {
                roots.append(index)
            }
        }

        var placed = Set<Int>()
        var rows: [Row] = []
        func row(from root: Int) -> Row {
            var order: [Int] = []
            var queue = [root]
            while !queue.isEmpty {
                let index = queue.removeFirst()
                guard placed.insert(index).inserted else { continue }
                order.append(index)
                queue += children[index] ?? []
            }
            return Row(pullRequest: pulls[order[0]], stacked: order.dropFirst().map { pulls[$0] })
        }
        for root in roots { rows.append(row(from: root)) }
        // A cycle of bases has no root, so each cycle folds into one row,
        // led by its first member.
        for index in pulls.indices where !placed.contains(index) { rows.append(row(from: index)) }
        return rows.enumerated()
            .sorted { ($0.element.updatedAt, -$0.offset) > ($1.element.updatedAt, -$1.offset) }
            .map(\.element)
    }
}

/// One search of the review queue's request: one group in one repository,
/// so a repository GitHub refuses costs only its own searches.
nonisolated struct ReviewQueueSearch: Hashable, Sendable {
    let group: ReviewQueue.Group
    /// `owner/name`.
    let repository: String
}

/// What one request answered: each search's pull requests, and the searches
/// GitHub refused, which came back null.
nonisolated struct ReviewQueueAnswer: Equatable, Sendable {
    var pulls: [ReviewQueueSearch: [ReviewQueue.PullRequest]] = [:]
    var failed: Set<ReviewQueueSearch> = []
    /// GitHub's first error message, if it sent any.
    var errorMessage: String?

    /// Every search of `repositories` failed, with `message`.
    static func failing(_ repositories: [String], message: String) -> ReviewQueueAnswer {
        ReviewQueueAnswer(failed: Set(ReviewQueueQuery.searches(repositories: repositories)), errorMessage: message)
    }

    mutating func merge(_ other: ReviewQueueAnswer) {
        pulls.merge(other.pulls) { _, new in new }
        failed.formUnion(other.failed)
        errorMessage = errorMessage ?? other.errorMessage
    }

    /// The queue from this answer, with each failed search's pull requests
    /// taken from `previous` instead. When a repository's `requested` search
    /// failed with nothing to fall back on, its team results are left out,
    /// since they hold its direct requests too, which would read as the
    /// team's.
    func queue(
        searches: [ReviewQueueSearch],
        previous: [ReviewQueueSearch: [ReviewQueue.PullRequest]]
    ) -> (queue: ReviewQueue, pulls: [ReviewQueueSearch: [ReviewQueue.PullRequest]]) {
        var merged: [ReviewQueueSearch: [ReviewQueue.PullRequest]] = [:]
        for search in searches {
            merged[search] = failed.contains(search) ? previous[search] ?? [] : pulls[search] ?? []
        }
        func hidesTeam(_ repository: String) -> Bool {
            let requested = ReviewQueueSearch(group: .requested, repository: repository)
            return failed.contains(requested) && previous[requested] == nil
        }
        func group(_ group: ReviewQueue.Group) -> [ReviewQueue.PullRequest] {
            searches
                .filter { $0.group == group && !(group == .team && hidesTeam($0.repository)) }
                .flatMap { merged[$0] ?? [] }
        }
        let queue = ReviewQueue.sectioned(
            requested: group(.requested),
            authored: group(.authored),
            teamOrDirect: group(.team),
            reviewed: group(.reviewed)
        )
        return (queue, merged)
    }
}

/// The GraphQL requests behind the review queue, and their decoder.
nonisolated enum ReviewQueueQuery {
    static let searchSize = 50
    /// The reviewed search's limit per repository. Smaller, since what the
    /// viewer already reviewed matters least, and every search's `first:`
    /// adds to the request's rate-limit cost.
    static let reviewedSearchSize = 20
    /// Repositories per request. Each has three searches of `searchSize` and
    /// one of `reviewedSearchSize`, whose nodes each open three one-node
    /// connections, so a request asks for about 6,800 nodes, far below
    /// GitHub's limit of 500,000, which fails the whole request rather than
    /// trimming it.
    static let chunkSize = 10

    private static let qualifiers: [(group: ReviewQueue.Group, qualifier: String)] = [
        (.requested, "user-review-requested:@me"),
        (.authored, "author:@me"),
        (.team, "review-requested:@me"),
        // `review-requested` matches team requests as well as direct ones,
        // so this drops everything an earlier group holds, even when that
        // group's search fails. The sort keeps the newest within its smaller
        // `first:`.
        (.reviewed, "reviewed-by:@me -author:@me -review-requested:@me sort:updated-desc"),
    ]

    static func size(of group: ReviewQueue.Group) -> Int {
        group == .reviewed ? reviewedSearchSize : searchSize
    }

    /// A row draws only the checks' aggregate, so this asks for the rollup's
    /// state rather than every check, as `GitHubMentionQuery.statusFields` does.
    /// The aggregate counts every check, so a project's ignored pending checks
    /// still read as pending here.
    private static let nodeFields = GitHubMentionQuery.fields
        + " reviewDecision reviewRequests(first: 1) { totalCount } latestReviews(first: 1) { totalCount }"
        + " commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }"
        + " repository { nameWithOwner defaultBranchRef { name } } author { login }"
        + " headRefName baseRefName isCrossRepository"

    /// Every search for `repositories` (`owner/name`), in the order the
    /// request's aliases name them.
    static func searches(repositories: [String]) -> [ReviewQueueSearch] {
        qualifiers.flatMap { entry in repositories.map { ReviewQueueSearch(group: entry.group, repository: $0) } }
    }

    /// `<group><n>`, for the `n`th repository: `requested0`, `team2`.
    static func alias(_ search: ReviewQueueSearch, in repositories: [String]) -> String {
        "\(search.group.rawValue)\(repositories.firstIndex(of: search.repository) ?? 0)"
    }

    /// `repositories` split into `chunkSize` runs, one request each.
    static func chunks(_ repositories: [String]) -> [[String]] {
        stride(from: 0, to: repositories.count, by: chunkSize).map {
            Array(repositories[$0..<min($0 + chunkSize, repositories.count)])
        }
    }

    /// Runs one request per chunk of `repositories`, one after another, since
    /// GitHub throttles concurrent requests. A chunk that fails outright
    /// fails each of its searches; the fetch fails only when no chunk
    /// answered.
    static func fetch(
        repositories: [String],
        run: ReviewQueueStore.Runner
    ) async -> Result<ReviewQueueAnswer, ReviewQueueFetchError> {
        var merged = ReviewQueueAnswer()
        var answered = false
        var firstFailure: String?
        for chunk in chunks(repositories) {
            guard let request = request(repositories: chunk) else { continue }
            let answer: ReviewQueueAnswer?
            do {
                answer = try decode(try await run(request.arguments), repositories: chunk)
                if answer == nil { firstFailure = firstFailure ?? "GitHub returned no results" }
            } catch {
                // gh exits non-zero when any search errors, with the rest of
                // the answer still on stdout.
                let output = (error as? ForgeError)?.output
                answer = output.flatMap { (try? decode($0, repositories: chunk)) ?? nil }
                if answer == nil {
                    firstFailure = firstFailure ?? (error as? ForgeError)?.message ?? error.localizedDescription
                }
            }
            if let answer {
                answered = true
                merged.merge(answer)
            } else {
                merged.merge(.failing(chunk, message: firstFailure ?? "GitHub returned no results"))
            }
        }
        guard answered else { return .failure(ReviewQueueFetchError(message: firstFailure ?? "GitHub returned no results")) }
        return .success(merged)
    }

    /// Nil with no repositories, since an unscoped search would read all of
    /// GitHub.
    static func request(repositories: [String]) -> GitHubMentionQuery.Request? {
        guard !repositories.isEmpty else { return nil }
        let searches = searches(repositories: repositories)
        let qualifier = Dictionary(uniqueKeysWithValues: qualifiers.map { ($0.group, $0.qualifier) })
        let declarations = searches.indices.map { "$search\($0): String!" }.joined(separator: ", ")
        let fields = searches.enumerated().map { index, search in
            "\(alias(search, in: repositories)): search(query: $search\(index), type: ISSUE, first: \(size(of: search.group))) "
                + "{ nodes { ... on PullRequest { \(nodeFields) } } }"
        }
        return GitHubMentionQuery.Request(
            query: "query(\(declarations)) { \(fields.joined(separator: " ")) }",
            variables: .searches(searches.map {
                "is:pr is:open archived:false \(qualifier[$0.group]!) repo:\($0.repository)"
            })
        )
    }

    private struct Node: Decodable {
        struct Rollup: Decodable { let state: String? }
        struct Commit: Decodable { let statusCheckRollup: Rollup? }
        struct CommitNode: Decodable { let commit: Commit? }
        struct Commits: Decodable { let nodes: [CommitNode]? }
        struct Repository: Decodable {
            struct Branch: Decodable { let name: String? }
            let nameWithOwner: String?
            let defaultBranchRef: Branch?
        }
        struct Author: Decodable { let login: String? }

        let base: GitHubMentionQuery.Node
        let repository: Repository?
        let author: Author?
        let headRefName: String?
        let baseRefName: String?
        let isCrossRepository: Bool?
        let rollupState: String?

        private enum CodingKeys: String, CodingKey {
            case repository, author, headRefName, baseRefName, isCrossRepository, commits
        }

        init(from decoder: Decoder) throws {
            base = try GitHubMentionQuery.Node(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            repository = try container.decodeIfPresent(Repository.self, forKey: .repository)
            author = try container.decodeIfPresent(Author.self, forKey: .author)
            headRefName = try container.decodeIfPresent(String.self, forKey: .headRefName)
            baseRefName = try container.decodeIfPresent(String.self, forKey: .baseRefName)
            isCrossRepository = try container.decodeIfPresent(Bool.self, forKey: .isCrossRepository)
            rollupState = try container.decodeIfPresent(Commits.self, forKey: .commits)?
                .nodes?.first?.commit?.statusCheckRollup?.state
        }

        var pullRequest: ReviewQueue.PullRequest? {
            guard var entry = base.entry,
                  let nameWithOwner = repository?.nameWithOwner
            else { return nil }
            let parts = nameWithOwner.split(separator: "/")
            guard parts.count == 2 else { return nil }
            // `CheckRollup.folding` reads GitHub's rollup states as it reads
            // one check's: SUCCESS passes, FAILURE and ERROR fail, PENDING
            // and EXPECTED wait.
            if let rollupState { entry.checkContexts = [CheckContext(name: "statusCheckRollup", status: rollupState)] }
            return ReviewQueue.PullRequest(
                reference: PullRequestReference(owner: String(parts[0]), repo: String(parts[1]), number: entry.number),
                nameWithOwner: nameWithOwner,
                entry: entry,
                author: author?.login,
                headRefName: headRefName,
                baseRefName: baseRefName,
                isCrossRepository: isCrossRepository ?? false,
                defaultBranch: repository?.defaultBranchRef?.name
            )
        }
    }

    private struct Nodes: Decodable { let nodes: [Node?]? }
    private struct Message: Decodable { let message: String? }
    private struct Envelope: Decodable {
        let data: [String: Nodes?]?
        let errors: [Message]?
    }

    /// Nil when the payload carries no data at all. A search that is null,
    /// or missing, is one GitHub refused.
    static func decode(_ data: Data, repositories: [String]) throws -> ReviewQueueAnswer? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(Envelope.self, from: data)
        guard let results = envelope.data else { return nil }
        var answer = ReviewQueueAnswer(errorMessage: envelope.errors?.compactMap(\.message).first)
        for search in searches(repositories: repositories) {
            if let nodes = results[alias(search, in: repositories)] ?? nil {
                answer.pulls[search] = (nodes.nodes ?? []).compactMap { $0?.pullRequest }
            } else {
                answer.failed.insert(search)
            }
        }
        return answer
    }
}

nonisolated struct ReviewQueueFetchError: Error, Equatable {
    let message: String
}
