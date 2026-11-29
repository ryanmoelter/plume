import Foundation
import Testing
@testable import Plume

/// Exercises every read and write against real GitHub through `gh`. Skipped
/// unless `TEST_RUNNER_PLUME_LIVE_GITHUB=1` is set. Writes go only to
/// `ryanmoelter/stack-script-test#11`, which stays open for UI checks; the
/// `plume` reads only refresh the saved fixtures.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PLUME_LIVE_GITHUB"] == "1"))
struct GitHubPullRequestLiveTests {
    private static let sandbox = PullRequestReference(owner: "ryanmoelter", repo: "stack-script-test", number: 11)

    private static func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Forge/\(name).json")
    }

    private func saveFixture(_ reference: PullRequestReference, as name: String) async throws {
        let run = GitHubGraphQL.ghRunner(directory: nil)
        let data = try await run(GitHubPullRequestDetailQuery.detailRequest(reference))
        let object = try JSONSerialization.jsonObject(with: data)
        let pretty = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try pretty.write(to: Self.fixtureURL(name))
        _ = try GitHubPullRequestDetailQuery.decode(data, reference: reference)
    }

    @Test func readsTheSavedFixturePullRequests() async throws {
        try await saveFixture(PullRequestReference(owner: "ryanmoelter", repo: "plume", number: 3), as: "pr-detail-plume-3")
        try await saveFixture(PullRequestReference(owner: "ryanmoelter", repo: "plume", number: 13), as: "pr-detail-plume-13")
    }

    @Test func fetchesEveryPageAtASmallPageSize() async throws {
        let run = GitHubGraphQL.ghRunner(directory: nil)
        let paged = try await GitHubPullRequestDetailQuery.fetch(Self.sandbox, pageSize: 2, run: run)
        let whole = try await GitHubPullRequestDetailQuery.fetch(Self.sandbox, run: run)
        #expect(paged.detail.threads.count > 2)
        #expect(paged.detail.threads.map(\.id) == whole.detail.threads.map(\.id))
        #expect(paged.detail.timeline.map(\.id) == whole.detail.timeline.map(\.id))
    }

    @Test func everyWriteReachesGitHub() async throws {
        let store = PullRequestDetailStore(reference: Self.sandbox, directory: nil)
        await store.refresh()
        let loaded = try #require(store.detail, "\(store.state)")
        print("live: loaded \(loaded.title), \(loaded.threads.count) threads, \(loaded.timeline.count) timeline items")

        let before = Set(loaded.threads.map(\.id))
        try await store.submitReview(PullRequestReviewSubmission(event: .comment, body: "Live check: a review with two threads.", comments: [
            .init(path: "review-live.txt", side: .new, line: 3, body: "A single-line thread."),
            .init(path: "review-live.txt", side: .new, line: 7, startLine: 5, body: "A multi-line thread over lines 5 to 7."),
        ]))
        let reviewed = try #require(store.detail)
        let added = reviewed.threads.filter { !before.contains($0.id) }
        print("live: review added threads \(added.map { "\($0.path):\($0.lines.map { "\($0.lowerBound)-\($0.upperBound)" } ?? "nil")" })")
        #expect(added.count == 2)
        let single = try #require(added.first { $0.startLine == nil })
        let multi = try #require(added.first { $0.startLine != nil })
        #expect(single.line == 3)
        #expect(multi.lines == 5...7)
        #expect(reviewed.timeline.contains { item in
            if case .review(let review) = item { return Set(review.threadIDs) == Set(added.map(\.id)) }
            return false
        })

        try await store.reply(toThread: single.id, body: "A reply.")
        #expect(store.detail?.thread(id: single.id)?.comments.last?.body == "A reply.")

        try await store.setResolved(true, thread: single.id)
        #expect(store.detail?.thread(id: single.id)?.isResolved == true)
        try await store.setResolved(false, thread: single.id)
        #expect(store.detail?.thread(id: single.id)?.isResolved == false)
        try await store.setResolved(true, thread: multi.id)

        try await store.addComment("Live check: a conversation comment.")
        #expect(store.detail?.timeline.contains { item in
            if case .comment(let comment) = item { return comment.body == "Live check: a conversation comment." && !comment.id.contains("_local_") }
            return false
        } == true)

        let labels = try await store.repositoryLabels()
        print("live: repository labels \(labels.map(\.name))")
        let bug = try #require(labels.first { $0.name == "bug" })
        let design = try #require(labels.first { $0.name == "needs-design" })
        let area = try #require(labels.first { $0.name == "area:review" })
        try await store.setLabels([bug, design])
        #expect(Set(store.detail?.labels.map(\.name) ?? []) == ["bug", "needs-design"])
        try await store.setLabels([bug, area])
        #expect(Set(store.detail?.labels.map(\.name) ?? []) == ["bug", "area:review"])

        let users = try await store.assignableUsers(matching: "ryan")
        print("live: assignable \(users.map(\.login))")
        #expect(users.contains { $0.login == "ryanmoelter" })
        try await store.setAssignees(logins: ["ryanmoelter"])
        #expect(store.detail?.assignees.map(\.login) == ["ryanmoelter"])
        try await store.setAssignees(logins: [])
        #expect(store.detail?.assignees.isEmpty == true)

        do {
            try await store.submitReview(PullRequestReviewSubmission(event: .approve))
            Issue.record("GitHub accepted an approval of the viewer's own pull request")
        } catch {
            print("live: approve refused: \(error.localizedDescription)")
            #expect(error.localizedDescription.localizedCaseInsensitiveContains("approve your own pull request"))
            #expect(store.lastError == error.localizedDescription)
        }

        try await saveFixture(Self.sandbox, as: "pr-detail-stack-script-test-11")
    }
}
