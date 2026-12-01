import Foundation
import Synchronization
import Testing
@testable import Plume

struct ReviewQueueTests {
    private func pull(
        _ number: Int,
        repo: String = "r",
        head: String? = nil,
        base: String? = "main",
        updated: TimeInterval = 0
    ) -> ReviewQueue.PullRequest {
        ReviewQueue.PullRequest(
            reference: PullRequestReference(owner: "o", repo: repo, number: number),
            entry: .init(
                number: number, title: "PR \(number)", url: "https://github.com/o/\(repo)/pull/\(number)",
                state: .open, isDraft: false, updatedAt: Date(timeIntervalSince1970: updated)
            ),
            author: "someone",
            headRefName: head ?? "branch-\(number)",
            baseRefName: base
        )
    }

    private func numbers(_ rows: [ReviewQueue.Row]) -> [[Int]] {
        rows.map { [$0.pullRequest.reference.number] + $0.stacked.map(\.reference.number) }
    }

    @Test func theTeamGroupDropsWhatIsRequestedDirectly() {
        let queue = ReviewQueue.sectioned(
            requested: [pull(1)],
            authored: [pull(2)],
            teamOrDirect: [pull(1), pull(3)]
        )
        #expect(numbers(queue.requested) == [[1]])
        #expect(numbers(queue.authored) == [[2]])
        #expect(numbers(queue.team) == [[3]])
    }

    @Test func aPullRequestAppearsInOneGroupOnly() {
        let queue = ReviewQueue.sectioned(requested: [pull(1), pull(1)], authored: [pull(1)], teamOrDirect: [pull(1)])
        #expect(numbers(queue.requested) == [[1]])
        #expect(queue.authored.isEmpty)
        #expect(queue.team.isEmpty)
    }

    @Test func aStackFoldsIntoItsBottomPullRequest() {
        let rows = ReviewQueue.stacked([
            pull(3, head: "c", base: "b"),
            pull(1, head: "a", base: "main"),
            pull(2, head: "b", base: "a"),
        ])
        #expect(numbers(rows) == [[1, 2, 3]])
        #expect(rows[0].stackSize == 3)
    }

    @Test func branchesOfTheSameNameInOtherRepositoriesDoNotStack() {
        let rows = ReviewQueue.stacked([
            pull(1, repo: "x", head: "a"),
            pull(2, repo: "y", head: "b", base: "a"),
        ])
        #expect(rows.count == 2)
    }

    @Test func aStackMissingItsMiddleSplitsIntoTwoRows() {
        let rows = ReviewQueue.stacked([
            pull(1, head: "a", base: "main"),
            pull(3, head: "c", base: "b"),
        ])
        #expect(Set(numbers(rows)) == [[1], [3]])
    }

    @Test func aCycleOfBasesStillShowsEveryPullRequest() {
        let rows = ReviewQueue.stacked([pull(1, head: "a", base: "b"), pull(2, head: "b", base: "a")])
        #expect(rows.flatMap { [$0.pullRequest] + $0.stacked }.count == 2)
    }

    @Test func rowsAreMostRecentlyUpdatedFirstByTheirNewestMember() {
        let rows = ReviewQueue.stacked([
            pull(1, head: "a", updated: 10),
            pull(2, head: "b", base: "a", updated: 50),
            pull(5, head: "z", updated: 30),
        ])
        #expect(numbers(rows) == [[1, 2], [5]])
    }

    @Test func noRepositoriesMeansNoRequest() {
        #expect(ReviewQueueQuery.request(repositories: []) == nil)
    }

    @Test func theRequestScopesEachSearchToTheRepositories() throws {
        let request = try #require(ReviewQueueQuery.request(repositories: ["o/a", "o/b"]))
        guard case .searches(let searches) = request.variables else {
            Issue.record("expected searches")
            return
        }
        #expect(searches == [
            "is:pr is:open archived:false user-review-requested:@me repo:o/a repo:o/b",
            "is:pr is:open archived:false author:@me repo:o/a repo:o/b",
            "is:pr is:open archived:false review-requested:@me repo:o/a repo:o/b",
        ])
        #expect(request.query.contains("requested0: search(query: $search0, type: ISSUE, first: 50)"))
        #expect(request.query.contains("team0: search(query: $search2"))
        #expect(request.query.contains("reviewDecision"))
        #expect(request.query.contains("headRefName baseRefName"))
    }

    @Test func manyRepositoriesSplitIntoSearchesUnderTheLengthLimit() throws {
        let repositories = (0..<30).map { "some-owner/repository-\($0)" }
        let request = try #require(ReviewQueueQuery.request(repositories: repositories))
        guard case .searches(let searches) = request.variables else {
            Issue.record("expected searches")
            return
        }
        #expect(searches.count > 3)
        #expect(searches.allSatisfy { $0.count <= ReviewQueueQuery.maxSearchLength })
        let requested = searches.filter { $0.contains("user-review-requested") }
        #expect(requested.flatMap { $0.split(separator: " ").filter { $0.hasPrefix("repo:") } }.count == 30)
        #expect(request.query.contains("requested1: search("))
    }

    #if DEBUG
    @Test func decodesTheSampleFixture() throws {
        let queue = try #require(try ReviewQueueQuery.decode(ReviewQueueFixture.sample.response()))
        #expect(Set(numbers(queue.requested)) == [[101], [111, 112, 113]])
        #expect(Set(numbers(queue.authored)) == [[121], [122]])
        #expect(numbers(queue.team) == [[131]])
        let stack = try #require(queue.requested.first { $0.pullRequest.reference.number == 111 })
        #expect(stack.pullRequest.reference == PullRequestReference(owner: "plume-fixtures", repo: "app", number: 111))
        #expect(stack.pullRequest.author == "bob")
        #expect(stack.stacked.map(\.entry.checkContexts.isEmpty) == [false, true])
        let approved = try #require(queue.authored.first { $0.pullRequest.reference.number == 121 })
        #expect(approved.pullRequest.entry.reviewDecision == .approved)
    }
    #endif

    @Test func aNullSearchReadsAsEmpty() throws {
        let json = #"{"data":{"requested0":null,"authored0":{"nodes":[{}]},"team0":{"nodes":[]}},"errors":[{"message":"x"}]}"#
        let queue = try #require(try ReviewQueueQuery.decode(Data(json.utf8)))
        #expect(queue.isEmpty)
    }

    @Test func noDataDecodesAsNil() throws {
        #expect(try ReviewQueueQuery.decode(Data(#"{"errors":[{"message":"bad"}]}"#.utf8)) == nil)
    }
}

@MainActor
struct ReviewQueueStoreTests {
    private final class Clock: Sendable {
        let date = Mutex(Date(timeIntervalSince1970: 0))
        func advance(_ seconds: TimeInterval) { date.withLock { $0 += seconds } }
        var now: Date { date.withLock { $0 } }
    }

    nonisolated private static let repository = ReviewQueueStore.Repository(root: "/p", nameWithOwner: "o/r")
    nonisolated private static let empty = Data(#"{"data":{"requested0":{"nodes":[]},"authored0":{"nodes":[]},"team0":{"nodes":[]}}}"#.utf8)

    private func waitUntilIdle(_ store: ReviewQueueStore) async {
        for _ in 0..<200 where store.isFetching { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func anAnswerStandsForItsLifetime() async {
        let calls = Mutex(0)
        let clock = Clock()
        let store = ReviewQueueStore(
            run: { _ in calls.withLock { $0 += 1 }; return Self.empty },
            resolve: { _, _ in [Self.repository] },
            now: { clock.now }
        )
        await store.track(repoPaths: [], configuration: ProjectsConfiguration())
        await waitUntilIdle(store)
        #expect(store.queue?.isEmpty == true)
        store.refreshIfDue()
        clock.advance(ReviewQueueStore.cacheLifetime - 1)
        store.refreshIfDue()
        #expect(calls.withLock { $0 } == 1)
        clock.advance(2)
        store.refreshIfDue()
        await waitUntilIdle(store)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test func aFailureKeepsTheLastAnswerAndBacksOff() async {
        let fails = Mutex(false)
        let calls = Mutex(0)
        let clock = Clock()
        let store = ReviewQueueStore(
            run: { _ in
                calls.withLock { $0 += 1 }
                if fails.withLock({ $0 }) { throw ForgeError(message: "boom") }
                return Self.empty
            },
            resolve: { _, _ in [Self.repository] },
            now: { clock.now }
        )
        await store.track(repoPaths: [], configuration: ProjectsConfiguration())
        await waitUntilIdle(store)
        fails.withLock { $0 = true }
        clock.advance(ReviewQueueStore.cacheLifetime)
        store.refreshIfDue()
        await waitUntilIdle(store)
        #expect(store.failureMessage == "boom")
        #expect(store.queue?.isEmpty == true)
        clock.advance(LinkedPullRequestStore.failureBackoff - 1)
        store.refreshIfDue()
        #expect(calls.withLock { $0 } == 2)
        clock.advance(1)
        store.refreshIfDue()
        await waitUntilIdle(store)
        #expect(calls.withLock { $0 } == 3)
    }

    @Test func noGitHubProjectsMeansNoRequest() async {
        let calls = Mutex(0)
        let store = ReviewQueueStore(
            run: { _ in calls.withLock { $0 += 1 }; return Self.empty },
            resolve: { _, _ in [] }
        )
        await store.track(repoPaths: [], configuration: ProjectsConfiguration())
        #expect(!store.hasRepositories)
        #expect(calls.withLock { $0 } == 0)
    }

    @Test func changedRepositoriesFetchAtOnce() async {
        let calls = Mutex(0)
        let repositories = Mutex([Self.repository])
        let store = ReviewQueueStore(
            run: { _ in calls.withLock { $0 += 1 }; return Self.empty },
            resolve: { _, _ in repositories.withLock { $0 } }
        )
        await store.track(repoPaths: [], configuration: ProjectsConfiguration())
        await waitUntilIdle(store)
        repositories.withLock { $0.append(.init(root: "/q", nameWithOwner: "o/q")) }
        await store.track(repoPaths: [], configuration: ProjectsConfiguration())
        await waitUntilIdle(store)
        #expect(calls.withLock { $0 } == 2)
        #expect(store.root(for: PullRequestReference(owner: "O", repo: "Q", number: 1)) == "/q")
    }
}
