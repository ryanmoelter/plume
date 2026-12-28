import Foundation
import Testing
@testable import Plume

/// The `pr-detail-*.json` fixtures are anonymized `gh api graphql` responses to
/// `GitHubPullRequestDetailQuery.detailQuery`, saved by
/// `GitHubPullRequestLiveTests`:
/// - `plume-3`: merged, one review by the author with five outdated threads.
/// - `plume-13`: open and conflicting, six comments, commits split by two
///   force pushes, one check.
/// - `stack-script-test-11`: open, three reviews with two threads each (one
///   single-line, one over lines 5–7), a reply, labels added and removed, an
///   assignee added and removed.
enum PullRequestDetailFixtures {
    static let plume3 = PullRequestReference(owner: "sampleowner", repo: "plume", number: 3)
    static let plume13 = PullRequestReference(owner: "sampleowner", repo: "plume", number: 13)
    static let sandbox = PullRequestReference(owner: "sampleowner", repo: "stack-script-test", number: 11)

    static func data(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Forge/pr-detail-\(name).json")
        return try Data(contentsOf: url)
    }

    static func detail(_ name: String, _ reference: PullRequestReference) throws -> PullRequestDetail {
        try GitHubPullRequestDetailQuery.decode(data(name), reference: reference).detail
    }
}

struct GitHubPullRequestDetailDecodingTests {
    private func events(_ detail: PullRequestDetail) -> [PullRequestDetail.Event.Kind] {
        detail.timeline.compactMap { item in
            if case .event(let event) = item { return event.kind }
            return nil
        }
    }

    private func reviews(_ detail: PullRequestDetail) -> [PullRequestDetail.Review] {
        detail.timeline.compactMap { item in
            if case .review(let review) = item { return review }
            return nil
        }
    }

    @Test func aMergedPullRequestWithOutdatedThreads() throws {
        let detail = try PullRequestDetailFixtures.detail("plume-3", PullRequestDetailFixtures.plume3)
        #expect(detail.id == "PR_kwDOUTJT9s8AAAABGKZ0aA")
        #expect(detail.title == "Prepare docs for outside contributors")
        #expect(detail.state == .merged)
        #expect(detail.author?.login == "sampleowner")
        #expect(detail.author?.name == "Sample Owner")
        #expect(detail.assignees.map(\.login) == ["sampleowner"])
        #expect(detail.checks.isEmpty)
        #expect(detail.mergeability == .unknown)
        #expect(detail.allowedMergeMethods == [.merge, .squash, .rebase])
        #expect(detail.viewer.login == "sampleowner")
        #expect(!detail.viewer.canMerge)

        #expect(detail.threads.map(\.originalLine) == [71, 112, 128, 3, 130])
        #expect(detail.threads.allSatisfy { $0.isOutdated && $0.line == nil && $0.lines == nil && $0.side == .new })
        #expect(detail.threads(in: "docs/releasing.md").count == 2)

        // The author's own review: shown in the timeline, but not as a reviewer.
        #expect(detail.reviewers.isEmpty)
        let review = try #require(reviews(detail).first)
        #expect(review.state == .commented)
        #expect(review.threadIDs == detail.threads.map(\.id))

        let shape = detail.timeline.map { item -> String in
            switch item {
            case .comment: "comment"
            case .review: "review"
            case .commits(let commits): "commits\(commits.count)"
            case .event(let event): "\(event.kind)".components(separatedBy: "(").first!
            }
        }
        #expect(shape == ["assigned", "commits1", "forcePushed", "review", "commits1", "readyForReview", "merged", "closed"])
        #expect(events(detail).contains(.merged(into: "main")))
    }

    @Test func consecutiveCommitsGroupBetweenForcePushes() throws {
        let detail = try PullRequestDetailFixtures.detail("plume-13", PullRequestDetailFixtures.plume13)
        #expect(detail.state == .open)
        #expect(detail.mergeability == .conflicting)
        #expect(detail.mergeStateStatus == .dirty)
        #expect(detail.reviewDecision == .none)
        #expect(detail.checks.map(\.name) == ["Build and test"])
        #expect(detail.checkRollup == .success)

        let groups = detail.timeline.compactMap { item -> [PullRequestDetail.Commit]? in
            if case .commits(let commits) = item { return commits }
            return nil
        }
        #expect(groups.map(\.count) == [20, 4, 1])
        let first = try #require(groups.first?.first)
        #expect(first.abbreviatedOid == "8604482")
        #expect(first.messageHeadline == "Run PlumeTests on macOS in CI")
        #expect(first.author?.login == "samplebot")
        #expect(first.checkRollup == nil)

        let comments = detail.timeline.prefix(6).compactMap { item -> PullRequestDetail.Comment? in
            if case .comment(let comment) = item { return comment }
            return nil
        }
        #expect(comments.count == 6)
        #expect(comments.allSatisfy { $0.databaseID != nil && $0.url != nil && $0.viewerDidAuthor })
        #expect(events(detail).filter { if case .forcePushed = $0 { return true } else { return false } }.count == 2)
        if case .event(let last) = detail.timeline.last { #expect(last.kind == .readyForReview) } else { Issue.record("last item is not an event") }
    }

    @Test func reviewsOwnTheirThreadsAndLabelsDiffInTheTimeline() throws {
        let detail = try PullRequestDetailFixtures.detail("stack-script-test-11", PullRequestDetailFixtures.sandbox)
        #expect(detail.labels.map(\.name) == ["bug", "area:review"])
        #expect(detail.labels.first?.colorHex.count == 6)
        #expect(detail.assignees.isEmpty)
        #expect(!detail.viewer.canReview)
        #expect(detail.viewer.canUpdate && detail.viewer.canEditLabels && detail.viewer.canEditAssignees)

        let single = detail.threads.filter { $0.startLine == nil }
        let multi = detail.threads.filter { $0.startLine != nil }
        #expect(single.count == 3 && single.allSatisfy { $0.line == 3 && $0.lines == 3...3 })
        #expect(multi.count == 3 && multi.allSatisfy { $0.lines == 5...7 })
        #expect(detail.threads.allSatisfy { $0.path == "review-live.txt" && $0.side == .new && $0.diffHunk != nil })

        let replied = try #require(detail.threads.first { $0.comments.count == 2 })
        #expect(replied.comments.map(\.body) == ["A single-line thread.", "A reply."])
        #expect(detail.threads.contains { $0.isResolved && $0.viewerCanResolve })

        let reviews = reviews(detail)
        #expect(reviews.count == 3)
        #expect(reviews.allSatisfy { $0.threadIDs.count == 2 && $0.body == "Live check: a review with two threads." })
        #expect(Set(reviews.flatMap(\.threadIDs)) == Set(detail.threads.map(\.id)))

        let labelEvents = events(detail).compactMap { kind -> String? in
            switch kind {
            case .labeled(let label): "+" + label.name
            case .unlabeled(let label): "-" + label.name
            case .assigned(let login): "assigned " + login
            case .unassigned(let login): "unassigned " + login
            default: nil
            }
        }
        #expect(labelEvents == ["+bug", "+needs-design", "+area:review", "-needs-design", "assigned sampleowner", "unassigned sampleowner"])
    }

    @Test func aRequestedTeamCarriesItsIDForLaterWrites() throws {
        let fetched = try GitHubPullRequestDetailQuery.decode(Data(SyntheticResponse.json.utf8), reference: PullRequestDetailFixtures.sandbox)
        #expect(fetched.teamIDs == ["core": "T_core"])
    }
}

/// A hand-written response for what no saved fixture shows: requested users
/// and teams, others' reviews, pending reviews and an empty review.
enum SyntheticResponse {
    static let json = """
    {"data": {"viewer": {"login": "me"}, "repository": {
      "mergeCommitAllowed": false, "squashMergeAllowed": true, "rebaseMergeAllowed": false, "viewerPermission": "WRITE",
      "pullRequest": {
        "id": "PR_1", "title": "T", "body": "", "url": "https://github.com/a/b/pull/1", "state": "OPEN",
        "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "author": {"__typename": "User", "login": "author"},
        "headRefOid": "abc", "mergeable": "MERGEABLE", "mergeStateStatus": "HAS_HOOKS", "viewerDidAuthor": false,
        "reviewRequests": {"nodes": [
          {"requestedReviewer": {"__typename": "User", "login": "sam", "name": "Sam"}},
          {"requestedReviewer": {"__typename": "Team", "id": "T_core", "slug": "core", "name": "Core"}}
        ]},
        "latestOpinionatedReviews": {"nodes": [{"state": "APPROVED", "author": {"__typename": "User", "login": "alex"}}]},
        "latestReviews": {"nodes": [
          {"state": "COMMENTED", "author": {"__typename": "User", "login": "alex"}},
          {"state": "COMMENTED", "author": {"__typename": "Bot", "login": "copilot"}},
          {"state": "COMMENTED", "author": {"__typename": "User", "login": "author"}},
          {"state": "COMMENTED", "author": {"__typename": "User", "login": "sam"}}
        ]},
        "reviewThreads": {"nodes": [
          {"id": "RT_1", "path": "a.swift", "diffSide": "LEFT", "line": 4, "startLine": 2,
           "comments": {"nodes": [{"id": "C_1", "body": "x", "createdAt": "2026-01-01T00:00:00Z", "pullRequestReview": {"id": "R_threaded"}}]}},
          {"id": "RT_empty", "path": "a.swift", "comments": {"nodes": []}}
        ]},
        "timelineItems": {"nodes": [
          {"__typename": "PullRequestCommit", "commit": {"oid": "c1", "statusCheckRollup": {"state": "FAILURE"}}},
          {"__typename": "PullRequestReview", "id": "R_hidden", "state": "COMMENTED", "body": " ", "viewerDidAuthor": false},
          {"__typename": "PullRequestCommit", "commit": {"oid": "c2", "author": {"name": "No Account"}}},
          {"__typename": "PullRequestReview", "id": "R_threaded", "state": "COMMENTED", "body": "", "submittedAt": "2026-01-01T00:00:00Z"},
          {"__typename": "PullRequestReview", "id": "R_theirs_pending", "state": "PENDING", "body": "draft", "viewerDidAuthor": false},
          {"__typename": "PullRequestReview", "id": "R_mine_pending", "state": "PENDING", "body": "", "viewerDidAuthor": true},
          {"__typename": "ReviewRequestedEvent", "id": "E_1", "createdAt": "2026-01-01T00:00:00Z", "requestedReviewer": {"__typename": "Team", "name": "Core"}},
          {"__typename": "ReviewRequestRemovedEvent", "id": "E_2", "createdAt": "2026-01-01T00:00:00Z", "requestedReviewer": null},
          {"__typename": "BaseRefChangedEvent", "id": "E_3", "createdAt": "2026-01-01T00:00:00Z", "previousRefName": "dev", "currentRefName": "main"},
          {"__typename": "RenamedTitleEvent", "id": "E_4", "createdAt": "2026-01-01T00:00:00Z", "previousTitle": "a", "currentTitle": "b"},
          {"__typename": "ConvertToDraftEvent", "id": "E_5", "createdAt": "2026-01-01T00:00:00Z"},
          {"__typename": "ReopenedEvent", "id": "E_6", "createdAt": "2026-01-01T00:00:00Z"}
        ]}
      }}}}
    """
}

struct GitHubPullRequestAssemblyTests {
    private let detail = try! GitHubPullRequestDetailQuery.decode(Data(SyntheticResponse.json.utf8), reference: PullRequestDetailFixtures.sandbox).detail

    @Test func requestedReviewersStayRequestedAndOthersShowTheirLatestReview() {
        let statuses = detail.reviewers.map { "\($0.displayName):\($0.status)" }
        #expect(statuses == ["sam:requested", "Core:requested", "alex:approved", "copilot:commented"])
        #expect(detail.reviewers.first { $0.displayName == "copilot" }.map { reviewer in
            if case .user(let actor) = reviewer.identity { return actor.isBot }
            return false
        } == true)
    }

    @Test func emptyCommentReviewsWithNoThreadsAreHiddenAndCommitsRegroup() {
        let ids = detail.timeline.map(\.id)
        #expect(ids.first == "commits:c1")
        #expect(!ids.contains("R_hidden"))
        #expect(ids.contains("R_threaded"))
        if case .commits(let commits) = detail.timeline.first {
            #expect(commits.map(\.oid) == ["c1", "c2"])
            #expect(commits.first?.checkRollup == .failure)
            #expect(commits.last?.author?.login == "No Account")
        } else {
            Issue.record("the first item is not a commit group")
        }
    }

    @Test func pendingReviewsShowOnlyToTheirAuthor() {
        let reviews = detail.timeline.compactMap { item -> PullRequestDetail.Review? in
            if case .review(let review) = item { return review }
            return nil
        }
        #expect(reviews.map(\.id) == ["R_threaded", "R_mine_pending"])
        #expect(reviews.last?.state == .pending)
        #expect(reviews.last?.submittedAt == nil)
        #expect(reviews.first?.threadIDs == ["RT_1"])
    }

    @Test func eventsAndThreadsMapToTheModel() throws {
        let kinds = detail.timeline.compactMap { item -> PullRequestDetail.Event.Kind? in
            if case .event(let event) = item { return event.kind }
            return nil
        }
        #expect(kinds == [.reviewRequested("Core"), .reviewRequestRemoved("ghost"), .baseChanged(from: "dev", to: "main"),
                          .renamed(from: "a", to: "b"), .convertedToDraft, .reopened])
        // A thread with no visible comments is dropped.
        #expect(detail.threads.map(\.id) == ["RT_1"])
        let thread = try #require(detail.threads.first)
        #expect(thread.side == .old)
        #expect(thread.lines == 2...4)
    }

    @Test func repositorySettingsAndPermissionsMap() {
        #expect(detail.allowedMergeMethods == [.squash])
        #expect(detail.mergeability == .mergeable)
        #expect(detail.mergeStateStatus == .clean)
        #expect(detail.viewer.login == "me")
        #expect(detail.viewer.canMerge && detail.viewer.canReview && detail.viewer.canEditReviewers)
    }
}

struct GitHubGraphQLTests {
    @Test func ghsPrefixIsStrippedFromItsMessage() {
        let error = ForgeError(message: "gh: Can not approve your own pull request")
        #expect(GitHubGraphQL.message(for: error) == "Can not approve your own pull request")
    }

    private static let shellNoise = """
    .autocomplete__key-bindings:39: terminfo[kcbt]: parameter not set
    /Users/someone/.zshrc:bindkey:56: cannot bind to an empty key sequence
    """

    @Test func loginShellWarningsNeverReachTheMessage() {
        let prefixed = ForgeError(message: Self.shellNoise + "\ngh: Could not resolve to a PullRequest with the number of 9999.")
        #expect(GitHubGraphQL.message(for: prefixed) == "Could not resolve to a PullRequest with the number of 9999.")
        let bare = ForgeError(message: Self.shellNoise + "\nerror connecting to api.github.com")
        #expect(GitHubGraphQL.message(for: bare) == "error connecting to api.github.com")
        #expect(GitHubGraphQL.message(for: ForgeError(message: Self.shellNoise)) == "gh failed with no message.")
    }

    @Test func theResponseOnStdoutWinsOverStderr() {
        let output = Data(#"{"data": {"repository": {"pullRequest": null}}, "errors": [{"type": "NOT_FOUND", "message": "Could not resolve to a PullRequest with the number of 9999."}]}"#.utf8)
        let error = ForgeError(message: Self.shellNoise + "\ngh: Something else", output: output)
        #expect(GitHubGraphQL.message(for: error) == "Could not resolve to a PullRequest with the number of 9999.")
    }

    @Test func aResponseWithErrorsThrowsTheirMessages() {
        let data = Data(#"{"data": null, "errors": [{"message": "One"}, {"message": "Two"}]}"#.utf8)
        #expect(throws: GitHubGraphQLError(message: "One\nTwo")) { try GitHubGraphQL.checkErrors(in: data) }
        #expect(throws: Never.self) { try GitHubGraphQL.checkErrors(in: Data(#"{"data": {}}"#.utf8)) }
    }

    @Test func theDetailRequestNamesThePullRequestAndStartsBothPagesAtTheNewest() throws {
        let request = GitHubPullRequestDetailQuery.detailRequest(PullRequestDetailFixtures.sandbox)
        let body = try JSONDecoder().decode(JSONValue.self, from: request.body())
        #expect(body["variables"] == .object([
            "owner": .string("sampleowner"), "name": .string("stack-script-test"), "number": .number(11),
            "timelineBefore": .null, "threadsBefore": .null,
        ]))
        #expect(String(decoding: try request.body(), as: UTF8.self).contains(#""number":11"#))
        let page = GitHubPullRequestDetailQuery.timelinePageRequest(PullRequestDetailFixtures.sandbox, before: "CURSOR")
        #expect(page.variables["timelineBefore"] == .string("CURSOR"))
        #expect(!page.query.contains("reviewThreads"))
    }

    @Test func eachPageQueryDeclaresOnlyTheCursorItUses() {
        let reference = PullRequestDetailFixtures.sandbox
        let timeline = GitHubPullRequestDetailQuery.timelinePageRequest(reference, before: "T")
        #expect(!timeline.query.contains("$threadsBefore"))
        #expect(timeline.variables["threadsBefore"] == nil)
        let threads = GitHubPullRequestDetailQuery.threadsPageRequest(reference, before: "R")
        #expect(!threads.query.contains("$timelineBefore"))
        #expect(threads.variables["timelineBefore"] == nil)
        #expect(threads.variables["threadsBefore"] == .string("R"))
    }

    @Test func fetchPrependsAnOlderPageOfThreadsAndTimeline() async throws {
        let reference = PullRequestDetailFixtures.sandbox
        let first = try GitHubPullRequestDetailQuery.decode(PullRequestDetailFixtures.data("stack-script-test-11"), reference: reference).detail
        let recorder = RequestRecorder()
        let fetched = try await GitHubPullRequestDetailQuery.fetch(reference, pageSize: 2) { request in
            await recorder.record(request)
            return try PagedResponses.respond(to: request)
        }
        let requests = await recorder.requests
        #expect(requests.count == 3)
        #expect(requests.allSatisfy { $0.query.contains("last: 2,") })
        #expect(requests[1].variables["timelineBefore"] == .string("TIMELINE_2"))
        #expect(requests[2].variables["threadsBefore"] == .string("THREADS_2"))
        #expect(fetched.detail.threads.map(\.id) == ["PRRT_page2"] + first.threads.map(\.id))
        guard case .comment(let oldest) = fetched.detail.timeline.first else {
            Issue.record("expected the older page first")
            return
        }
        #expect(oldest.id == "IC_page2")
        #expect(!fetched.detail.isTimelineTruncated && !fetched.detail.areThreadsTruncated)
    }

    @Test func fetchStopsAtThePageLimitAndMarksWhatItLeftOut() async throws {
        let recorder = RequestRecorder()
        let fetched = try await GitHubPullRequestDetailQuery.fetch(PullRequestDetailFixtures.sandbox, pageSize: 2) { request in
            await recorder.record(request)
            return try PagedResponses.respond(to: request, endless: true)
        }
        let maxPages = GitHubPullRequestDetailQuery.maxPages
        #expect(await recorder.requests.count == 1 + 2 * (maxPages - 1))
        #expect(fetched.detail.isTimelineTruncated && fetched.detail.areThreadsTruncated)
    }
}

private actor RequestRecorder {
    private(set) var requests: [GitHubGraphQLRequest] = []
    func record(_ request: GitHubGraphQLRequest) { requests.append(request) }
}

/// The saved first page with `hasPreviousPage` set on both connections, then one
/// older node per connection on the second page.
private enum PagedResponses {
    static func respond(to request: GitHubGraphQLRequest, endless: Bool = false) throws -> Data {
        let more = endless ? #"{"hasPreviousPage": true, "startCursor": "MORE"}"# : #"{"hasPreviousPage": false, "startCursor": null}"#
        if request.variables["timelineBefore"].flatMap({ $0 == .null ? nil : $0 }) != nil {
            return Data(#"""
            {"data": {"repository": {"pullRequest": {"timelineItems": {"pageInfo": \#(more), "nodes": [
              {"__typename": "IssueComment", "id": "IC_page2", "body": "Older page", "createdAt": "2000-01-01T00:00:00Z"}
            ]}}}}}
            """#.utf8)
        }
        if request.variables["threadsBefore"].flatMap({ $0 == .null ? nil : $0 }) != nil {
            return Data(#"""
            {"data": {"repository": {"pullRequest": {"reviewThreads": {"pageInfo": \#(more), "nodes": [
              {"id": "PRRT_page2", "path": "a.txt", "diffSide": "RIGHT", "line": 1, "comments": {"nodes": [{"id": "C_page2", "body": "x"}]}}
            ]}}}}}
            """#.utf8)
        }
        var object = try JSONSerialization.jsonObject(with: PullRequestDetailFixtures.data("stack-script-test-11")) as! [String: Any]
        var data = object["data"] as! [String: Any]
        var repository = data["repository"] as! [String: Any]
        var pullRequest = repository["pullRequest"] as! [String: Any]
        for (key, cursor) in [("timelineItems", "TIMELINE_2"), ("reviewThreads", "THREADS_2")] {
            var connection = pullRequest[key] as! [String: Any]
            connection["pageInfo"] = ["hasPreviousPage": true, "startCursor": cursor]
            pullRequest[key] = connection
        }
        repository["pullRequest"] = pullRequest
        data["repository"] = repository
        object["data"] = data
        return try JSONSerialization.data(withJSONObject: object)
    }
}
