import Foundation

nonisolated enum GitLabLinkedRequests {
    struct Entry {
        let mention: MentionCandidate.PullRequestEntry
        let author: String?
    }

    static func arguments(owner: String, repo: String, numbers: [Int]) -> [String] {
        let fields = numbers.map { number in
            "m\(number): mergeRequest(iid: \"\(number)\") { iid title state draft webUrl updatedAt author { username } "
                + "approvedBy(first: 1) { nodes { username } } "
                + "reviewers(first: 5) { nodes { mergeRequestInteraction { reviewState } } } headPipeline { status } }"
        }
        let query = "query($path: ID!) { project(fullPath: $path) { \(fields.joined(separator: " ")) } }"
        return ["api", "graphql", "--hostname", "gitlab.com", "-f", "query=\(query)", "-f", "path=\(owner)/\(repo)"]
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
                checkContexts: pull.checkContexts
            )
            entries[number] = Entry(mention: mention, author: (node["author"] as? [String: Any])?["username"] as? String)
        }
        return entries
    }

    static func run(_ arguments: [String]) async throws -> Data {
        try await GHCommand.run(command: ["glab"] + arguments, in: NSHomeDirectory(), timeout: .seconds(15))
    }
}
