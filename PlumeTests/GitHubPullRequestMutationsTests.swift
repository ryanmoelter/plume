import Foundation
import Testing
@testable import Plume

struct GitHubPullRequestMutationsTests {
    private func input(_ request: GitHubGraphQLRequest) throws -> JSONValue {
        let body = try JSONDecoder().decode(JSONValue.self, from: request.body())
        return try #require(body["variables"]?["input"])
    }

    private func object(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    @Test func aReviewCarriesItsEventHeadAndThreads() throws {
        let request = GitHubPullRequestMutations.submitReview(pullRequestID: "PR_1", headOid: "abc", PullRequestReviewSubmission(
            event: .comment,
            body: "Looks good",
            comments: [
                .init(path: "a.swift", side: .new, line: 3, body: "one"),
                .init(path: "a.swift", side: .old, line: 5, startLine: 7, body: "many"),
                .init(path: "b.swift", side: .new, line: 9, startLine: 9, body: "same line"),
            ]
        ))
        #expect(request.query.contains("mutation($input: AddPullRequestReviewInput!) { addPullRequestReview(input: $input)"))
        #expect(try input(request) == object("""
        {"pullRequestId": "PR_1", "event": "COMMENT", "body": "Looks good", "commitOID": "abc", "threads": [
          {"path": "a.swift", "line": 3, "side": "RIGHT", "body": "one"},
          {"path": "a.swift", "line": 7, "startLine": 5, "side": "LEFT", "startSide": "LEFT", "body": "many"},
          {"path": "b.swift", "line": 9, "side": "RIGHT", "body": "same line"}
        ]}
        """))
    }

    @Test func approvalAndRequestedChangesNameTheirEvents() throws {
        let approve = GitHubPullRequestMutations.submitReview(pullRequestID: "PR_1", headOid: nil, .init(event: .approve))
        #expect(try input(approve) == object(#"{"pullRequestId": "PR_1", "event": "APPROVE", "body": "", "threads": []}"#))
        let changes = GitHubPullRequestMutations.submitReview(pullRequestID: "PR_1", headOid: "", .init(event: .requestChanges, body: "No"))
        #expect(try input(changes)["event"] == .string("REQUEST_CHANGES"))
        #expect(try input(changes)["commitOID"] == nil)
    }

    @Test func threadWrites() throws {
        let reply = GitHubPullRequestMutations.reply(threadID: "RT_1", body: "Done")
        #expect(reply.query.contains("addPullRequestReviewThreadReply(input: $input)"))
        #expect(try input(reply) == object(#"{"pullRequestReviewThreadId": "RT_1", "body": "Done"}"#))

        let resolve = GitHubPullRequestMutations.setResolved(true, threadID: "RT_1")
        #expect(resolve.query.contains("resolveReviewThread(input: $input)") && !resolve.query.contains("unresolve"))
        #expect(try input(resolve) == object(#"{"threadId": "RT_1"}"#))
        let unresolve = GitHubPullRequestMutations.setResolved(false, threadID: "RT_1")
        #expect(unresolve.query.contains("unresolveReviewThread(input: $input)"))
        #expect(try input(unresolve) == object(#"{"threadId": "RT_1"}"#))
    }

    @Test func conversationCommentNamesThePullRequest() throws {
        let request = GitHubPullRequestMutations.addComment(subjectID: "PR_1", body: "Hi / there")
        #expect(request.query.contains("addComment(input: $input)"))
        #expect(try input(request) == object(#"{"subjectId": "PR_1", "body": "Hi / there"}"#))
        #expect(String(decoding: try request.body(), as: UTF8.self).contains("Hi / there"))
    }

    @Test func labelAssigneeAndReviewerWrites() throws {
        #expect(try input(GitHubPullRequestMutations.addLabels(labelableID: "PR_1", labelIDs: ["L1", "L2"]))
            == object(#"{"labelableId": "PR_1", "labelIds": ["L1", "L2"]}"#))
        #expect(try input(GitHubPullRequestMutations.removeLabels(labelableID: "PR_1", labelIDs: ["L3"]))
            == object(#"{"labelableId": "PR_1", "labelIds": ["L3"]}"#))
        #expect(try input(GitHubPullRequestMutations.addAssignees(assignableID: "PR_1", userIDs: ["U1"]))
            == object(#"{"assignableId": "PR_1", "assigneeIds": ["U1"]}"#))
        #expect(try input(GitHubPullRequestMutations.removeAssignees(assignableID: "PR_1", userIDs: ["U2"]))
            == object(#"{"assignableId": "PR_1", "assigneeIds": ["U2"]}"#))
        let reviews = GitHubPullRequestMutations.requestReviews(pullRequestID: "PR_1", userIDs: ["U1"], teamIDs: ["T1"])
        #expect(reviews.query.contains("requestReviews(input: $input)"))
        #expect(try input(reviews) == object(#"{"pullRequestId": "PR_1", "userIds": ["U1"], "teamIds": ["T1"], "union": false}"#))
    }

    @Test func stateWrites() throws {
        let merge = GitHubPullRequestMutations.merge(pullRequestID: "PR_1", method: .squash, expectedHeadOid: "abc")
        #expect(merge.query.contains("mergePullRequest(input: $input)"))
        #expect(try input(merge) == object(#"{"pullRequestId": "PR_1", "mergeMethod": "SQUASH", "expectedHeadOid": "abc"}"#))
        #expect(try input(GitHubPullRequestMutations.close(pullRequestID: "PR_1")) == object(#"{"pullRequestId": "PR_1"}"#))
        #expect(GitHubPullRequestMutations.close(pullRequestID: "PR_1").query.contains("closePullRequest"))
        #expect(GitHubPullRequestMutations.reopen(pullRequestID: "PR_1").query.contains("reopenPullRequest"))
    }

    @Test func lookups() throws {
        let users = GitHubPullRequestMutations.userIDs(logins: ["sam", "alex"])
        #expect(users.query == #"query($l0: String!, $l1: String!) { u0: user(login: $l0) { id login } u1: user(login: $l1) { id login } }"#)
        #expect(users.variables == ["l0": .string("sam"), "l1": .string("alex")])
        let decoded = try GitHubPullRequestMutations.decodeUserIDs(Data(#"{"data": {"u0": {"id": "U1", "login": "Sam"}, "u1": null}}"#.utf8))
        #expect(decoded == ["sam": "U1"])

        let labels = GitHubPullRequestMutations.repositoryLabels(owner: "a", name: "b", after: "C")
        #expect(labels.variables == ["owner": .string("a"), "name": .string("b"), "after": .string("C")])
        #expect(labels.query.contains("labels(first: 100, after: $after"))
        let assignable = GitHubPullRequestMutations.assignableUsers(owner: "a", name: "b", query: "ry")
        #expect(assignable.variables["query"] == .string("ry"))
        #expect(assignable.query.contains("assignableUsers(query: $query, first: 20)"))
    }

    @Test func diffAddsInDesiredOrderAndRemovesTheRest() {
        let change = GitHubPullRequestMutations.diff(current: ["a", "b", "c"], desired: ["d", "b", "e", "d"])
        #expect(change.added == ["d", "e"])
        #expect(change.removed == ["a", "c"])
        let none = GitHubPullRequestMutations.diff(current: ["a"], desired: ["a"])
        #expect(none.added.isEmpty && none.removed.isEmpty)
    }
}
