import Foundation

/// Builds GitLab's merge request query and normalizes its response into
/// `PullRequest`, so callers never branch on the forge.
nonisolated enum GitLabQuery {
    static let nodeFields = """
        iid state draft conflicts sourceBranch targetBranch webUrl title diffHeadSha \
        approved approvedBy(first: 1) { nodes { username } } \
        changeRequesters(first: 1) { nodes { username } } reviewers(first: 1) { nodes { username } } \
        headPipeline { status path }
        """

    /// One query for every branch. Branch names are inlined as string
    /// literals: glab silently drops list-typed variables passed with `-f`,
    /// which would drop the filter.
    static func build(fullPath: String, branches: [String], after: String? = nil) -> String {
        let branchList = branches.map(GitHubQuery.jsonString).joined(separator: ", ")
        let cursor = after.map { ", after: " + GitHubQuery.jsonString($0) } ?? ""
        return "query { project(fullPath: \(GitHubQuery.jsonString(fullPath))) { "
            + "mergeRequests(sourceBranches: [\(branchList)], first: 50, sort: CREATED_DESC\(cursor)) { pageInfo { hasNextPage endCursor } "
            + "nodes { sourceProjectId targetProjectId \(nodeFields) } } } }"
    }

    struct MalformedResponse: LocalizedError {
        var errorDescription: String? { "GitLab returned an incomplete merge request response." }
    }

    /// Pipeline statuses that fold to pending. CANCELED, SKIPPED and MANUAL
    /// show no checks glyph rather than pretending they ran.
    private static let pendingPipelines: Set<String> = [
        "RUNNING", "PENDING", "CREATED", "PREPARING", "WAITING_FOR_RESOURCE", "SCHEDULED",
    ]

    /// Every source branch present in the response, keyed by branch. Among
    /// several merge requests on one branch an opened one wins, then the
    /// highest iid, compared as a number.
    static func normalize(_ data: Data) throws -> PullRequestMap {
        try requests(in: page(data).nodes)
    }

    static func page(_ data: Data) throws -> (nodes: [[String: Any]], next: String?) {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (root?["errors"] as? [Any] ?? []).isEmpty,
              let project = (root?["data"] as? [String: Any])?["project"] as? [String: Any],
              let connection = project["mergeRequests"] as? [String: Any],
              let nodes = connection["nodes"] as? [[String: Any]]
        else { throw MalformedResponse() }
        let info = connection["pageInfo"] as? [String: Any]
        guard info?["hasNextPage"] as? Bool == true else { return (nodes, nil) }
        guard let cursor = info?["endCursor"] as? String, !cursor.isEmpty else { throw MalformedResponse() }
        return (nodes, cursor)
    }

    static func requests(in nodes: [[String: Any]]) throws -> PullRequestMap {
        var best: [String: (node: [String: Any], rank: (Int, Int))] = [:]
        for node in nodes {
            if let target = node["targetProjectId"] as? Int, node["sourceProjectId"] as? Int != target { continue }
            guard let branch = node["sourceBranch"] as? String else { throw MalformedResponse() }
            let rank = ((node["state"] as? String) == "opened" ? 1 : 0, try iid(of: node))
            if let current = best[branch], current.rank >= rank { continue }
            best[branch] = (node, rank)
        }
        return try best.mapValues { try pullRequest(from: $0.node) }
    }

    /// GitLab's GraphQL reports `iid` as a string.
    private static func iid(of node: [String: Any]) throws -> Int {
        if let number = node["iid"] as? Int { return number }
        if let text = node["iid"] as? String, let number = Int(text) { return number }
        throw MalformedResponse()
    }

    static func pullRequest(from node: [String: Any]) throws -> PullRequest {
        let state: PullRequestState = switch node["state"] as? String {
        case "merged": .merged
        case "closed": .closed
        default: .open
        }

        let approvers = ((node["approvedBy"] as? [String: Any])?["nodes"] as? [Any]) ?? []
        let reviewers = ((node["reviewers"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
        let changeRequesters = ((node["changeRequesters"] as? [String: Any])?["nodes"] as? [Any]) ?? []
        let changesRequested = !changeRequesters.isEmpty
        // GitLab also satisfies approval rules when none apply and nobody has approved.
        let approved = node["approved"] as? Bool == true && !approvers.isEmpty
        let review: ReviewDecision = changesRequested ? .changesRequested : approved ? .approved : .none

        let pipeline = node["headPipeline"] as? [String: Any]
        let status: String? = switch pipeline?["status"] as? String ?? "" {
        case "SUCCESS": "SUCCESS"
        case "FAILED": "FAILURE"
        case let phase where pendingPipelines.contains(phase): "PENDING"
        default: nil
        }
        let requestURL = (node["webUrl"] as? String).flatMap(URL.init(string:))
        let pipelineURL = (pipeline?["path"] as? String).flatMap { URL(string: $0, relativeTo: requestURL)?.absoluteURL }
        let checks = status.map { [CheckContext(name: "pipeline", status: $0, url: pipelineURL)] } ?? []

        return PullRequest(
            number: try iid(of: node),
            state: state,
            isDraft: node["draft"] as? Bool ?? false,
            url: node["webUrl"] as? String,
            title: node["title"] as? String,
            baseRefName: node["targetBranch"] as? String,
            headRefOid: node["diffHeadSha"] as? String,
            reviewDecision: review,
            hasReviewers: changesRequested || !reviewers.isEmpty || !approvers.isEmpty,
            checkContexts: checks,
            hasMergeConflict: node["conflicts"] as? Bool ?? false
        )
    }

    /// The project's full path (`group/sub/repo`) from an ssh or https
    /// origin URL, for GraphQL's `project(fullPath:)`.
    static func fullPath(originURL: String?) -> String? {
        guard let remote = remote(originURL) else { return nil }
        var path = remote.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix(".git") { path.removeLast(4) }
        return path.split(separator: "/").count >= 2 ? path : nil
    }

    static func hostname(originURL: String?) -> String? {
        guard let remote = remote(originURL), let host = remote.host else { return nil }
        if ["http", "https"].contains(remote.scheme?.lowercased() ?? ""), let port = remote.port {
            return "\(host):\(port)"
        }
        return host
    }

    private static func remote(_ origin: String?) -> URLComponents? {
        guard let origin else { return nil }
        if origin.contains("://") {
            guard let url = URLComponents(string: origin), url.host?.isEmpty == false else { return nil }
            return url
        }
        guard let colon = origin.firstIndex(of: ":"), !origin[..<colon].contains("/") else { return nil }
        return URLComponents(string: "ssh://" + origin[..<colon] + "/" + origin[origin.index(after: colon)...])
    }
}
