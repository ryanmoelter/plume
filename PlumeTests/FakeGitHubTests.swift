import Foundation
import Testing
@testable import Plume

/// One build of the fake repository, shared by every test that reads it.
nonisolated enum FakeGitHubFixture {
    static let reference = PullRequestReference(owner: "plume", repo: "greeter", number: 12)
    static let clock = Date(timeIntervalSince1970: 1_791_000_000)

    static let built: FakeGitHubRepository.Built = {
        let parent = FileManager.default.temporaryDirectory.appending(path: "plume-fake-github-tests-\(ProcessInfo.processInfo.processIdentifier)")
        do {
            return try FakeGitHubRepository.prepare(.standard, under: parent)
        } catch {
            fatalError("The fake repository didn't build: \(error)")
        }
    }()

    static func scenario(_ name: String) -> FakeGitHubScenario {
        FakeGitHubScenario.named(name)!
    }

    static func server(_ name: String = "rich") -> FakeGitHubServer {
        scenario(name).server(for: reference, repository: built, now: { clock })
    }

    static func detail(_ name: String = "rich", reference: PullRequestReference = reference) -> PullRequestDetail {
        var server = scenario(name).server(for: reference, repository: built, now: { clock })
        return server.fetch()
    }
}

/// The default scenario's detail, for tests that only need a realistic one.
nonisolated extension PullRequestDetail {
    static var fixture: PullRequestDetail { FakeGitHubFixture.detail() }

    static func fixture(reference: PullRequestReference) -> PullRequestDetail {
        FakeGitHubFixture.detail(reference: reference)
    }
}

// MARK: - Repository

/// The fixture repository is deterministic and has the shapes the Files
/// view needs: added, deleted, renamed and far-apart hunks.
nonisolated struct FakeGitHubRepositoryTests {
    @Test func twoBuildsGiveTheSameOids() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "plume-fake-github-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try FakeGitHubRepository.build(.standard, at: root.appending(path: "a").path)
        let second = try FakeGitHubRepository.build(.standard, at: root.appending(path: "b").path)
        #expect(first.base.oid == second.base.oid)
        #expect(first.commits.map(\.oid) == second.commits.map(\.oid))
        #expect(first.pushed.oid == second.pushed.oid)
        #expect(first.hunks == second.hunks)
        #expect(first.base.oid == FakeGitHubFixture.built.base.oid)
    }

    @Test func prepareReusesAnEarlierBuild() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "plume-fake-github-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try FakeGitHubRepository.prepare(.standard, under: root)
        let marker = URL(fileURLWithPath: first.directory).appending(path: "marker")
        try Data().write(to: marker)
        let second = try FakeGitHubRepository.prepare(.standard, under: root)
        #expect(second == first)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func theHeadDiffHasEveryFileShape() throws {
        let built = FakeGitHubFixture.built
        let files = try #require(built.hunks[built.head.oid])
        let added = try #require(files["Sources/Greeter/Farewell.swift"]?.first)
        #expect(added.oldCount == 0)
        let deleted = try #require(files["web/legacy.js"]?.first)
        #expect(deleted.newCount == 0)
        #expect(files["Sources/Greeter/NameFormatting.swift"] != nil)
        #expect(files["Sources/Greeter/Formatting.swift"] == nil)
        #expect(files["Sources/Greeter/Greeter.swift"]?.count == 3)
        #expect((files["Sources/Greeter/Catalog.swift"]?.first?.newCount ?? 0) > 1_000)
        #expect(Set(files.keys).isSuperset(of: ["README.md", "scripts/release.py", "web/app.ts"]))
        let stats = built.stats(at: built.head.oid)
        #expect(stats.changedFiles == files.count)
        #expect(stats.additions > stats.deletions)
    }

    @Test func theLargeContentAddsManyFiles() {
        let content = FakeGitHubRepository.Content.large
        #expect(content.commits.last!.tree.count > FakeGitHubRepository.Content.standard.commits.last!.tree.count + 50)
        #expect(content.fingerprint != FakeGitHubRepository.Content.standard.fingerprint)
    }
}

// MARK: - Scenarios

nonisolated struct FakeGitHubScenarioTests {
    @Test func oneAndAnEmptyNameMeanRich() {
        #expect(FakeGitHubScenario.named("1")?.name == "rich")
        #expect(FakeGitHubScenario.named("")?.name == "rich")
        #expect(FakeGitHubScenario.named("Merged")?.name == "merged")
        #expect(FakeGitHubScenario.named("nope") == nil)
    }

    @Test func everyNamedScenarioExists() {
        let names = Set(FakeGitHubScenario.all.map(\.name))
        #expect(names.isSuperset(of: [
            "rich", "minimal", "checks-failing", "conflicts", "merged", "closed", "draft",
            "large", "no-clone", "loading", "error", "read-only", "reviewed", "media",
        ]))
        #expect(names.count == FakeGitHubScenario.all.count)
    }

    @Test(arguments: FakeGitHubScenario.all.filter { $0.load == .loads && $0.content == .standard }.map(\.name))
    func everyThreadSitsOnRealLines(_ name: String) throws {
        let detail = FakeGitHubFixture.detail(name)
        let built = FakeGitHubFixture.built
        #expect(detail.headRefOid == built.head.oid)
        #expect(detail.baseRefOid == built.base.oid)
        for thread in detail.threads {
            #expect(built.commit(thread.originalCommitOid ?? "") != nil)
            guard let line = thread.line else {
                #expect(thread.isOutdated)
                continue
            }
            let hunks = try #require(built.hunks[built.head.oid]?[thread.path])
            let hunk = FakeGitHubServer.hunkIndex(containing: line, side: thread.side, in: hunks)
            #expect(hunk != nil)
            if let start = thread.startLine { #expect(FakeGitHubServer.hunkIndex(containing: start, side: thread.side, in: hunks) == hunk) }
        }
        let reviewThreads = detail.timeline.flatMap { item -> [String] in
            if case .review(let review) = item { return review.threadIDs }
            return []
        }
        #expect(reviewThreads.allSatisfy { detail.thread(id: $0) != nil })
        let commits = detail.timeline.flatMap { item -> [String] in
            if case .commits(let commits) = item { return commits.map(\.oid) }
            return []
        }
        #expect(commits == built.commits.map(\.oid))
        #expect(zip(detail.timeline, detail.timeline.dropFirst()).allSatisfy { $0.date <= $1.date })
    }

    @Test func richCoversEveryKindOfThreadAndReviewer() {
        let detail = FakeGitHubFixture.detail()
        #expect(!detail.body.isEmpty)
        #expect(detail.labels.count == 3)
        #expect(detail.assignees.map(\.login) == ["ada"])
        #expect(detail.threads.map(\.id) == ["PRRT_phrase", "PRRT_release", "PRRT_farewell", "PRRT_shout", "PRRT_legacy"])
        #expect(detail.thread(id: "PRRT_phrase")?.lines == 89...90)
        #expect(detail.thread(id: "PRRT_release")?.isOutdated == true)
        #expect(detail.thread(id: "PRRT_farewell")?.isResolved == true)
        #expect(detail.thread(id: "PRRT_legacy")?.side == .old)
        #expect(detail.thread(id: "PRRT_phrase")?.diffHunk?.hasPrefix("@@ ") == true)
        let statuses = Set(detail.reviewers.map(\.status))
        #expect(statuses == [.requested, .approved, .changesRequested, .commented])
        #expect(detail.reviewDecision == .changesRequested)
        #expect(detail.checkRollup == .failure)
        #expect(!detail.viewer.canReview)
        #expect(detail.author?.login == detail.viewer.login)
        #expect(detail.timeline.allSatisfy { item in
            guard case .comment(let comment) = item else { return true }
            return comment.author?.avatarURL == nil
        })
    }

    @Test func minimalHasNothingButCommits() {
        let detail = FakeGitHubFixture.detail("minimal")
        #expect(detail.body.isEmpty)
        #expect(detail.labels.isEmpty && detail.assignees.isEmpty && detail.reviewers.isEmpty && detail.threads.isEmpty)
        #expect(detail.timeline.count == 1)
    }

    @Test func stateScenariosSetTheirState() {
        #expect(FakeGitHubFixture.detail("merged").state == .merged)
        #expect(FakeGitHubFixture.detail("closed").state == .closed)
        #expect(FakeGitHubFixture.detail("draft").isDraft)
        #expect(FakeGitHubFixture.detail("conflicts").mergeability == .conflicting)
        #expect(FakeGitHubFixture.detail("checks-failing").checkRollup == .failure)
        let readOnly = FakeGitHubFixture.detail("read-only")
        #expect(!readOnly.viewer.canMerge && !readOnly.viewer.canEditLabels && readOnly.viewer.canComment)
        #expect(readOnly.threads.allSatisfy { !$0.viewerCanResolve })
        #expect(FakeGitHubFixture.scenario("no-clone").hasClone == false)
    }
}

// MARK: - Server

/// Every write's effect, and the GitHub rules the fake enforces.
nonisolated struct FakeGitHubServerTests {
    private let built = FakeGitHubFixture.built
    private let greeter = "Sources/Greeter/Greeter.swift"

    private func line(_ text: String, at commit: FakeGitHubRepository.Commit? = nil) -> Int {
        let lines = GitDiffEngine.lines(of: (commit ?? built.head).spec.tree[greeter]!)
        return lines.firstIndex(of: text)! + 1
    }

    private func refusal(_ expected: String, _ body: () throws -> Void) {
        #expect(throws: GitHubGraphQLError(message: expected)) { try body() }
    }

    @Test func aCommentReviewAddsTheReviewAndItsThread() throws {
        var server = FakeGitHubFixture.server()
        let line = line("        let trimmed = name.trimmingCharacters(in: .whitespaces)")
        try server.submitReview(
            PullRequestReviewSubmission(event: .comment, body: "Two notes.", comments: [.init(path: greeter, side: .new, line: line, body: "Trim newlines too?")]),
            clientHeadOid: built.head.oid
        )
        let detail = server.fetch()
        let thread = try #require(detail.threads.last)
        #expect(thread.line == line && thread.path == greeter && thread.originalCommitOid == built.head.oid)
        #expect(thread.comments.map(\.body) == ["Trim newlines too?"])
        #expect(thread.comments[0].author?.login == "ada" && thread.comments[0].createdAt == FakeGitHubFixture.clock)
        guard case .review(let review) = detail.timeline.last else { Issue.record("no review"); return }
        #expect(review.state == .commented && review.body == "Two notes." && review.threadIDs == [thread.id])
        #expect(!detail.reviewers.contains { $0.displayName == "ada" })
    }

    @Test func aLineOutsideTheHunksIsRefused() {
        var server = FakeGitHubFixture.server()
        let outside = line("        \"phrase 5\"")
        refusal("Line could not be resolved") {
            try server.submitReview(.init(event: .comment, comments: [.init(path: greeter, side: .new, line: outside, body: "x")]), clientHeadOid: built.head.oid)
        }
        refusal("Path could not be resolved") {
            try server.submitReview(.init(event: .comment, comments: [.init(path: "Package.swift", side: .new, line: 1, body: "x")]), clientHeadOid: built.head.oid)
        }
        let top = line("        let trimmed = name.trimmingCharacters(in: .whitespaces)")
        let middle = line("        let count = 20")
        refusal("Start line must be part of the same hunk as the line") {
            try server.submitReview(.init(event: .comment, comments: [.init(path: greeter, side: .new, line: middle, startLine: top, body: "x")]), clientHeadOid: built.head.oid)
        }
        #expect(server.fetch().threads.count == FakeGitHubFixture.detail().threads.count)
    }

    @Test func theAuthorCannotApproveOrRequestChanges() throws {
        var server = FakeGitHubFixture.server()
        refusal("Can not approve your own pull request") { try server.submitReview(.init(event: .approve), clientHeadOid: built.head.oid) }
        refusal("Can not request changes on your own pull request") {
            try server.submitReview(.init(event: .requestChanges, body: "No"), clientHeadOid: built.head.oid)
        }

        var theirs = FakeGitHubFixture.server("theirs")
        try theirs.submitReview(.init(event: .approve), clientHeadOid: built.head.oid)
        #expect(theirs.fetch().reviewers.first { $0.displayName == "ada" }?.status == .approved)
    }

    @Test func aReviewPinnedToACommitOutsideThePullRequestIsRefused() throws {
        var server = FakeGitHubFixture.server()
        refusal("Commit \(built.base.oid.prefix(7)) is not part of this pull request") {
            try server.submitReview(.init(event: .comment, body: "x", commitOID: built.base.oid), clientHeadOid: built.head.oid)
        }
        refusal("Commit \(built.pushed.oid.prefix(7)) is not part of this pull request") {
            try server.submitReview(.init(event: .comment, body: "x", commitOID: built.pushed.oid), clientHeadOid: built.head.oid)
        }
        try server.pushNewCommits()
        try server.submitReview(.init(event: .comment, body: "x", commitOID: built.pushed.oid), clientHeadOid: built.head.oid)
    }

    @Test func aReviewOnAnOlderCommitIsPlacedInTheHead() throws {
        var server = FakeGitHubFixture.server()
        try server.pushNewCommits()
        let line = line("        let count = 20")
        try server.submitReview(
            .init(event: .comment, comments: [.init(path: greeter, side: .new, line: line, body: "x")], commitOID: built.head.oid),
            clientHeadOid: built.head.oid
        )
        let thread = try #require(server.fetch().threads.last)
        #expect(thread.originalLine == line && thread.originalCommitOid == built.head.oid)
        #expect(thread.line == line + 3)
    }

    @Test func aReviewOnALineThePushChangedIsOutdated() throws {
        var server = FakeGitHubFixture.server()
        try server.pushNewCommits()
        let line = line(#"        return "Hello, \(trimmed)\(punctuation)""#)
        try server.submitReview(
            .init(event: .comment, comments: [.init(path: greeter, side: .new, line: line, body: "x")], commitOID: built.head.oid),
            clientHeadOid: built.head.oid
        )
        let thread = try #require(server.fetch().threads.last)
        #expect(thread.isOutdated)
        #expect(thread.line == nil)
        #expect(thread.originalLine == line && thread.originalCommitOid == built.head.oid)
    }

    @Test func repliesAndResolutionChangeTheThread() throws {
        var server = FakeGitHubFixture.server()
        try server.reply(toThread: "PRRT_phrase", body: "Done.")
        try server.setResolved(true, thread: "PRRT_phrase")
        var thread = try #require(server.fetch().thread(id: "PRRT_phrase"))
        #expect(thread.comments.last?.body == "Done." && thread.comments.last?.viewerDidAuthor == true)
        #expect(thread.isResolved && thread.isCollapsed)
        try server.setResolved(false, thread: "PRRT_phrase")
        thread = try #require(server.fetch().thread(id: "PRRT_phrase"))
        #expect(!thread.isResolved)
        refusal("Could not resolve to a node with the global id of 'PRRT_gone'") { try server.reply(toThread: "PRRT_gone", body: "x") }
    }

    @Test func aConversationCommentJoinsTheTimeline() throws {
        var server = FakeGitHubFixture.server()
        try server.addComment("Ship it")
        guard case .comment(let comment) = server.fetch().timeline.last else { Issue.record("no comment"); return }
        #expect(comment.body == "Ship it" && comment.author?.login == "ada")
    }

    @Test func labelsChangeWithEvents() throws {
        var server = FakeGitHubFixture.server()
        try server.setLabels([FakeGitHubScenario.Labels.enhancement, FakeGitHubScenario.Labels.bug])
        let detail = server.fetch()
        #expect(detail.labels.map(\.name) == ["enhancement", "bug"])
        let kinds = detail.timeline.suffix(3).compactMap { item -> PullRequestDetail.Event.Kind? in
            if case .event(let event) = item { return event.kind }
            return nil
        }
        #expect(kinds == [.labeled(FakeGitHubScenario.Labels.bug), .unlabeled(FakeGitHubScenario.Labels.needsTests), .unlabeled(FakeGitHubScenario.Labels.ui)])
        refusal("Could not resolve to a node with the global id of 'LA_nope'") {
            try server.setLabels([PullRequestDetail.Label(id: "LA_nope", name: "nope", colorHex: "000000")])
        }
    }

    @Test func reviewRequestsReplaceRequestedUsersAndKeepTeams() throws {
        var server = FakeGitHubFixture.server()
        try server.requestReviews(logins: ["margaret", "katherine"])
        let reviewers = server.fetch().reviewers
        #expect(reviewers.first { $0.displayName == "margaret" }?.status == .requested)
        #expect(reviewers.first { $0.displayName == "Greeter Maintainers" }?.status == .requested)
        try server.requestReviews(logins: [])
        #expect(!server.fetch().reviewers.contains { $0.displayName == "katherine" })
        refusal("Review cannot be requested from pull request author.") { try server.requestReviews(logins: ["ada"]) }
        refusal("Could not resolve to a User with the login of 'nobody'.") { try server.requestReviews(logins: ["nobody"]) }
    }

    @Test func assigneesChange() throws {
        var server = FakeGitHubFixture.server()
        try server.setAssignees(logins: ["grace", "alan"])
        #expect(server.fetch().assignees.map(\.login) == ["grace", "alan"])
        refusal("Could not resolve to a User with the login of 'nobody'.") { try server.setAssignees(logins: ["nobody"]) }
    }

    @Test func mergingMergesOnceAndOnlyWhenItCan() throws {
        var server = FakeGitHubFixture.server()
        refusal("Head branch was modified. Review and try the merge again.") {
            try server.merge(method: .squash, expectedHeadOid: built.commits[0].oid)
        }
        try server.merge(method: .squash, expectedHeadOid: built.head.oid)
        let detail = server.fetch()
        #expect(detail.state == .merged)
        guard case .event(let event) = detail.timeline.last else { Issue.record("no event"); return }
        #expect(event.kind == .merged(into: "main"))
        refusal("Pull request is already merged") { try server.merge(method: .squash, expectedHeadOid: built.head.oid) }

        var conflicted = FakeGitHubFixture.server("conflicts")
        refusal("Pull Request is not mergeable") { try conflicted.merge(method: .merge, expectedHeadOid: built.head.oid) }
        var draft = FakeGitHubFixture.server("draft")
        refusal("Pull Request is still a draft") { try draft.merge(method: .merge, expectedHeadOid: built.head.oid) }
        var failing = FakeGitHubFixture.server("checks-failing")
        refusal("Required status check \"build\" is failing.") { try failing.merge(method: .merge, expectedHeadOid: built.head.oid) }
    }

    @Test func closeAndReopen() throws {
        var server = FakeGitHubFixture.server()
        try server.close()
        #expect(server.fetch().state == .closed)
        refusal("Pull request is already closed") { try server.close() }
        try server.reopen()
        #expect(server.fetch().state == .open)
        var merged = FakeGitHubFixture.server("merged")
        refusal("Pull request is already merged") { try merged.reopen() }
    }

    @Test func aReadOnlyViewerCanCommentButNotEdit() throws {
        var server = FakeGitHubFixture.server("read-only")
        refusal("ada does not have the correct permissions to execute `AddLabelsToLabelable`") { try server.setLabels([]) }
        refusal("ada does not have the correct permissions to execute `MergePullRequest`") {
            try server.merge(method: .squash, expectedHeadOid: built.head.oid)
        }
        refusal("ada does not have the correct permissions to execute `ResolveReviewThread`") {
            try server.setResolved(true, thread: "PRRT_phrase")
        }
        try server.addComment("Looks fine from here.")
        try server.submitReview(.init(event: .approve), clientHeadOid: built.head.oid)
    }

    @Test func aPushMovesTheHeadAndReplacesThreads() throws {
        var server = FakeGitHubFixture.server()
        let before = server.fetch()
        try server.pushNewCommits()
        let after = server.fetch()
        #expect(after.headRefOid == built.pushed.oid)
        #expect(after.thread(id: "PRRT_phrase")?.lines == 92...93)
        #expect(after.thread(id: "PRRT_shout")?.isOutdated == true)
        #expect(after.thread(id: "PRRT_legacy")?.line == before.thread(id: "PRRT_legacy")?.line)
        #expect(after.checkRollup == .pending)
        guard case .commits(let commits) = after.timeline.last else { Issue.record("no commits"); return }
        #expect(commits.map(\.oid) == [built.pushed.oid])
        #expect(after.additions != before.additions)
        refusal("The fake pull request has no more commits to push") { try server.pushNewCommits() }
    }

    @Test func othersArriveOnTheNextFetch() {
        var server = FakeGitHubFixture.server()
        let before = server.fetch()
        server.queueIncomingComment()
        server.queueIncomingReview()
        #expect(server.detail.timeline.count == before.timeline.count)
        let after = server.fetch()
        #expect(after.timeline.count == before.timeline.count + 2)
        #expect(after.threads.count == before.threads.count + 1)
        #expect(after.reviewers.first { $0.displayName == "grace" }?.status == .changesRequested)
    }
}

// MARK: - Reviewing

/// The `PullRequestReviewing` side: loading, the store's write contract,
/// and the knobs.
@MainActor
@Suite(.hangGuard)
struct FakePullRequestReviewingTests {
    private func reviewing(_ name: String = "rich", knobs: FakePullRequestReviewing.Knobs = .init()) -> FakePullRequestReviewing {
        FakePullRequestReviewing(
            reference: FakeGitHubFixture.reference, scenario: FakeGitHubFixture.scenario(name),
            built: FakeGitHubFixture.built, knobs: knobs, now: { FakeGitHubFixture.clock }
        )
    }

    @Test func aRefreshLoadsTheScenario() async {
        let fake = reviewing()
        #expect(fake.state == .loading)
        await fake.refresh()
        #expect(fake.detail == FakeGitHubFixture.detail())
        #expect(PullRequestTabTitles.shared.title(for: FakeGitHubFixture.reference) == "Add farewells and trim names")
    }

    @Test func theErrorScenarioFailsAndLoadingNeverResolves() async throws {
        let failing = reviewing("error")
        await failing.refresh()
        #expect(failing.state == .failed("Could not resolve to a PullRequest with the number of 12."))

        let loading = reviewing("loading")
        let clock = ManualTimeoutScheduler()
        loading.sleep = { try? await clock.sleep(for: $0) }
        let refresh = Task { await loading.refresh() }
        for _ in 1...3 {
            try await clock.advanceOnceScheduled(by: .seconds(3600))
        }
        await clock.waitUntilScheduled()
        #expect(loading.state == .loading && loading.isRefreshing)
        loading.cancelRefresh()
        await waitForObservedCondition { !loading.isRefreshing }
        try #require(!loading.isRefreshing)
        await refresh.value
        #expect(clock.pendingCount == 0)
    }

    @Test func aWriteRefetchesAndARefusalSetsLastError() async throws {
        let fake = reviewing()
        await fake.refresh()
        try await fake.addComment("Hi")
        guard case .comment(let comment)? = fake.detail?.timeline.last else { Issue.record("no comment"); return }
        #expect(comment.body == "Hi")
        await #expect(throws: GitHubGraphQLError(message: "Can not approve your own pull request")) {
            try await fake.submitReview(PullRequestReviewSubmission(event: .approve))
        }
        #expect(fake.lastError == "Can not approve your own pull request")
    }

    @Test func failureKnobsFailWrites() async throws {
        let fake = reviewing(knobs: .init(environment: ["PLUME_PR_FAKE_FAIL": "merge, next-write"]))
        await fake.refresh()
        await #expect(throws: GitHubGraphQLError.self) { try await fake.addComment("once") }
        try await fake.addComment("twice")
        await #expect(throws: GitHubGraphQLError(message: "Something went wrong (fake failure: merge).")) {
            try await fake.merge(method: .squash)
        }
        #expect(fake.detail?.state == .open)
        fake.failNextWrite()
        await #expect(throws: GitHubGraphQLError.self) { try await fake.setLabels([]) }
    }

    @Test func aSecondReviewWhileOneSendsIsRefused() async throws {
        let fake = reviewing()
        await fake.refresh()
        fake.knobs.delay = .milliseconds(200)
        let clock = ManualTimeoutScheduler()
        fake.sleep = { try? await clock.sleep(for: $0) }
        async let first: Void = fake.addComment("one")
        await clock.waitUntilScheduled()
        fake.knobs.delay = .zero
        await #expect(throws: GitHubGraphQLError(message: "The last one is still sending.")) { try await fake.addComment("two") }
        clock.advance(by: .milliseconds(200))
        try await first
    }

    @Test func aPushShowsOnTheNextRefresh() async throws {
        let fake = reviewing()
        await fake.refresh()
        #expect(fake.canPush)
        fake.pushNewCommits()
        #expect(fake.detail?.headRefOid == FakeGitHubFixture.built.head.oid)
        await #expect(throws: GitHubGraphQLError(message: "Head branch was modified. Review and try the merge again.")) {
            try await fake.merge(method: .squash)
        }
        await fake.refresh()
        #expect(fake.detail?.headRefOid == FakeGitHubFixture.built.pushed.oid)
        #expect(!fake.canPush)
        try await fake.merge(method: .squash)
        #expect(fake.detail?.state == .merged)
    }

    @Test func knobsReadTheEnvironment() {
        let knobs = FakePullRequestReviewing.Knobs(environment: [
            "PLUME_PR_FAKE_DELAY_MS": "250", "PLUME_PR_FAKE_FAIL": "reply,bogus", "PLUME_PR_FAKE_POLL_S": "2",
        ])
        #expect(knobs.delay == .milliseconds(250))
        #expect(knobs.failing == [.reply])
        #expect(!knobs.failsNextWrite)
        #expect(knobs.pollInterval == .seconds(2))
    }
}

// MARK: - Checkout seam

/// The fake's clone answers `locateClone`, and its repository already holds
/// every commit, so Files diffs it without a fetch.
@MainActor
@Suite(.hangGuard)
struct FakeGitHubCheckoutTests {
    @Test func aFakeCloneAnswersWithoutFetching() async throws {
        let reference = PullRequestReference(owner: "plume", repo: "fake-clone-\(UUID().uuidString.prefix(8))", number: 3)
        let built = FakeGitHubFixture.built
        PullRequestCheckout.useFakeClone(PullRequestCheckout.Clone(directory: built.directory, remote: "origin"), for: reference)
        #expect(PullRequestCheckout.locateClone(for: reference, candidates: [])?.directory == built.directory)

        let session = PullRequestFilesSession(reference: reference, store: ReviewStore())
        session.load(FakeGitHubFixture.detail(reference: reference), candidates: [])
        await waitForObservedCondition { session.phase != .loading && session.phase != .idle }
        #expect(session.phase == .loaded)
        #expect(session.model?.source.range == .commits(base: built.base.oid, head: built.head.oid))
        #expect(try GitRunner.run(["for-each-ref", "refs/plume/pr"], in: built.directory).isEmpty)
    }

    @Test func aFakeWithNoCloneHidesRealClones() throws {
        let reference = PullRequestReference(owner: "plume", repo: "no-clone-\(UUID().uuidString.prefix(8))", number: 3)
        PullRequestCheckout.useFakeClone(nil, for: reference)
        #expect(PullRequestCheckout.locateClone(for: reference, candidates: [FakeGitHubFixture.built.directory]) == nil)
    }

}
