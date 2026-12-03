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
        isCrossRepository: Bool = false,
        defaultBranch: String? = "main",
        updated: TimeInterval = 0
    ) -> ReviewQueue.PullRequest {
        ReviewQueue.PullRequest(
            reference: PullRequestReference(owner: "o", repo: repo, number: number),
            nameWithOwner: "o/\(repo)",
            entry: .init(
                number: number, title: "PR \(number)", url: "https://github.com/o/\(repo)/pull/\(number)",
                state: .open, isDraft: false, updatedAt: Date(timeIntervalSince1970: updated)
            ),
            author: "someone",
            headRefName: head ?? "branch-\(number)",
            baseRefName: base,
            isCrossRepository: isCrossRepository,
            defaultBranch: defaultBranch
        )
    }

    private func numbers(_ rows: [ReviewQueue.Row]) -> [[Int]] {
        rows.map { [$0.pullRequest.reference.number] + $0.stacked.map(\.reference.number) }
    }

    @Test func theTeamGroupDropsWhatIsRequestedDirectly() {
        let queue = ReviewQueue.sectioned(
            requested: [pull(1)],
            authored: [pull(2)],
            teamOrDirect: [pull(1), pull(3)],
            reviewed: []
        )
        #expect(numbers(queue.requested) == [[1]])
        #expect(numbers(queue.authored) == [[2]])
        #expect(numbers(queue.team) == [[3]])
    }

    @Test func aPullRequestAppearsInOneGroupOnly() {
        let queue = ReviewQueue.sectioned(requested: [pull(1), pull(1)], authored: [pull(1)], teamOrDirect: [pull(1)], reviewed: [pull(1)])
        #expect(numbers(queue.requested) == [[1]])
        #expect(queue.authored.isEmpty)
        #expect(queue.team.isEmpty)
        #expect(queue.reviewed.isEmpty)
    }

    @Test func theReviewedGroupClaimsLast() {
        let queue = ReviewQueue.sectioned(
            requested: [pull(1)],
            authored: [pull(2)],
            teamOrDirect: [pull(3)],
            reviewed: [pull(1), pull(2), pull(3), pull(4)]
        )
        #expect(numbers(queue.requested) == [[1]])
        #expect(numbers(queue.authored) == [[2]])
        #expect(numbers(queue.team) == [[3]])
        #expect(numbers(queue.reviewed) == [[4]])
        #expect(ReviewQueue.Group.allCases.last == .reviewed)
        #expect(ReviewQueue.Group.reviewed.title == "Reviewed by you")
    }

    @Test func aReviewedOnlyQueueIsNotEmptyButHasNothingToReview() {
        let queue = ReviewQueue.sectioned(requested: [], authored: [], teamOrDirect: [], reviewed: [pull(1)])
        #expect(!queue.isEmpty)
        #expect(queue.hasNothingToReview)
    }

    @Test func anEmptyQueueHasNothingToReview() {
        let queue = ReviewQueue.sectioned(requested: [], authored: [], teamOrDirect: [], reviewed: [])
        #expect(queue.isEmpty)
        #expect(queue.hasNothingToReview)
    }

    @Test func anyActionableRowIsSomethingToReview() {
        #expect(!ReviewQueue.sectioned(requested: [pull(1)], authored: [], teamOrDirect: [], reviewed: [pull(2)]).hasNothingToReview)
        #expect(!ReviewQueue.sectioned(requested: [], authored: [pull(1)], teamOrDirect: [], reviewed: []).hasNothingToReview)
        #expect(!ReviewQueue.sectioned(requested: [], authored: [], teamOrDirect: [pull(1)], reviewed: []).hasNothingToReview)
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

    @Test func aForkPullRequestFromItsMainStacksNothing() {
        let rows = ReviewQueue.stacked([
            pull(1, head: "main", base: "main", isCrossRepository: true),
            pull(2, head: "feature", base: "main"),
            pull(3, head: "fix", base: "main"),
        ])
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.stacked.isEmpty })
    }

    @Test func aForkHeadNamedLikeALocalBranchStacksNothing() {
        let rows = ReviewQueue.stacked([
            pull(1, head: "feature", base: "main", isCrossRepository: true),
            pull(2, head: "child", base: "feature"),
        ])
        #expect(rows.count == 2)
    }

    @Test func aPullRequestFromTheDefaultBranchStacksNothing() {
        let rows = ReviewQueue.stacked([
            pull(1, head: "develop", base: "main", defaultBranch: "develop"),
            pull(2, head: "feature", base: "develop", defaultBranch: "develop"),
            pull(3, head: "fix", base: "develop", defaultBranch: "develop"),
        ])
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.stacked.isEmpty })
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
        #expect(rows.count == 1)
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

    @Test func eachRepositoryGetsItsOwnSearchPerGroup() throws {
        let request = try #require(ReviewQueueQuery.request(repositories: ["o/a", "o/b"]))
        guard case .searches(let searches) = request.variables else {
            Issue.record("expected searches")
            return
        }
        #expect(searches == [
            "is:pr is:open archived:false user-review-requested:@me repo:o/a",
            "is:pr is:open archived:false user-review-requested:@me repo:o/b",
            "is:pr is:open archived:false author:@me repo:o/a",
            "is:pr is:open archived:false author:@me repo:o/b",
            "is:pr is:open archived:false review-requested:@me repo:o/a",
            "is:pr is:open archived:false review-requested:@me repo:o/b",
            "is:pr is:open archived:false reviewed-by:@me -author:@me -review-requested:@me sort:updated-desc repo:o/a",
            "is:pr is:open archived:false reviewed-by:@me -author:@me -review-requested:@me sort:updated-desc repo:o/b",
        ])
        #expect(request.query.contains("requested0: search(query: $search0, type: ISSUE, first: 50)"))
        #expect(request.query.contains("requested1: search(query: $search1,"))
        #expect(request.query.contains("team1: search(query: $search5,"))
        #expect(request.query.contains("team1: search(query: $search5, type: ISSUE, first: 50)"))
        #expect(request.query.contains("reviewed0: search(query: $search6, type: ISSUE, first: 20)"))
        #expect(request.query.contains("reviewed1: search(query: $search7,"))
        #expect(request.query.contains("reviewDecision"))
        #expect(request.query.contains("headRefName baseRefName isCrossRepository"))
        #expect(request.query.contains("defaultBranchRef { name }"))
        #expect(request.query.contains("statusCheckRollup { state }"))
        #expect(!request.query.contains("contexts("))
    }

    @Test func repositoriesSplitIntoChunksOfTen() {
        let repositories = (0..<25).map { "o/r\($0)" }
        let chunks = ReviewQueueQuery.chunks(repositories)
        #expect(chunks.map(\.count) == [10, 10, 5])
        #expect(chunks.flatMap { $0 } == repositories)
    }

    @Test func theRollupStateDecidesTheChecksGlyph() throws {
        func rollup(_ state: String?) throws -> CheckRollup {
            let commits = state.map { #"{"nodes":[{"commit":{"statusCheckRollup":{"state":"\#($0)"}}}]}"# } ?? #"{"nodes":[]}"#
            let json = """
                {"data":{"requested0":{"nodes":[{"number":1,"title":"T","url":"https://github.com/o/r/pull/1",\
                "state":"OPEN","isDraft":false,"updatedAt":null,"repository":{"nameWithOwner":"o/r"},"commits":\(commits)}]},\
                "authored0":{"nodes":[]},"team0":{"nodes":[]},"reviewed0":{"nodes":[]}}}
                """
            let answer = try #require(try ReviewQueueQuery.decode(Data(json.utf8), repositories: ["o/r"]))
            let pull = try #require(answer.pulls[ReviewQueueSearch(group: .requested, repository: "o/r")]?.first)
            return PullRequestSummary(pull.entry).checkRollup
        }
        #expect(try rollup("SUCCESS") == .success)
        #expect(try rollup("FAILURE") == .failure)
        #expect(try rollup("ERROR") == .failure)
        #expect(try rollup("PENDING") == .pending)
        #expect(try rollup("EXPECTED") == .pending)
        #expect(try rollup(nil) == CheckRollup.none)
    }

    @Test func aPullRequestKeepsItsRepositorysCasing() throws {
        let json = """
            {"data":{"requested0":{"nodes":[{"number":1,"title":"T","url":"https://github.com/Org/MyApp/pull/1",\
            "state":"OPEN","isDraft":false,"updatedAt":null,"repository":{"nameWithOwner":"Org/MyApp"}}]},\
            "authored0":{"nodes":[]},"team0":{"nodes":[]},"reviewed0":{"nodes":[]}}}
            """
        let answer = try #require(try ReviewQueueQuery.decode(Data(json.utf8), repositories: ["org/myapp"]))
        let pull = try #require(answer.pulls[ReviewQueueSearch(group: .requested, repository: "org/myapp")]?.first)
        #expect(pull.nameWithOwner == "Org/MyApp")
        #expect(pull.reference.repo == "myapp")
    }

    @Test func aRefusedRepositoryFailsOnlyItsOwnSearches() throws {
        let node = #"{"number":7,"title":"T","url":"https://github.com/o/a/pull/7","state":"OPEN","isDraft":false,"updatedAt":null,"repository":{"nameWithOwner":"o/a"},"headRefName":"h","baseRefName":"main"}"#
        let json = """
            {"data":{"requested0":{"nodes":[\(node)]},"requested1":null,"authored0":{"nodes":[]},"authored1":null,\
            "team0":{"nodes":[]},"team1":null,"reviewed0":{"nodes":[]},"reviewed1":null},\
            "errors":[{"message":"The listed users and repositories cannot be searched"}]}
            """
        let answer = try #require(try ReviewQueueQuery.decode(Data(json.utf8), repositories: ["o/a", "o/gone"]))
        #expect(answer.failed == Set(ReviewQueue.Group.allCases.map { ReviewQueueSearch(group: $0, repository: "o/gone") }))
        #expect(answer.errorMessage == "The listed users and repositories cannot be searched")
        let searches = ReviewQueueQuery.searches(repositories: ["o/a", "o/gone"])
        #expect(numbers(answer.queue(searches: searches, previous: [:]).queue.requested) == [[7]])
    }

    @Test func aFailedSearchKeepsItsPreviousPullRequests() {
        let kept = ReviewQueueSearch(group: .team, repository: "o/r")
        let fresh = ReviewQueueSearch(group: .requested, repository: "o/r")
        let answer = ReviewQueueAnswer(pulls: [fresh: [pull(1)]], failed: [kept])
        let (queue, pulls) = answer.queue(searches: [fresh, kept], previous: [kept: [pull(9)], fresh: [pull(2)]])
        #expect(numbers(queue.requested) == [[1]])
        #expect(numbers(queue.team) == [[9]])
        #expect(pulls[kept]?.map(\.reference.number) == [9])
    }

    @Test func aFailedRequestedSearchWithNothingToFallBackOnHidesItsTeamResults() {
        let requested = ReviewQueueSearch(group: .requested, repository: "o/r")
        let team = ReviewQueueSearch(group: .team, repository: "o/r")
        let otherTeam = ReviewQueueSearch(group: .team, repository: "o/q")
        let answer = ReviewQueueAnswer(pulls: [team: [pull(1), pull(2)], otherTeam: [pull(3, repo: "q")]], failed: [requested])
        let searches = [requested, team, otherTeam]
        #expect(numbers(answer.queue(searches: searches, previous: [:]).queue.team) == [[3]])
        let fallback = answer.queue(searches: searches, previous: [requested: [pull(1)]]).queue
        #expect(numbers(fallback.requested) == [[1]])
        #expect(Set(numbers(fallback.team)) == [[2], [3]])
    }

    @Test func decodesTheReviewedSearch() throws {
        let json = """
            {"data":{"requested0":{"nodes":[]},"authored0":{"nodes":[]},"team0":{"nodes":[]},\
            "reviewed0":{"nodes":[{"number":4,"title":"T","url":"https://github.com/o/r/pull/4",\
            "state":"OPEN","isDraft":false,"updatedAt":null,"repository":{"nameWithOwner":"o/r"}}]}}}
            """
        let answer = try #require(try ReviewQueueQuery.decode(Data(json.utf8), repositories: ["o/r"]))
        #expect(answer.failed.isEmpty)
        let reviewed = ReviewQueueSearch(group: .reviewed, repository: "o/r")
        #expect(answer.pulls[reviewed]?.map(\.reference.number) == [4])
        let queue = answer.queue(searches: ReviewQueueQuery.searches(repositories: ["o/r"]), previous: [:]).queue
        #expect(numbers(queue.reviewed) == [[4]])
    }

    @Test func aFailedReviewedSearchKeepsItsPreviousPullRequests() {
        let reviewed = ReviewQueueSearch(group: .reviewed, repository: "o/r")
        let requested = ReviewQueueSearch(group: .requested, repository: "o/r")
        let answer = ReviewQueueAnswer(pulls: [requested: [pull(1)]], failed: [reviewed])
        let (queue, pulls) = answer.queue(searches: [requested, reviewed], previous: [reviewed: [pull(1), pull(9)]])
        #expect(numbers(queue.requested) == [[1]])
        #expect(numbers(queue.reviewed) == [[9]])
        #expect(pulls[reviewed]?.map(\.reference.number) == [1, 9])
        #expect(answer.queue(searches: [requested, reviewed], previous: [:]).queue.reviewed.isEmpty)
    }

    @Test func aFailedRequestedSearchLeavesTheReviewedResults() {
        let requested = ReviewQueueSearch(group: .requested, repository: "o/r")
        let reviewed = ReviewQueueSearch(group: .reviewed, repository: "o/r")
        let answer = ReviewQueueAnswer(pulls: [reviewed: [pull(2)]], failed: [requested])
        let queue = answer.queue(searches: [requested, reviewed], previous: [:]).queue
        #expect(queue.requested.isEmpty)
        #expect(numbers(queue.reviewed) == [[2]])
    }

    @Test func onlyGitHubDotComOriginsAreQueued() {
        #expect(ReviewQueueStore.isGitHubDotCom(originURL: "git@github.com:o/r.git"))
        #expect(ReviewQueueStore.isGitHubDotCom(originURL: "https://github.com/o/r"))
        #expect(ReviewQueueStore.isGitHubDotCom(originURL: "ssh://git@ssh.github.com:443/o/r.git"))
        #expect(!ReviewQueueStore.isGitHubDotCom(originURL: "git@github.example.com:o/r.git"))
        #expect(!ReviewQueueStore.isGitHubDotCom(originURL: "https://github.corp.net/o/r"))
        #expect(!ReviewQueueStore.isGitHubDotCom(originURL: nil))
    }

    #if DEBUG
    @Test func decodesTheSampleFixture() throws {
        let answer = try #require(try ReviewQueueQuery.decode(
            ReviewQueueFixture.sample.response(), repositories: [ReviewQueueFixture.repository.nameWithOwner]
        ))
        #expect(answer.failed.isEmpty)
        let queue = answer.queue(searches: Array(answer.pulls.keys), previous: [:]).queue
        #expect(Set(numbers(queue.requested)) == [[101], [111, 112, 113]])
        #expect(Set(numbers(queue.authored)) == [[121], [122]])
        #expect(numbers(queue.team) == [[131]])
        #expect(numbers(queue.reviewed) == [[141]])
        let stack = try #require(queue.requested.first { $0.pullRequest.reference.number == 111 })
        #expect(stack.pullRequest.reference == PullRequestReference(owner: "plume-fixtures", repo: "app", number: 111))
        #expect(stack.pullRequest.author == "bob")
        #expect(stack.pullRequest.defaultBranch == "main")
        #expect(stack.stacked.map { PullRequestSummary($0.entry).checkRollup } == [.failure, CheckRollup.none])
        let approved = try #require(queue.authored.first { $0.pullRequest.reference.number == 121 })
        #expect(approved.pullRequest.entry.reviewDecision == .approved)
    }

    @Test func decodesTheReviewedOnlyFixture() throws {
        let fixture = try #require(ReviewQueueFixture("reviewed-only"))
        let answer = try #require(try ReviewQueueQuery.decode(
            fixture.response(), repositories: [ReviewQueueFixture.repository.nameWithOwner]
        ))
        #expect(answer.failed.isEmpty)
        let queue = answer.queue(searches: Array(answer.pulls.keys), previous: [:]).queue
        #expect(numbers(queue.reviewed) == [[141]])
        #expect(queue.hasNothingToReview)
        #expect(!queue.isEmpty)
    }

    @Test func fixturePullRequestsOpenIntoAFakeScenario() {
        let environment = [ReviewQueueFixture.environmentKey: "sample"]
        let fixture = PullRequestReference(owner: "plume-fixtures", repo: "app", number: 122)
        #expect(ReviewQueueFixture.scenarioName(for: fixture, environment: environment) == "draft")
        #expect(FakeGitHubScenario.named(ReviewQueueFixture.scenarioName(for: fixture, environment: environment)!) != nil)
        #expect(ReviewQueueFixture.scenarioName(for: PullRequestReference(owner: "o", repo: "r", number: 122), environment: environment) == nil)
        #expect(ReviewQueueFixture.scenarioName(for: fixture, environment: [:]) == nil)
    }
    #endif

    @Test func noDataDecodesAsNil() throws {
        #expect(try ReviewQueueQuery.decode(Data(#"{"errors":[{"message":"bad"}]}"#.utf8), repositories: ["o/r"]) == nil)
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

    nonisolated private static func response(requested: [Int] = [], repositories: [String] = ["o/r"]) -> Data {
        func node(_ number: Int) -> String {
            #"{"number":\#(number),"title":"T","url":"https://github.com/o/r/pull/\#(number)","state":"OPEN","isDraft":false,"updatedAt":null,"repository":{"nameWithOwner":"o/r"}}"#
        }
        var searches: [String] = []
        for (index, _) in repositories.enumerated() {
            let nodes = index == 0 ? requested.map(node).joined(separator: ",") : ""
            searches += [#""requested\#(index)":{"nodes":[\#(nodes)]}"#]
            searches += [ReviewQueue.Group.authored, .team, .reviewed].map { #""\#($0.rawValue)\#(index)":{"nodes":[]}"# }
        }
        return Data(#"{"data":{\#(searches.joined(separator: ","))}}"#.utf8)
    }

    /// Runs `action`, then waits for `count` fetches to settle.
    private func fetching(_ store: ReviewQueueStore, count: Int = 1, _ action: @escaping () async -> Void) async {
        await withCheckedContinuation { continuation in
            var remaining = count
            store.didFetch = {
                remaining -= 1
                guard remaining == 0 else { return }
                store.didFetch = nil
                continuation.resume()
            }
            Task { @MainActor in await action() }
        }
    }

    @Test func anAnswerStandsForItsLifetime() async {
        let calls = Mutex(0)
        let clock = Clock()
        let store = ReviewQueueStore(
            run: { _ in calls.withLock { $0 += 1 }; return Self.response() },
            resolve: { _, _ in [Self.repository] },
            now: { clock.now }
        )
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        #expect(store.queue?.isEmpty == true)
        #expect(!store.isPartial)
        store.refreshIfDue()
        clock.advance(ReviewQueueStore.cacheLifetime - 1)
        store.refreshIfDue()
        #expect(!store.isFetching)
        #expect(calls.withLock { $0 } == 1)
        clock.advance(2)
        await fetching(store) { store.refreshIfDue() }
        #expect(calls.withLock { $0 } == 2)
    }

    @Test func withTheReviewLabOffItAsksGitHubNothing() async {
        let calls = Mutex(0)
        let resolves = Mutex(0)
        let store = ReviewQueueStore(
            run: { _ in calls.withLock { $0 += 1 }; return Self.response() },
            resolve: { _, _ in resolves.withLock { $0 += 1 }; return [Self.repository] },
            isEnabled: { false }
        )
        await store.track(repoPaths: ["/p"], configuration: ProjectsConfiguration())
        store.refreshIfDue()
        #expect(!store.isFetching)
        #expect(!store.hasRepositories)
        #expect(calls.withLock { $0 } == 0)
        #expect(resolves.withLock { $0 } == 0)
    }

    @Test func turningTheReviewLabOffStopsThePolling() async {
        let calls = Mutex(0)
        let clock = Clock()
        var isEnabled = true
        let store = ReviewQueueStore(
            run: { _ in calls.withLock { $0 += 1 }; return Self.response() },
            resolve: { _, _ in [Self.repository] },
            now: { clock.now },
            isEnabled: { isEnabled }
        )
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        #expect(store.hasRepositories)
        isEnabled = false
        clock.advance(ReviewQueueStore.cacheLifetime + 1)
        store.refreshIfDue()
        #expect(!store.isFetching)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func aFailureKeepsTheLastAnswerAndBacksOff() async {
        let fails = Mutex(false)
        let calls = Mutex(0)
        let clock = Clock()
        let store = ReviewQueueStore(
            run: { _ in
                calls.withLock { $0 += 1 }
                if fails.withLock({ $0 }) { throw ForgeError(message: "boom") }
                return Self.response(requested: [1])
            },
            resolve: { _, _ in [Self.repository] },
            now: { clock.now }
        )
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        fails.withLock { $0 = true }
        clock.advance(ReviewQueueStore.cacheLifetime)
        await fetching(store) { store.refreshIfDue() }
        #expect(store.failureMessage == "boom")
        #expect(store.queue?.requested.count == 1)
        #expect(store.isStale)
        clock.advance(LinkedPullRequestStore.failureBackoff - 1)
        store.refreshIfDue()
        #expect(!store.isFetching)
        clock.advance(1)
        await fetching(store) { store.refreshIfDue() }
        #expect(calls.withLock { $0 } == 3)
    }

    @Test func aRefusedSearchKeepsItsRowsAndReadsAsPartial() async {
        let refuses = Mutex(false)
        let clock = Clock()
        let store = ReviewQueueStore(
            run: { _ in
                guard refuses.withLock({ $0 }) else { return Self.response(requested: [1]) }
                let json = #"{"data":{"requested0":null,"authored0":{"nodes":[]},"team0":{"nodes":[]},"reviewed0":{"nodes":[]}},"errors":[{"message":"refused"}]}"#
                throw ForgeError(message: "gh: refused", output: Data(json.utf8))
            },
            resolve: { _, _ in [Self.repository] },
            now: { clock.now }
        )
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        refuses.withLock { $0 = true }
        clock.advance(ReviewQueueStore.cacheLifetime)
        await fetching(store) { store.refreshIfDue() }
        #expect(store.queue?.requested.map(\.pullRequest.reference.number) == [1])
        #expect(store.isPartial)
        #expect(!store.isStale)
        #expect(store.failureMessage == "refused")
    }

    @Test func refusingEverySearchBacksOffNoFasterThanTheCacheLifetime() async {
        let calls = Mutex(0)
        let clock = Clock()
        let store = ReviewQueueStore(
            run: { _ in
                calls.withLock { $0 += 1 }
                let json = #"{"data":{"requested0":null,"authored0":null,"team0":null,"reviewed0":null},"errors":[{"message":"refused"}]}"#
                throw ForgeError(message: "gh: refused", output: Data(json.utf8))
            },
            resolve: { _, _ in [Self.repository] },
            now: { clock.now }
        )
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        #expect(store.isPartial)
        #expect(!store.isStale)
        #expect(store.failureMessage == "refused")
        for _ in 0..<3 {
            clock.advance(ReviewQueueStore.cacheLifetime)
            await fetching(store) { store.refreshIfDue() }
        }
        // The fourth refusal's backoff, 30 s doubled three times, outlasts
        // the cache lifetime.
        clock.advance(ReviewQueueStore.cacheLifetime)
        store.refreshIfDue()
        #expect(!store.isFetching)
        #expect(calls.withLock { $0 } == 4)
    }

    @Test func changedRepositoriesStartTheBackoffOver() async {
        let calls = Mutex(0)
        let clock = Clock()
        let repositories = Mutex([Self.repository])
        let store = ReviewQueueStore(
            run: { _ in
                calls.withLock { $0 += 1 }
                throw ForgeError(message: "boom")
            },
            resolve: { _, _ in repositories.withLock { $0 } },
            now: { clock.now }
        )
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        repositories.withLock { $0.append(.init(root: "/q", nameWithOwner: "o/q")) }
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        clock.advance(LinkedPullRequestStore.failureBackoff)
        store.refreshIfDue()
        #expect(store.isFetching)
        if store.isFetching { await fetching(store) {} }
        #expect(calls.withLock { $0 } == 3)
    }

    @Test func aRefusedSearchWithNoPreviousRowsIsNotEmpty() async {
        let store = ReviewQueueStore(
            run: { _ in
                let json = #"{"data":{"requested0":null,"authored0":{"nodes":[]},"team0":{"nodes":[]},"reviewed0":{"nodes":[]}}}"#
                throw ForgeError(message: "gh: refused", output: Data(json.utf8))
            },
            resolve: { _, _ in [Self.repository] }
        )
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        #expect(store.queue?.isEmpty == true)
        #expect(store.isPartial)
        #expect(store.failureMessage != nil)
    }

    @Test func aFailedChunkFailsOnlyItsOwnRepositories() async {
        let repositories = (0..<12).map { ReviewQueueStore.Repository(root: "/\($0)", nameWithOwner: "o/r\($0)") }
        let store = ReviewQueueStore(
            run: { arguments in
                guard arguments.contains(where: { $0.hasPrefix("search9=") }) else { throw ForgeError(message: "boom") }
                return Self.response(requested: [1], repositories: (0..<10).map { "o/r\($0)" })
            },
            resolve: { _, _ in repositories }
        )
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        #expect(store.queue?.requested.map(\.pullRequest.reference.number) == [1])
        #expect(store.isPartial)
        #expect(store.failureMessage == "boom")
    }

    @Test func noGitHubProjectsMeansNoRequest() async {
        let calls = Mutex(0)
        let store = ReviewQueueStore(
            run: { _ in calls.withLock { $0 += 1 }; return Self.response() },
            resolve: { _, _ in [] }
        )
        #expect(!store.hasResolved)
        await store.track(repoPaths: [], configuration: ProjectsConfiguration())
        #expect(!store.hasRepositories)
        #expect(store.hasResolved)
        #expect(!store.isFetching)
        #expect(calls.withLock { $0 } == 0)
    }

    @Test func changedRepositoriesFetchAtOnce() async {
        let asked = Mutex<[[String]]>([])
        let repositories = Mutex([Self.repository])
        let store = ReviewQueueStore(
            run: { arguments in
                asked.withLock { $0.append(arguments.filter { $0.hasPrefix("search") }) }
                return Self.response(repositories: repositories.withLock { $0.map(\.nameWithOwner) })
            },
            resolve: { _, _ in repositories.withLock { $0 } }
        )
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        repositories.withLock { $0.append(.init(root: "/q", nameWithOwner: "o/q")) }
        await fetching(store) { await store.track(repoPaths: [], configuration: ProjectsConfiguration()) }
        #expect(asked.withLock { $0.map(\.count) } == [4, 8])
        #expect(store.root(for: PullRequestReference(owner: "O", repo: "Q", number: 1)) == "/q")
    }

    @Test func repositoriesChangedMidFetchAreFetchedWhenItSettles() async {
        let asked = Mutex<[Int]>([])
        let gate = AsyncGate()
        let repositories = Mutex([Self.repository])
        let store = ReviewQueueStore(
            run: { arguments in
                let count = arguments.filter { $0.hasPrefix("search") }.count
                asked.withLock { $0.append(count) }
                if count == 4 { await gate.wait() }
                return Self.response(repositories: count == 4 ? ["o/r"] : ["o/r", "o/q"])
            },
            resolve: { _, _ in repositories.withLock { $0 } }
        )
        await store.track(repoPaths: [], configuration: ProjectsConfiguration())
        #expect(store.isFetching)
        repositories.withLock { $0.append(.init(root: "/q", nameWithOwner: "o/q")) }
        await store.track(repoPaths: [], configuration: ProjectsConfiguration())
        await fetching(store, count: 2) { await gate.open() }
        #expect(asked.withLock { $0 } == [4, 8])
    }
}

/// Holds a fake `gh` call open until the test lets it finish.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
