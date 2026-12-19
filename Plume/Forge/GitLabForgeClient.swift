import Foundation

nonisolated struct GitLabForgeClient: ForgeClient {
    let host: String
    let project: String
    var run: @Sendable ([String], String) async throws -> Data = {
        try await GHCommand.run(command: $0, in: $1, timeout: .seconds(20))
    }

    func fetchPullRequests(forBranches branches: [String], in repository: String) async throws -> [String: PullRequest?] {
        guard !branches.isEmpty else { return [:] }
        var nodes: [[String: Any]] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let query = GitLabQuery.build(fullPath: project, branches: branches, after: cursor)
            let arguments = ["glab", "api", "--hostname", host, "graphql", "-f", "query=" + query]
            let data = try await run(arguments, repository)
            let page = try GitLabQuery.page(data)
            nodes += page.nodes
            cursor = page.next
            if let cursor, !seen.insert(cursor).inserted { throw GitLabQuery.MalformedResponse() }
        } while cursor != nil
        let requests = try GitLabQuery.requests(in: nodes)
        return Dictionary(uniqueKeysWithValues: Set(branches).map { ($0, requests[$0]) })
    }
}
