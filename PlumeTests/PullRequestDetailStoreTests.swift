import Foundation
import Testing
@testable import Plume

/// A stand-in for `gh`: records every request and answers through `respond`,
/// which sees the request's index.
private actor FakeGitHub {
    private(set) var requests: [GitHubGraphQLRequest] = []
    private let (arrived, arrivals) = AsyncStream.makeStream(of: Void.self)
    private let respond: @Sendable (GitHubGraphQLRequest, Int) async throws -> Data

    init(_ respond: @escaping @Sendable (GitHubGraphQLRequest, Int) async throws -> Data) {
        self.respond = respond
    }

    nonisolated var runner: GitHubGraphQL.Runner {
        { request in try await self.handle(request) }
    }

    private func handle(_ request: GitHubGraphQLRequest) async throws -> Data {
        requests.append(request)
        arrivals.yield()
        let index = requests.count - 1
        return try await respond(request, index)
    }

    var queries: [String] { requests.map(\.query) }

    /// Returns once `count` requests have arrived. A cancelled wait, such as
    /// one a time limit ended, records an issue. Only one wait runs at a time.
    func waitForRequests(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        var iterator = arrived.makeAsyncIterator()
        while requests.count < count {
            if await iterator.next(isolation: self) == nil {
                Issue.record("\(requests.count) of \(count) requests arrived", sourceLocation: sourceLocation)
                return
            }
        }
    }
}

/// Holds callers until opened.
private actor Gate {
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

private let ok = Data(#"{"data": {}}"#.utf8)

private func isDetail(_ request: GitHubGraphQLRequest) -> Bool {
    request.query == GitHubPullRequestDetailQuery.detailQuery()
}

@MainActor
@Suite(.hangGuard)
struct PullRequestDetailStoreTests {
    private let reference = PullRequestDetailFixtures.sandbox
    private let fixture = try! PullRequestDetailFixtures.data("stack-script-test-11")

    @Test func aRefreshLoadsTheDetailAndRecordsItsTitle() async {
        let data = fixture
        let github = FakeGitHub { _, _ in data }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        #expect(store.state == .loading)

        await store.refresh()

        #expect(store.detail?.title == "Review tab live check")
        if case .loaded = store.state {} else { Issue.record("not loaded: \(store.state)") }
        #expect(PullRequestTabTitles.shared.title(for: reference) == "Review tab live check")
        #expect(!store.isRefreshing)
    }

    @Test func aFailedRefreshKeepsTheLastDetail() async {
        let data = fixture
        let github = FakeGitHub { _, index in
            if index == 0 { return data }
            throw ForgeError(message: "gh: Something went wrong while executing your query.")
        }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()
        await store.refresh()

        #expect(store.state == .failed("Something went wrong while executing your query."))
        #expect(store.detail?.title == "Review tab live check")
    }

    @Test func concurrentRefreshesShareOneRequest() async {
        let data = fixture
        let gate = Gate()
        let github = FakeGitHub { _, _ in
            await gate.wait()
            return data
        }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        let first = Task {
            await store.refresh()
            return store.detail?.title
        }
        await github.waitForRequests(1)
        let (joined, signal) = AsyncStream.makeStream(of: Void.self)
        store.didJoinRefresh = { signal.finish() }
        let second = Task {
            await store.refresh()
            return store.detail?.title
        }
        for await _ in joined {}
        #expect(store.isRefreshing)
        await gate.open()

        #expect(await first.value == "Review tab live check")
        #expect(await second.value == "Review tab live check")
        #expect(await github.requests.count == 1)
    }

    @Test func aWriteAppliesAtOnceThenRefetches() async throws {
        let data = fixture
        let gate = Gate()
        let github = FakeGitHub { request, index in
            if index == 2 { await gate.wait() }
            return isDetail(request) ? data : ok
        }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()
        let resolved = try #require(store.detail?.threads.first { $0.isResolved })

        let write = Task { try await store.setResolved(false, thread: resolved.id) }
        await github.waitForRequests(3)
        #expect(store.detail?.thread(id: resolved.id)?.isResolved == false)

        await gate.open()
        try await write.value
        let queries = await github.queries
        #expect(queries.count == 3)
        #expect(queries[1].contains("unresolveReviewThread"))
        #expect(isDetail(GitHubGraphQLRequest(query: queries[2])))
        // The refetch is the source of truth, and the fake still says resolved.
        #expect(store.detail?.thread(id: resolved.id)?.isResolved == true)
        #expect(store.lastError == nil)
    }

    @Test func aRefreshThatStartedBeforeAWriteIsDiscarded() async throws {
        let data = fixture
        let stale = Gate()
        let refetch = Gate()
        let github = FakeGitHub { request, index in
            if index == 1 { await stale.wait() }
            if index == 3 { await refetch.wait() }
            return isDetail(request) ? data : ok
        }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()
        let staleRefresh = Task { await store.refresh() }
        await github.waitForRequests(2)

        let write = Task { try await store.addComment("New") }
        await github.waitForRequests(3)
        let hasLocalComment = { store.detail?.timeline.contains { $0.id.contains("_local_") } == true }
        await waitForObservedCondition(hasLocalComment)
        #expect(store.detail?.timeline.contains { item in
            if case .comment(let comment) = item { return comment.body == "New" }
            return false
        } == true)

        await stale.open()
        await staleRefresh.value
        await github.waitForRequests(4)
        #expect(hasLocalComment())

        await refetch.open()
        try await write.value
        #expect(!hasLocalComment())
    }

    @Test func aFailedWriteSurfacesGitHubsMessageAndDoesNotRefetch() async throws {
        let data = fixture
        let github = FakeGitHub { request, _ in
            if isDetail(request) { return data }
            throw ForgeError(message: "gh: Can not approve your own pull request")
        }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()

        await #expect(throws: GitHubGraphQLError(message: "Can not approve your own pull request")) {
            try await store.submitReview(PullRequestReviewSubmission(event: .approve))
        }
        #expect(store.lastError == "Can not approve your own pull request")
        #expect(await github.requests.count == 2)
    }

    @Test func aReviewNamesTheHeadItsDraftsWereWrittenAgainst() async throws {
        let data = fixture
        let github = FakeGitHub { request, _ in isDetail(request) ? data : ok }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()
        #expect(store.detail?.headRefOid != "shown-head")

        try await store.submitReview(PullRequestReviewSubmission(event: .comment, body: "Hi", commitOID: "shown-head"))

        let review = try #require(await github.requests.first { $0.query.contains("addPullRequestReview") })
        #expect(review.variables["input"]?["commitOID"] == .string("shown-head"))
    }

    @Test func aStaleDraftPostsAloneOnItsOwnCommitAsOutdated() async throws {
        let data = fixture
        let github = FakeGitHub { request, _ in isDetail(request) ? data : ok }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()
        var draft = ReviewComment(path: "a.swift", side: .old, lines: 4...6, quote: ["a", "b", "c"], body: " Why? ", headOid: "older-head")
        draft.isStale = true
        let submission = try #require(PullRequestFilesLogic.originalCommitSubmission(draft))
        #expect(submission == PullRequestReviewSubmission(
            event: .comment, comments: [.init(path: "a.swift", side: .old, line: 6, startLine: 4, body: "Why?")], commitOID: "older-head"
        ))
        draft.headOid = nil
        #expect(PullRequestFilesLogic.originalCommitSubmission(draft) == nil)

        try await store.submitReview(submission)

        let review = try #require(await github.requests.first { $0.query.contains("addPullRequestReview") })
        #expect(review.variables["input"]?["commitOID"] == .string("older-head"))
        #expect(review.variables["input"]?["event"] == .string("COMMENT"))
    }

    @Test func aSecondReviewWhileTheFirstIsSendingIsRefused() async throws {
        let data = fixture
        let gate = Gate()
        let github = FakeGitHub { request, index in
            if isDetail(request) { return data }
            if index == 1 { await gate.wait() }
            return ok
        }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()

        let first = Task { try await store.submitReview(PullRequestReviewSubmission(event: .comment, body: "Hi")) }
        await github.waitForRequests(2)
        await #expect(throws: GitHubGraphQLError.self) {
            try await store.submitReview(PullRequestReviewSubmission(event: .comment, body: "Hi"))
        }
        await gate.open()
        try await first.value
        let reviews = await github.requests.filter { $0.query.contains("addPullRequestReview") }
        #expect(reviews.count == 1)
        #expect(store.lastError == nil)
    }

    @Test func aWriteBeforeTheFirstLoadFails() async {
        let github = FakeGitHub { _, _ in ok }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await #expect(throws: GitHubGraphQLError.self) { try await store.addComment("Hi") }
        #expect(store.lastError != nil)
        #expect(await github.requests.isEmpty)
    }

    @Test func settingLabelsAddsAndRemovesOnlyTheDifference() async throws {
        let data = fixture
        let github = FakeGitHub { request, _ in isDetail(request) ? data : ok }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()
        let detail = try #require(store.detail)
        let bug = try #require(detail.labels.first { $0.name == "bug" })
        let area = try #require(detail.labels.first { $0.name == "area:review" })
        let design = PullRequestDetail.Label(id: "LA_design", name: "needs-design", colorHex: "c5def5")

        let write = Task { try await store.setLabels([area, design]) }
        try await write.value

        let requests = await github.requests
        #expect(requests.count == 4)
        #expect(requests[1].query.contains("addLabelsToLabelable"))
        #expect(requests[1].variables["input"]?["labelIds"] == .array([.string("LA_design")]))
        #expect(requests[2].query.contains("removeLabelsFromLabelable"))
        #expect(requests[2].variables["input"]?["labelIds"] == .array([.string(bug.id)]))
        #expect(requests[2].variables["input"]?["labelableId"] == .string(detail.id))
    }

    @Test func settingAssigneesLooksUpTheirIDs() async throws {
        let data = fixture
        let github = FakeGitHub { request, _ in
            if isDetail(request) { return data }
            if request.query.contains("user(login:") { return Data(#"{"data": {"u0": {"id": "U_sample", "login": "sampleowner"}}}"#.utf8) }
            return ok
        }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()

        try await store.setAssignees(logins: ["SampleOwner"])

        let requests = await github.requests
        #expect(requests.count == 4)
        #expect(requests[1].variables == ["l0": .string("sampleowner")])
        #expect(requests[2].query.contains("addAssigneesToAssignable"))
        #expect(requests[2].variables["input"]?["assigneeIds"] == .array([.string("U_sample")]))
    }

    @Test func settingTheSameReviewersSendsNoRequest() async throws {
        let data = fixture
        let github = FakeGitHub { request, _ in isDetail(request) ? data : ok }
        let store = PullRequestDetailStore(reference: reference, directory: nil, run: github.runner)
        await store.refresh()

        try await store.setReviewers(logins: [])

        #expect(await github.queries.filter { $0.contains("requestReviews") }.isEmpty)
    }

    @Test func ghRunsInTheTaskFolderOnlyWhileItExists() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plume-gh-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        #expect(GitHubGraphQL.workingDirectory(folder) == folder)
        try FileManager.default.removeItem(atPath: folder)
        #expect(GitHubGraphQL.workingDirectory(folder) == NSHomeDirectory())
        #expect(GitHubGraphQL.workingDirectory(nil) == NSHomeDirectory())
    }

    @Test func aLaterOpenerSuppliesTheFolder() {
        let store = PullRequestDetailStore(reference: reference, directory: "/gone", run: FakeGitHub { _, _ in ok }.runner)
        store.useDirectory("/elsewhere")
        #expect(store.currentDirectory == "/elsewhere")
    }

    @Test func pollingRunsOnlyWhileActive() async {
        let data = fixture
        let github = FakeGitHub { _, _ in data }
        let clock = ManualTimeoutScheduler()
        let store = PullRequestDetailStore(
            reference: reference, directory: nil, sleep: { try await clock.sleep(for: $0) }, run: github.runner
        )
        store.setActive(true)
        store.setActive(true)
        store.setActive(false)
        #expect(store.isPolling)
        for poll in 1...2 {
            await clock.waitUntilScheduled()
            clock.advance(by: PullRequestDetailStore.pollInterval)
            await github.waitForRequests(poll)
        }

        await clock.waitUntilScheduled()
        store.setActive(false)
        #expect(!store.isPolling)
        #expect(clock.pendingCount == 0, "nothing is left to wake the poll")
    }

    @Test func aMergedPullRequestPollsLessOften() async throws {
        let data = try PullRequestDetailFixtures.data("plume-3")
        let github = FakeGitHub { _, _ in data }
        let clock = ManualTimeoutScheduler()
        // Its own reference: the refresh records plume-3's title, which the
        // suite's other tests would read for theirs.
        let store = PullRequestDetailStore(
            reference: PullRequestDetailFixtures.plume3, directory: nil, sleep: { try await clock.sleep(for: $0) }, run: github.runner
        )
        await store.refresh()
        #expect(store.detail?.state == .merged)
        store.setActive(true)
        defer { store.setActive(false) }

        await clock.waitUntilScheduled()
        clock.advance(by: PullRequestDetailStore.pollInterval)
        #expect(clock.pendingCount == 1, "an open pull request's interval must not wake the poll")
        clock.advance(by: PullRequestDetailStore.pollInterval * (PullRequestDetailStore.settledPollFactor - 1))
        await github.waitForRequests(2)
        await clock.waitUntilScheduled()
    }
}
