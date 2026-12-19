import Foundation
import os
import Testing
@testable import Plume

/// Finding a pull request's clone by its remotes, and fetching its head
/// without a checkout. Off the main actor, since every step blocks on git.
nonisolated struct PullRequestCheckoutTests {
    private let reference = PullRequestReference(owner: "RyanMoelter", repo: "Stack-Script-Test", number: 1)

    // MARK: Remotes

    @Test(arguments: [
        "https://github.com/ryanmoelter/stack-script-test.git",
        "https://github.com/RyanMoelter/Stack-Script-Test",
        "https://github.com/ryanmoelter/stack-script-test/",
        "git@github.com:ryanmoelter/stack-script-test.git",
        "ssh://git@github.com/ryanmoelter/stack-script-test.git",
        "https://user@github.com/ryanmoelter/stack-script-test.git",
    ])
    func aGitHubRemoteInAnyFormMatches(_ url: String) {
        #expect(PullRequestCheckout.remote(url, matches: reference))
    }

    @Test(arguments: [
        "https://github.com/ryanmoelter/stack-script-test-fork.git",
        "https://gitlab.com/ryanmoelter/stack-script-test.git",
        "git@github.com:someone/stack-script-test.git",
        "/Users/me/stack-script-test",
        "https://github.com/ryanmoelter",
    ])
    func anotherRepositoryDoesNotMatch(_ url: String) {
        #expect(!PullRequestCheckout.remote(url, matches: reference))
    }

    @Test func originWinsAmongMatchingRemotes() {
        let url = "git@github.com:ryanmoelter/stack-script-test.git"
        #expect(PullRequestCheckout.matchingRemote(in: [("upstream", url), ("origin", url)], for: reference) == "origin")
        #expect(PullRequestCheckout.matchingRemote(in: [("origin", "git@github.com:me/fork.git"), ("upstream", url)], for: reference) == "upstream")
        #expect(PullRequestCheckout.matchingRemote(in: [("origin", "git@github.com:me/fork.git")], for: reference) == nil)
    }

    @Test func theFirstCandidateWithAMatchingRemoteIsTheClone() throws {
        let plain = try Self.scratchDirectory()
        let other = try Self.initRepository()
        try GitRunner.run(["remote", "add", "origin", "https://github.com/someone/else.git"], in: other)
        let clone = try Self.initRepository()
        try GitRunner.run(["remote", "add", "origin", "https://github.com/me/fork.git"], in: clone)
        try GitRunner.run(["remote", "add", "upstream", "git@github.com:ryanmoelter/stack-script-test.git"], in: clone)
        defer { for path in [plain, other, clone] { try? FileManager.default.removeItem(atPath: path) } }

        let found = PullRequestCheckout.locateClone(for: reference, candidates: [plain, other, clone])
        #expect(found?.remote == "upstream")
        #expect(found.map { RepositoryWatchScope.realPath($0.directory) } == RepositoryWatchScope.realPath(clone))
        #expect(PullRequestCheckout.locateClone(for: reference, candidates: [plain, other]) == nil)
    }

    // MARK: Fetching

    @Test func theHeadIsFetchedIntoAPlumeRefAndDiffedFromTheMergeBase() throws {
        let fixture = try Self.makeRemoteAndClone()
        defer { fixture.cleanUp() }
        #expect(!PullRequestCheckout.hasCommit(fixture.head, in: fixture.clone))
        let branchesBefore = try GitRunner.run(["for-each-ref", "--format=%(refname)", "refs/heads"], in: fixture.clone)

        let source = try PullRequestCheckout.source(
            number: 1, baseRefName: "main", baseOid: fixture.base, headOid: fixture.head,
            in: PullRequestCheckout.Clone(directory: fixture.clone, remote: "origin")
        )

        #expect(source.range == .commits(base: fixture.mergeBase, head: fixture.head))
        #expect(try GitRunner.run(["rev-parse", PullRequestCheckout.headRef(for: 1)], in: fixture.clone) == fixture.head)
        #expect(try GitRunner.run(["for-each-ref", "--format=%(refname)", "refs/heads"], in: fixture.clone) == branchesBefore)
        #expect(try GitRunner.run(["status", "--porcelain"], in: fixture.clone).isEmpty)
    }

    @Test func aHeadAlreadyPresentSkipsTheFetch() throws {
        let fixture = try Self.makeRemoteAndClone()
        defer { fixture.cleanUp() }
        try GitRunner.run(["fetch", "origin", fixture.head], in: fixture.clone)

        let source = try PullRequestCheckout.source(
            number: 1, baseRefName: "main", baseOid: fixture.base, headOid: fixture.head,
            in: PullRequestCheckout.Clone(directory: fixture.clone, remote: "origin")
        )

        #expect(source.range == .commits(base: fixture.mergeBase, head: fixture.head))
        #expect((try? GitRunner.run(["rev-parse", "--verify", "--quiet", PullRequestCheckout.headRef(for: 1)], in: fixture.clone)) == nil)
    }

    @Test func aMissingHeadFailsReadably() throws {
        let fixture = try Self.makeRemoteAndClone()
        defer { fixture.cleanUp() }
        #expect(throws: PullRequestCheckout.Failure.self) {
            try PullRequestCheckout.source(
                number: 2, baseRefName: "main", baseOid: fixture.base, headOid: fixture.head,
                in: PullRequestCheckout.Clone(directory: fixture.clone, remote: "origin")
            )
        }
    }

    @Test func aBaseBranchGoneFromTheRemoteIsFetchedByOid() throws {
        let fixture = try Self.makeRemoteAndClone()
        defer { fixture.cleanUp() }
        try GitRunner.run(["update-ref", "refs/keep/base", fixture.base], in: fixture.remote)
        try GitRunner.run(["branch", "-q", "-m", "main", "trunk"], in: fixture.remote)
        try GitRunner.run(["config", "uploadpack.allowAnySHA1InWant", "true"], in: fixture.remote)
        #expect(!PullRequestCheckout.hasCommit(fixture.base, in: fixture.clone))

        let source = try PullRequestCheckout.source(
            number: 1, baseRefName: "main", baseOid: fixture.base, headOid: fixture.head,
            in: PullRequestCheckout.Clone(directory: fixture.clone, remote: "origin")
        )

        #expect(source.range == .commits(base: fixture.mergeBase, head: fixture.head))
        #expect(PullRequestCheckout.hasCommit(fixture.base, in: fixture.clone))
    }

    @Test func theBaseBranchIsFetchedIntoAPlumeRefLeavingRemoteTrackingRefs() throws {
        let fixture = try Self.makeRemoteAndClone()
        defer { fixture.cleanUp() }
        let trackingBefore = try GitRunner.run(["rev-parse", "refs/remotes/origin/main"], in: fixture.clone)

        _ = try PullRequestCheckout.source(
            number: 1, baseRefName: "main", baseOid: fixture.base, headOid: fixture.head,
            in: PullRequestCheckout.Clone(directory: fixture.clone, remote: "origin")
        )

        #expect(try GitRunner.run(["rev-parse", PullRequestCheckout.baseRef(for: 1)], in: fixture.clone) == fixture.base)
        #expect(try GitRunner.run(["rev-parse", "refs/remotes/origin/main"], in: fixture.clone) == trackingBefore)
    }

    @Test func aBaseBranchNamedLikeAnOptionIsFetchedAsABranch() throws {
        let fixture = try Self.makeRemoteAndClone()
        defer { fixture.cleanUp() }
        try GitRunner.run(["update-ref", "refs/heads/--depth=1", fixture.base], in: fixture.remote)

        _ = try PullRequestCheckout.source(
            number: 1, baseRefName: "--depth=1", baseOid: fixture.base, headOid: fixture.head,
            in: PullRequestCheckout.Clone(directory: fixture.clone, remote: "origin")
        )

        #expect(try GitRunner.run(["rev-parse", PullRequestCheckout.baseRef(for: 1)], in: fixture.clone) == fixture.base)
        #expect(try GitRunner.run(["rev-parse", "--is-shallow-repository"], in: fixture.clone) == "false")
    }

    @Test(arguments: ["--all", "HEAD", "abc123", String(repeating: "g", count: 40)])
    func anOidThatIsNotAnObjectIDNeverReachesGit(_ oid: String) throws {
        let fixture = try Self.makeRemoteAndClone()
        defer { fixture.cleanUp() }
        #expect(!PullRequestCheckout.hasCommit(oid, in: fixture.clone))
        #expect(throws: PullRequestCheckout.Failure.self) {
            try PullRequestCheckout.source(
                number: 1, baseRefName: "main", baseOid: oid, headOid: fixture.head,
                in: PullRequestCheckout.Clone(directory: fixture.clone, remote: "origin")
            )
        }
    }

    // MARK: Helpers

    private static func scratchDirectory() throws -> String {
        let path = FileManager.default.temporaryDirectory.appending(path: "plume-pr-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private static func initRepository() throws -> String {
        let root = try scratchDirectory()
        for arguments in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"], ["config", "commit.gpgsign", "false"]] {
            try GitRunner.run(arguments, in: root)
        }
        return root
    }

    private static func commit(_ file: String, _ text: String, in root: String) throws -> String {
        try text.write(toFile: "\(root)/\(file)", atomically: true, encoding: .utf8)
        try GitRunner.run(["add", "."], in: root)
        try GitRunner.run(["commit", "-q", "-m", file], in: root)
        return try GitRunner.run(["rev-parse", "HEAD"], in: root)
    }

    private struct Fixture {
        let remote: String
        let clone: String
        let mergeBase: String
        let base: String
        let head: String

        func cleanUp() {
            try? FileManager.default.removeItem(atPath: remote)
            try? FileManager.default.removeItem(atPath: clone)
        }
    }

    /// A remote whose `main` moved on after the pull request branched, and
    /// whose pull request head lives only under `refs/pull/1/head`, with a
    /// clone taken before the pull request existed.
    private static func makeRemoteAndClone() throws -> Fixture {
        let remote = try initRepository()
        let mergeBase = try commit("a.txt", (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n", in: remote)
        let clone = try scratchDirectory()
        try GitRunner.run(["clone", "-q", remote, clone])
        try GitRunner.run(["config", "commit.gpgsign", "false"], in: clone)

        try GitRunner.run(["checkout", "-q", "-b", "feature"], in: remote)
        let head = try commit("a.txt", (1...30).map { $0 == 15 ? "line 15 changed" : "line \($0)" }.joined(separator: "\n") + "\n", in: remote)
        try GitRunner.run(["update-ref", "refs/pull/1/head", head], in: remote)
        try GitRunner.run(["checkout", "-q", "main"], in: remote)
        try GitRunner.run(["branch", "-q", "-D", "feature"], in: remote)
        let base = try commit("b.txt", "later\n", in: remote)
        return Fixture(remote: remote, clone: clone, mergeBase: mergeBase, base: base, head: head)
    }
}

/// The Files mode of a pull request tab: mapping threads and drafts to
/// GitHub's shapes, the submit form's rules, and drafts that outlive a new
/// head.
@MainActor
struct PullRequestFilesTests {
    private let reference = PullRequestReference(owner: "RyanMoelter", repo: "Stack-Script-Test", number: 1)

    // MARK: Threads and drafts

    @Test func onlyThreadsWithALineInTheDiffShowInline() {
        let threads = PullRequestDetail.fixture.threads
        let inline = PullRequestFilesLogic.inlineThreads(threads, hidingResolved: false)
        #expect(inline.map(\.id) == ["PRRT_phrase", "PRRT_farewell", "PRRT_shout", "PRRT_legacy"])
        #expect(inline.first == ReviewInlineThread(id: "PRRT_phrase", path: "Sources/Greeter/Greeter.swift", side: .new, line: 90, startLine: 89))
        #expect(inline.last?.startLine == nil)
        #expect(PullRequestFilesLogic.inlineThreads(threads, hidingResolved: true).map(\.id) == ["PRRT_phrase", "PRRT_shout", "PRRT_legacy"])
    }

    @Test func anOldSideThreadKeepsItsSide() {
        var thread = PullRequestDetail.fixture.threads[0]
        thread.side = .old
        thread.startLine = thread.line
        let inline = PullRequestFilesLogic.inlineThreads([thread], hidingResolved: false)
        #expect(inline.first?.side == .old)
        #expect(inline.first?.startLine == nil)
    }

    @Test func whileANewerHeadWaitsThreadsKeepTheShownHeadsPlaces() throws {
        var threads = PullRequestDetail.fixture.threads
        let snapshot = PullRequestFilesLogic.threadAnchors(threads)
        let shown = PullRequestFilesLogic.inlineThreads(threads, hidingResolved: false)
        // The poll after a push: GitHub moves one thread's line, outdates
        // another, resolves a third, and adds threads on each head.
        threads[0].line = 60
        threads[0].startLine = 56
        let outdated = try #require(threads.firstIndex { $0.id == "PRRT_farewell" })
        threads[outdated].isOutdated = true
        threads[outdated].line = nil
        let onShown = PullRequestDetail.ReviewThread(
            id: "PRRT_on_shown", path: threads[0].path, side: .new, line: 90, startLine: nil, originalLine: 12,
            isResolved: false, isOutdated: false, isCollapsed: false, viewerCanResolve: true, viewerCanReply: true,
            comments: threads[0].comments, diffHunk: nil, originalStartLine: 10, originalCommitOid: "shown"
        )
        let onNew = PullRequestDetail.ReviewThread(
            id: "PRRT_on_new", path: threads[0].path, side: .new, line: 5, startLine: nil, originalLine: 5,
            isResolved: false, isOutdated: false, isCollapsed: false, viewerCanResolve: true, viewerCanReply: true,
            comments: threads[0].comments, diffHunk: nil, originalCommitOid: "newer"
        )
        threads += [onShown, onNew]

        let waiting = PullRequestFilesLogic.inlineThreads(
            threads, hidingResolved: false, detailHeadOid: "newer", shownHeadOid: "shown", snapshot: snapshot
        )
        #expect(waiting.map(\.id) == shown.map(\.id) + ["PRRT_on_shown"])
        #expect(Array(waiting.prefix(shown.count)) == shown)
        #expect(waiting.last == ReviewInlineThread(id: "PRRT_on_shown", path: onShown.path, side: .new, line: 12, startLine: 10))

        let reloaded = PullRequestFilesLogic.inlineThreads(
            threads, hidingResolved: false, detailHeadOid: "newer", shownHeadOid: "newer", snapshot: snapshot
        )
        #expect(reloaded.first?.line == 60)
        #expect(!reloaded.contains { $0.id == "PRRT_farewell" })
    }

    @Test func draftsBecomeThreadsEndingAtTheirLastLine() {
        let single = ReviewComment(path: "a.txt", side: .new, lines: 7...7, quote: ["x"], body: "  One line  ")
        let range = ReviewComment(path: "a.txt", side: .old, lines: 3...5, quote: ["a", "b", "c"], body: "Three")
        let empty = ReviewComment(path: "a.txt", side: .new, lines: 9...9, quote: ["y"], body: " ")
        #expect(PullRequestFilesLogic.draftThreads([single, range, empty]) == [
            .init(path: "a.txt", side: .new, line: 7, startLine: nil, body: "One line"),
            .init(path: "a.txt", side: .old, line: 5, startLine: 3, body: "Three"),
        ])
    }

    // MARK: The submit form

    @Test func aCommentNeedsASummaryOrADraft() {
        #expect(PullRequestReviewEvent.comment.submitBlocker(body: " ", draftCount: 0, canReview: true, isAuthor: false) != nil)
        #expect(PullRequestReviewEvent.comment.submitBlocker(body: "Looks good", draftCount: 0, canReview: false, isAuthor: true) == nil)
        #expect(PullRequestReviewEvent.comment.submitBlocker(body: "", draftCount: 1, canReview: false, isAuthor: true) == nil)
    }

    @Test func approvingNeedsPermissionButNoBody() {
        #expect(PullRequestReviewEvent.approve.submitBlocker(body: "", draftCount: 0, canReview: true, isAuthor: false) == nil)
        #expect(PullRequestReviewEvent.approve.unavailableReason(canReview: false, isAuthor: true)?.contains("your own") == true)
        #expect(PullRequestReviewEvent.approve.submitBlocker(body: "Ship it", draftCount: 0, canReview: false, isAuthor: false) != nil)
    }

    @Test func requestingChangesNeedsPermissionAndSomethingToChange() {
        #expect(PullRequestReviewEvent.requestChanges.submitBlocker(body: "", draftCount: 0, canReview: true, isAuthor: false) != nil)
        #expect(PullRequestReviewEvent.requestChanges.submitBlocker(body: "", draftCount: 2, canReview: true, isAuthor: false) == nil)
        #expect(PullRequestReviewEvent.requestChanges.submitBlocker(body: "Fix it", draftCount: 0, canReview: false, isAuthor: true) != nil)
        #expect(PullRequestReviewEvent.comment.unavailableReason(canReview: false, isAuthor: true) == nil)
    }

    @Test func openEditorsGoWithTheReview() throws {
        let model = ReviewModel(source: .workingTree("/repo"), key: "/repo", draftStore: nil)
        let line = DiffLine(kind: .added, text: "x", oldNumber: nil, newNumber: 3)
        let saved = try #require(model.addComment(path: "a.swift", lines: [line]))
        model.setEditingText("Saved", for: saved)
        model.saveEditing(saved)
        model.beginEditing(saved)
        model.setEditingText("Edited", for: saved)
        let typed = try #require(model.addComment(path: "a.swift", lines: [line]))
        model.setEditingText("Typed", for: typed)
        let blank = try #require(model.addComment(path: "a.swift", lines: [line]))
        model.setEditingText("  ", for: blank)

        #expect(model.writtenComments.map(\.body) == ["Edited", "Typed"])
        #expect(model.openEditorBlocker == nil)
        model.commitOpenEditors()
        #expect(model.comments.map(\.body) == ["Edited", "Typed"])
        #expect(model.editingTexts.isEmpty)
        model.markDelivered(Set(model.writtenComments.map(\.id)))
        #expect(model.comments.isEmpty)
    }

    @Test func anEmptiedSavedDraftBlocksSending() throws {
        let model = ReviewModel(source: .workingTree("/repo"), key: "/repo", draftStore: nil)
        let line = DiffLine(kind: .added, text: "x", oldNumber: nil, newNumber: 3)
        let id = try #require(model.addComment(path: "a.swift", lines: [line]))
        model.setEditingText("Keep", for: id)
        model.saveEditing(id)
        model.beginEditing(id)
        model.setEditingText(" ", for: id)

        #expect(model.openEditorBlocker != nil)
        #expect(model.writtenComments.isEmpty)
        model.commitOpenEditors()
        #expect(model.comments.map(\.body) == ["Keep"])
        #expect(model.isEditing(id))
    }

    // MARK: Head changes

    @Test func draftsSurviveANewHead() async throws {
        let drafts = FileManager.default.temporaryDirectory.appending(path: "plume-pr-drafts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: drafts) }
        let draftStore = ReviewDraftStore(directory: drafts, writeDelay: .zero)
        let session = PullRequestFilesSession(reference: reference, store: ReviewStore(draftStore: draftStore)) { request in
            ReviewSource(directory: "/tmp/plume-pr", range: .commits(base: "base", head: request.headOid))
        } readDiff: { _, _ in
            [PullRequestDraftReanchoring.File(path: "a.txt", hunks: [DiffHunk(
                header: "@@", oldStart: 1, oldCount: 0, newStart: 1, newCount: 3,
                lines: [
                    DiffLine(kind: .added, text: "new", oldNumber: nil, newNumber: 1),
                    DiffLine(kind: .added, text: "new", oldNumber: nil, newNumber: 2),
                    DiffLine(kind: .added, text: "x", oldNumber: nil, newNumber: 3),
                ]
            )])]
        }
        var detail = PullRequestDetail.fixture(reference: reference)
        detail.headRefOid = "aaaa"
        session.load(detail, candidates: [])
        try await Self.waitUntil { session.phase == .loaded }
        let first = try #require(session.model)
        #expect(first.commentsStayInDiff)
        let id = try #require(first.addComment(path: "a.txt", lines: [DiffLine(kind: .added, text: "x", oldNumber: nil, newNumber: 2)]))
        first.setEditingText("Keep me", for: id)
        first.saveEditing(id)
        #expect(first.comments.first?.headOid == "aaaa")
        let gone = try #require(first.addComment(path: "a.txt", lines: [DiffLine(kind: .added, text: "y", oldNumber: nil, newNumber: 1)]))
        first.setEditingText("Lost my line", for: gone)
        first.saveEditing(gone)
        await draftStore.flush()
        #expect(FileManager.default.fileExists(atPath: draftStore.file(forKey: session.modelKey).path))

        detail.headRefOid = "bbbb"
        #expect(session.hasNewCommits(in: detail))
        session.load(detail, candidates: [])
        #expect(session.model === first)

        session.reload(detail, candidates: [])
        try await Self.waitUntil { session.shownHeadOid == "bbbb" }
        let second = try #require(session.model)
        #expect(second !== first)
        #expect(second.source.range == .commits(base: "base", head: "bbbb"))
        #expect(second.comments.map(\.body) == ["Keep me", "Lost my line"])
        #expect(second.placedComments.map(\.lines) == [3...3])
        #expect(second.placedComments.first?.headOid == "bbbb")
        #expect(second.staleComments.map(\.id) == [gone])
        #expect(PullRequestFilesLogic.draftBlocker(second.comments, shownHeadOid: "bbbb") != nil)
        second.deleteComment(gone)
        #expect(PullRequestFilesLogic.draftBlocker(second.comments, shownHeadOid: "bbbb") == nil)
        #expect(!session.hasNewCommits(in: detail))
    }

    private nonisolated static func fakeSource(_ request: PullRequestFilesSession.Request) -> ReviewSource {
        ReviewSource(directory: "/tmp/plume-pr", range: .commits(base: "base", head: request.headOid))
    }

    private nonisolated static let fakeDiff = [PullRequestDraftReanchoring.File(path: "a.txt", hunks: [DiffHunk(
        header: "@@", oldStart: 1, oldCount: 0, newStart: 1, newCount: 1,
        lines: [DiffLine(kind: .added, text: "x", oldNumber: nil, newNumber: 1)]
    )])]

    private func loadWithDraft(_ session: PullRequestFilesSession, head: String) async throws -> (PullRequestDetail, UUID) {
        var detail = PullRequestDetail.fixture(reference: reference)
        detail.headRefOid = head
        session.load(detail, candidates: [])
        try await Self.waitUntil { session.phase == .loaded }
        let model = try #require(session.model)
        let id = try #require(model.addComment(path: "a.txt", lines: [DiffLine(kind: .added, text: "x", oldNumber: nil, newNumber: 1)]))
        model.setEditingText("Note", for: id)
        model.saveEditing(id)
        return (detail, id)
    }

    @Test func aDiffThatCantBeReadMovesNoDraft() async throws {
        let failing = OSAllocatedUnfairLock(initialState: false)
        let session = PullRequestFilesSession(reference: reference, store: ReviewStore(), prepare: Self.fakeSource) { _, _ in
            if failing.withLock({ $0 }) { throw PullRequestCheckout.Failure(message: "git broke") }
            return Self.fakeDiff
        }
        let (loaded, id) = try await loadWithDraft(session, head: "aaaa")
        var detail = loaded
        let first = session.model
        failing.withLock { $0 = true }
        detail.headRefOid = "bbbb"
        session.reload(detail, candidates: [])
        try await Self.waitUntil { session.placementError != nil }
        #expect(session.placementError?.contains("git broke") == true)
        #expect(session.model === first)
        #expect(session.shownHeadOid == "aaaa")
        let draft = try #require(session.drafts.comments.first { $0.id == id })
        #expect(draft.headOid == "aaaa")
        #expect(!draft.isStale)

        failing.withLock { $0 = false }
        session.reload(detail, candidates: [])
        try await Self.waitUntil { session.shownHeadOid == "bbbb" }
        #expect(session.placementError == nil)
        #expect(session.model?.placedComments.map(\.id) == [id])
    }

    @Test func aSupersededReloadLeavesTheDraftsToTheNewerOne() async throws {
        let session = PullRequestFilesSession(reference: reference, store: ReviewStore(), prepare: Self.fakeSource) { source, _ in
            if case .commits(_, "bbbb") = source.range { try await Task.sleep(for: .milliseconds(300)) }
            return Self.fakeDiff
        }
        let (loaded, id) = try await loadWithDraft(session, head: "aaaa")
        var detail = loaded
        detail.headRefOid = "bbbb"
        session.reload(detail, candidates: [])
        try await Task.sleep(for: .milliseconds(50))
        detail.headRefOid = "cccc"
        session.reload(detail, candidates: [])
        try await Self.waitUntil { session.shownHeadOid == "cccc" }
        try await Task.sleep(for: .milliseconds(400))
        #expect(session.shownHeadOid == "cccc")
        #expect(session.drafts.comments.first { $0.id == id }?.headOid == "cccc")
        #expect(session.model?.placedComments.map(\.id) == [id])
    }

    @Test func draftsFollowGitBetweenRealHeads() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "plume-pr-git-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try GitRunner.run(["init", "-q", "-b", "main"], in: root)
        try GitRunner.run(["config", "user.email", "t@example.com"], in: root)
        try GitRunner.run(["config", "user.name", "T"], in: root)
        try GitRunner.run(["config", "commit.gpgsign", "false"], in: root)
        func commit(_ lines: [String], to file: String = "a.txt") throws -> String {
            try (lines.joined(separator: "\n") + "\n").write(toFile: "\(root)/\(file)", atomically: true, encoding: .utf8)
            try GitRunner.run(["add", "-A"], in: root)
            try GitRunner.run(["commit", "-q", "-m", "c"], in: root)
            return try GitRunner.run(["rev-parse", "HEAD"], in: root)
        }
        let original = (1...30).map { "line \($0)" }
        let base = try commit(original)
        var first = original
        first[9] = "line 10 edited"
        first[19] = "line 20 edited"
        let headA = try commit(first)
        var second = first
        second.insert(contentsOf: ["new 1", "new 2"], at: 0)
        second[21] = "line 20 edited again"
        let headB = try commit(second)

        let session = PullRequestFilesSession(reference: reference, store: ReviewStore()) { request in
            ReviewSource(directory: root, range: .commits(base: base, head: request.headOid))
        }
        var detail = PullRequestDetail.fixture(reference: reference)
        detail.headRefOid = headA
        session.load(detail, candidates: [])
        try await Self.waitUntil { session.phase == .loaded }
        let model = try #require(session.model)
        let kept = try #require(model.addComment(path: "a.txt", lines: [DiffLine(kind: .added, text: "line 10 edited", oldNumber: nil, newNumber: 10)]))
        model.setEditingText("Kept", for: kept)
        model.saveEditing(kept)
        let edited = try #require(model.addComment(path: "a.txt", lines: [DiffLine(kind: .added, text: "line 20 edited", oldNumber: nil, newNumber: 20)]))
        model.setEditingText("Edited away", for: edited)
        model.saveEditing(edited)
        #expect(model.comments.allSatisfy { $0.baseOid == base })

        detail.headRefOid = headB
        session.reload(detail, candidates: [])
        try await Self.waitUntil { session.shownHeadOid == headB }
        let drafts = session.drafts.comments
        #expect(drafts.first { $0.id == kept }?.lines == 12...12)
        #expect(drafts.first { $0.id == kept }?.headOid == headB)
        let stale = try #require(drafts.first { $0.id == edited })
        #expect(stale.isStale)
        #expect(stale.staleReason == .codeChanged)
        #expect(stale.headOid == headA)

        let snippet = try #require(await PullRequestFilesSession.staleSnippet(for: stale, in: root))
        #expect(snippet.map(\.number) == Array(17...23))
        #expect(snippet.filter(\.isMarked).map(\.text) == ["line 20 edited"])
    }

    @Test func noCloneIsItsOwnState() async throws {
        let session = PullRequestFilesSession(reference: reference, store: ReviewStore()) { _ in nil }
        session.load(PullRequestDetail.fixture(reference: reference), candidates: [])
        try await Self.waitUntil { session.phase == .noClone }
        #expect(session.phase.plumeValue == "no-clone")
    }

    // MARK: Helpers

    private static func waitUntil(_ condition: () -> Bool) async throws {
        await waitForObservedCondition(condition)
    }

}
