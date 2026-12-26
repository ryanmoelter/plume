import Foundation

nonisolated enum GitLabLinkedRequests {
    struct Entry {
        let mention: MentionCandidate.PullRequestEntry
        let author: String?
    }

    static func arguments(host: String, owner: String, repo: String, numbers: [Int]) -> [String] {
        let fields = numbers.map { number in
            "m\(number): mergeRequest(iid: \"\(number)\") { \(GitLabQuery.nodeFields) updatedAt author { username } }"
        }
        let query = "query($path: ID!) { project(fullPath: $path) { \(fields.joined(separator: " ")) } }"
        return ["api", "graphql", "--hostname", host, "-f", "query=\(query)", "-f", "path=\(owner)/\(repo)"]
    }

    static func decode(_ data: Data, numbers: [Int]) throws -> [Int: Entry] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["errors"] as? [Any] ?? []).isEmpty,
              let payload = root["data"] as? [String: Any] else { throw GitLabQuery.MalformedResponse() }
        if payload["project"] is NSNull { return [:] }
        guard let project = payload["project"] as? [String: Any] else { throw GitLabQuery.MalformedResponse() }
        var entries: [Int: Entry] = [:]
        for number in numbers {
            let field = project["m\(number)"]
            if field is NSNull { continue }
            guard let node = field as? [String: Any] else { throw GitLabQuery.MalformedResponse() }
            let pull = try GitLabQuery.pullRequest(from: node)
            guard pull.number == number, let title = pull.title, let url = pull.url else { throw GitLabQuery.MalformedResponse() }
            let updatedAt = (node["updatedAt"] as? String).flatMap { try? Date.ISO8601FormatStyle().parse($0) }
            let mention = MentionCandidate.PullRequestEntry(
                number: number, title: title, url: url, state: pull.state, isDraft: pull.isDraft,
                updatedAt: updatedAt, reviewDecision: pull.reviewDecision, hasReviewers: pull.hasReviewers,
                checkContexts: pull.checkContexts, headBranch: node["sourceBranch"] as? String
            )
            entries[number] = Entry(mention: mention, author: (node["author"] as? [String: Any])?["username"] as? String)
        }
        return entries
    }

    static func fetch(host: String, owner: String, repo: String, numbers: [Int],
                      run: @Sendable ([String]) async throws -> Data,
                      allowsHost: @Sendable (String) async throws -> Bool) async throws -> [Int: Entry] {
        if host != "gitlab.com", try await !allowsHost(host) { return [:] }
        return try await decode(run(arguments(host: host, owner: owner, repo: repo, numbers: numbers)), numbers: numbers)
    }

    static func run(_ arguments: [String]) async throws -> Data {
        try await GHCommand.run(command: ["glab"] + arguments, in: NSHomeDirectory(), timeout: .seconds(15))
    }
}

private actor GitLabHostInventory {
    static let shared = GitLabHostInventory()
    private var lookup: (started: ContinuousClock.Instant, task: Task<Set<String>, Error>)?

    func configured() async throws -> Set<String> {
        if let lookup, lookup.started.duration(to: .now) < .seconds(60) {
            return try await lookup.task.value
        }
        let task = Task {
            // An expired login makes the command exit 1 even when another host is authenticated.
            let data = try await GHCommand.run(
                command: ["glab", "auth", "status", "--all", "--output", "json"],
                in: NSHomeDirectory(), timeout: .seconds(15), acceptingExitCodes: [0, 1]
            )
            struct Inventory: Decodable {
                struct Host: Decodable { let host: String }
                let hosts: [Host]
            }
            let inventory = try JSONDecoder().decode(Inventory.self, from: data)
            return Set(inventory.hosts.map { $0.host.lowercased() })
        }
        lookup = (.now, task)
        return try await task.value
    }
}

nonisolated extension GitLabLinkedRequests {
    static func allowsHost(_ host: String) async throws -> Bool {
        try await GitLabHostInventory.shared.configured().contains(host)
    }
}
