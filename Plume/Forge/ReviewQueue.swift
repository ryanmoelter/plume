import Foundation

/// The open pull requests Home's Reviews section lists, in its three groups.
nonisolated struct ReviewQueue: Equatable, Sendable {
    enum Group: String, CaseIterable, Sendable {
        /// The viewer's review is requested directly.
        case requested
        /// The viewer opened it.
        case authored
        /// A team the viewer belongs to is requested, and the viewer isn't.
        case team

        var title: String {
            switch self {
            case .requested: "Requested from you"
            case .authored: "Yours"
            case .team: "Requested from your team"
            }
        }
    }

    struct PullRequest: Equatable, Sendable, Identifiable {
        let reference: PullRequestReference
        let entry: MentionCandidate.PullRequestEntry
        let author: String?
        let headRefName: String?
        let baseRefName: String?

        var id: String { reference.id }
    }

    /// One row: a lone pull request, or a stack of them shown as its bottom
    /// one, which is the one to review first.
    struct Row: Equatable, Sendable, Identifiable {
        let pullRequest: PullRequest
        /// The rest of the stack, nearest the bottom first.
        let stacked: [PullRequest]

        var id: String { pullRequest.id }
        var stackSize: Int { 1 + stacked.count }

        var updatedAt: Date {
            ([pullRequest] + stacked).compactMap(\.entry.updatedAt).max() ?? .distantPast
        }
    }

    var requested: [Row] = []
    var authored: [Row] = []
    var team: [Row] = []

    func rows(in group: Group) -> [Row] {
        switch group {
        case .requested: requested
        case .authored: authored
        case .team: team
        }
    }

    var isEmpty: Bool { requested.isEmpty && authored.isEmpty && team.isEmpty }

    /// `teamOrDirect` is every pull request requesting the viewer's review,
    /// directly or through a team. A pull request lands in the first group
    /// that holds it, so the team group keeps only what no other group does.
    static func sectioned(
        requested: [PullRequest],
        authored: [PullRequest],
        teamOrDirect: [PullRequest]
    ) -> ReviewQueue {
        var seen = Set<PullRequestReference>()
        func claim(_ pulls: [PullRequest]) -> [PullRequest] {
            pulls.filter { seen.insert($0.reference).inserted }
        }
        let requested = claim(requested)
        let authored = claim(authored)
        let team = claim(teamOrDirect)
        return ReviewQueue(requested: stacked(requested), authored: stacked(authored), team: stacked(team))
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
            return candidates.first { $0 != index }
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
        // A cycle of bases has no root; each member left over stands alone.
        for index in pulls.indices where !placed.contains(index) { rows.append(row(from: index)) }
        return rows.enumerated()
            .sorted { ($0.element.updatedAt, -$0.offset) > ($1.element.updatedAt, -$1.offset) }
            .map(\.element)
    }
}

/// The one GraphQL request behind the review queue, and its decoder.
nonisolated enum ReviewQueueQuery {
    static let searchSize = 50
    /// GitHub refuses a search query longer than this.
    static let maxSearchLength = 256

    private static let qualifiers: [(alias: String, qualifier: String)] = [
        ("requested", "user-review-requested:@me"),
        ("authored", "author:@me"),
        ("team", "review-requested:@me"),
    ]

    private static let nodeFields = GitHubMentionQuery.fields + " " + GitHubMentionQuery.statusFields
        + " repository { nameWithOwner } author { login } headRefName baseRefName"

    /// Every search for `repositories` (`owner/name`), each split into as
    /// many searches as keep it under `maxSearchLength`, aliased
    /// `<group><n>`. Nil with no repositories, since an unscoped search would
    /// read all of GitHub.
    static func request(repositories: [String]) -> GitHubMentionQuery.Request? {
        guard !repositories.isEmpty else { return nil }
        var aliases: [String] = []
        var searches: [String] = []
        for (alias, qualifier) in qualifiers {
            let prefix = "is:pr is:open archived:false \(qualifier)"
            for (index, chunk) in chunks(repositories, prefix: prefix).enumerated() {
                aliases.append("\(alias)\(index)")
                searches.append(([prefix] + chunk.map { "repo:\($0)" }).joined(separator: " "))
            }
        }
        let declarations = searches.indices.map { "$search\($0): String!" }.joined(separator: ", ")
        let fields = aliases.enumerated().map { index, alias in
            "\(alias): search(query: $search\(index), type: ISSUE, first: \(searchSize)) "
                + "{ nodes { ... on PullRequest { \(nodeFields) } } }"
        }
        return GitHubMentionQuery.Request(
            query: "query(\(declarations)) { \(fields.joined(separator: " ")) }",
            variables: .searches(searches)
        )
    }

    private static func chunks(_ repositories: [String], prefix: String) -> [[String]] {
        var chunks: [[String]] = []
        var current: [String] = []
        var length = prefix.count
        for repository in repositories {
            let added = " repo:\(repository)".count
            if !current.isEmpty, length + added > maxSearchLength {
                chunks.append(current)
                current = []
                length = prefix.count
            }
            current.append(repository)
            length += added
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private struct Node: Decodable {
        struct Repository: Decodable { let nameWithOwner: String? }
        struct Author: Decodable { let login: String? }

        let base: GitHubMentionQuery.Node
        let repository: Repository?
        let author: Author?
        let headRefName: String?
        let baseRefName: String?

        private enum CodingKeys: String, CodingKey {
            case repository, author, headRefName, baseRefName
        }

        init(from decoder: Decoder) throws {
            base = try GitHubMentionQuery.Node(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            repository = try container.decodeIfPresent(Repository.self, forKey: .repository)
            author = try container.decodeIfPresent(Author.self, forKey: .author)
            headRefName = try container.decodeIfPresent(String.self, forKey: .headRefName)
            baseRefName = try container.decodeIfPresent(String.self, forKey: .baseRefName)
        }

        var pullRequest: ReviewQueue.PullRequest? {
            guard let entry = base.entry,
                  let parts = repository?.nameWithOwner?.split(separator: "/"), parts.count == 2
            else { return nil }
            return ReviewQueue.PullRequest(
                reference: PullRequestReference(owner: String(parts[0]), repo: String(parts[1]), number: entry.number),
                entry: entry,
                author: author?.login,
                headRefName: headRefName,
                baseRefName: baseRefName
            )
        }
    }

    private struct Nodes: Decodable { let nodes: [Node?]? }
    private struct Envelope: Decodable { let data: [String: Nodes?]? }

    /// Nil when the payload carries no data at all. A search GitHub refused
    /// comes back null beside the others, and reads as empty.
    static func decode(_ data: Data) throws -> ReviewQueue? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let searches = try decoder.decode(Envelope.self, from: data).data else { return nil }
        func pulls(_ alias: String) -> [ReviewQueue.PullRequest] {
            searches.keys
                .filter { $0.hasPrefix(alias) && Int($0.dropFirst(alias.count)) != nil }
                .sorted { $0.count != $1.count ? $0.count < $1.count : $0 < $1 }
                .flatMap { (searches[$0] ?? nil)?.nodes ?? [] }
                .compactMap { $0?.pullRequest }
        }
        return ReviewQueue.sectioned(
            requested: pulls("requested"),
            authored: pulls("authored"),
            teamOrDirect: pulls("team")
        )
    }
}
