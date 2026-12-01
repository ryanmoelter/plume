import Foundation
import Testing
@testable import Plume

struct GitLabForgeClientTests {
    @Test func findsMergeRequestsAcrossPagesThroughGlab() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("glab")
        try """
            #!/bin/sh
            set -eu
            test "$1" = api && test "$2" = --hostname && test "$3" = gitlab.example
            test "$4" = graphql && test "$5" = -f
            case "$6" in *'project(fullPath: "group/sub/project")'*) ;; *) exit 1 ;; esac
            case "$6" in
              *'after: "page2"'*)
                echo '{"data":{"project":{"mergeRequests":{"nodes":[{"sourceBranch":"feature","iid":"9","state":"opened"}],"pageInfo":{"hasNextPage":false}}}}}'
                ;;
              *)
                echo '{"data":{"project":{"mergeRequests":{"nodes":[{"sourceBranch":"feature","iid":"10","state":"closed"}],"pageInfo":{"hasNextPage":true,"endCursor":"page2"}}}}}'
                ;;
            esac
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let client = GitLabForgeClient(host: "gitlab.example", project: "group/sub/project") { arguments, path in
            #expect(arguments.first == "glab")
            return try await GHCommand.run(command: [script.path] + arguments.dropFirst(), in: path, timeout: .seconds(10))
        }
        let results = try await client.fetchPullRequests(forBranches: ["feature", "other"], in: directory.path)
        #expect((results["feature"] ?? nil)?.number == 9)
        #expect(results.keys.contains("other"))
        #expect((results["other"] ?? nil) == nil)
    }

    @Test(arguments: [#"{"data":{"project":null}}"#, #"{"errors":[{"message":"not authorized"}]}"#])
    func inaccessibleProjectsDoNotClearExistingMergeRequests(_ response: String) {
        #expect(throws: GitLabQuery.MalformedResponse.self) {
            try GitLabQuery.normalize(Data(response.utf8))
        }
    }

    @Test func onlyTheRepositoryBranchSuppliesConflictsAndPipelineLinks() throws {
        let branch: [String: Any] = [
            "sourceProjectId": 4, "targetProjectId": 4, "sourceBranch": "feature", "iid": "8",
            "state": "opened", "conflicts": true, "webUrl": "https://gitlab.example/group/repo/-/merge_requests/8",
            "headPipeline": ["status": "FAILED", "path": "/group/repo/-/pipelines/99"],
        ]
        var fork = branch
        fork["sourceProjectId"] = 9
        fork["iid"] = "12"
        let requests = try GitLabQuery.requests(in: [fork, branch])
        let request = try #require(requests["feature"])
        #expect(request.number == 8)
        #expect(request.hasMergeConflict)
        #expect(request.checkContexts.first?.url?.absoluteString == "https://gitlab.example/group/repo/-/pipelines/99")
    }

    @Test func remotePortsAndNestedGroups() {
        let ssh = "ssh://git@gitlab.example:2222/group/sub/repo.git"
        let https = "https://gitlab.example:8443/group/sub/repo.git/"
        #expect(GitLabQuery.hostname(originURL: ssh) == "gitlab.example")
        #expect(GitLabQuery.hostname(originURL: https) == "gitlab.example:8443")
        #expect(GitLabQuery.fullPath(originURL: ssh) == "group/sub/repo")
        #expect(GitLabQuery.fullPath(originURL: https) == "group/sub/repo")
    }
}
