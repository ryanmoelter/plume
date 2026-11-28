import Foundation
import Observation

nonisolated extension PullRequestDetail {
    /// A realistic open pull request for previews and tests: three labels,
    /// two reviewers, an approved review with two threads, grouped commits
    /// and a spread of events. Its threads cover a multi-line, a resolved and
    /// an outdated thread.
    static let fixture = fixture(reference: PullRequestReference(owner: "ryanmoelter", repo: "plume", number: 412))

    static func fixture(reference: PullRequestReference) -> PullRequestDetail {
        let ryan = Actor(login: "ryanmoelter", name: "Ryan Moelter", avatarURL: URL(string: "https://avatars.githubusercontent.com/u/1?v=4"))
        let sam = Actor(login: "samreviewer", name: "Sam Reviewer", avatarURL: URL(string: "https://avatars.githubusercontent.com/u/2?v=4"))
        let ci = Actor(login: "github-actions", isBot: true)
        let start = Date(timeIntervalSince1970: 1_793_000_000)
        func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

        let enhancement = Label(id: "LA_enhancement", name: "enhancement", colorHex: "a2eeef", description: "New feature or request")
        let review = Label(id: "LA_review", name: "review", colorHex: "5319e7")
        let needsTests = Label(id: "LA_needs_tests", name: "needs tests", colorHex: "fbca04", description: "Add coverage before merging")

        let multiLine = ReviewThread(
            id: "PRRT_multi",
            path: "Plume/UI/Review/ReviewTabView.swift",
            side: .new,
            line: 48,
            startLine: 44,
            originalLine: 48,
            isResolved: false,
            isOutdated: false,
            isCollapsed: false,
            viewerCanResolve: true,
            viewerCanReply: true,
            comments: [
                Comment(
                    id: "PRRC_multi_1", databaseID: 9001, author: sam,
                    body: "These five lines rebuild the header on every model change. Could the header read only `model.base`?",
                    createdAt: at(90), url: URL(string: reference.url + "#discussion_r9001"),
                    isMinimized: false, viewerDidAuthor: false
                ),
                Comment(
                    id: "PRRC_multi_2", databaseID: 9002, author: ryan,
                    body: "Good catch. I'll split the header into its own view.",
                    createdAt: at(120), url: URL(string: reference.url + "#discussion_r9002"),
                    isMinimized: false, viewerDidAuthor: true
                ),
            ],
            diffHunk: "@@ -40,6 +40,12 @@ private struct ReviewTabContent: View {\n     var body: some View {\n+        VStack(spacing: 0) {\n+            header"
        )
        let resolved = ReviewThread(
            id: "PRRT_resolved",
            path: "Plume/Models/TaskTab.swift",
            side: .new,
            line: 94,
            startLine: nil,
            originalLine: 94,
            isResolved: true,
            isOutdated: false,
            isCollapsed: true,
            viewerCanResolve: true,
            viewerCanReply: true,
            comments: [
                Comment(
                    id: "PRRC_resolved_1", databaseID: 9003, author: sam,
                    body: "Needs a default value, or lightweight migration breaks.",
                    createdAt: at(95), url: URL(string: reference.url + "#discussion_r9003"),
                    isMinimized: false, viewerDidAuthor: false
                ),
            ],
            diffHunk: "@@ -91,3 +91,6 @@\n     var vmSlot: Int = 0\n+\n+    var reviewTargetRaw: String? = nil"
        )
        let outdated = ReviewThread(
            id: "PRRT_outdated",
            path: "Plume/Workspace/Diff/GitDiffEngine.swift",
            side: .old,
            line: nil,
            startLine: nil,
            originalLine: 132,
            isResolved: false,
            isOutdated: true,
            isCollapsed: true,
            viewerCanResolve: true,
            viewerCanReply: true,
            comments: [
                Comment(
                    id: "PRRC_outdated_1", databaseID: 9004, author: sam,
                    body: "Why drop the `--no-ext-diff` flag here?",
                    createdAt: at(100), url: URL(string: reference.url + "#discussion_r9004"),
                    isMinimized: false, viewerDidAuthor: false
                ),
            ],
            diffHunk: "@@ -130,4 +130,3 @@\n-            \"--no-ext-diff\","
        )

        let commits: [Commit] = [
            Commit(oid: "8891eff0c2d4a1b7e9f3a5c6d8e0b2a4c6e8f0a1", abbreviatedOid: "8891eff", messageHeadline: "Add a git diff engine for review ranges", author: ryan, date: at(5), checkRollup: .success),
            Commit(oid: "edba312e4f6a8c0e2b4d6f8a0c2e4b6d8f0a2c4e", abbreviatedOid: "edba312", messageHeadline: "Add a debug review tab and task review pane", author: ryan, date: at(20), checkRollup: .success),
            Commit(oid: "fd952dc0a1b3c5d7e9f1a3b5c7d9e1f3a5b7c9d1", abbreviatedOid: "fd952dc", messageHeadline: "Fix stale review loads, gate review UI to Debug", author: ryan, date: at(40), checkRollup: .failure),
        ]
        let laterCommits: [Commit] = [
            Commit(oid: "dc7c5a89e1f3a5b7c9d1e3f5a7b9c1d3e5f7a9b1", abbreviatedOid: "dc7c5a8", messageHeadline: "Drag in the review gutter to comment on lines", author: ryan, date: at(150), checkRollup: .pending),
        ]

        let approval = Review(
            id: "PRR_approved",
            author: sam,
            state: .approved,
            body: "Looks good once the header split lands. The diff engine is a nice piece of work.",
            submittedAt: at(105),
            threadIDs: [multiLine.id, resolved.id, outdated.id]
        )

        let timeline: [TimelineItem] = [
            .event(Event(id: "LE_enhancement", actor: ryan, date: at(1), kind: .labeled(enhancement))),
            .event(Event(id: "LE_review", actor: ryan, date: at(1), kind: .labeled(review))),
            .commits(commits),
            .event(Event(id: "RRE_sam", actor: ryan, date: at(45), kind: .reviewRequested(sam.login))),
            .event(Event(id: "RRE_team", actor: ryan, date: at(45), kind: .reviewRequested("Plume Maintainers"))),
            .event(Event(id: "AE_ryan", actor: ryan, date: at(46), kind: .assigned(ryan.login))),
            .event(Event(id: "RTE_ready", actor: ryan, date: at(50), kind: .readyForReview)),
            .comment(Comment(
                id: "IC_ci", databaseID: 8001, author: ci,
                body: "**Build** finished: 1 failing check. See the run for details.",
                createdAt: at(55), url: URL(string: reference.url + "#issuecomment-8001"),
                isMinimized: true, viewerDidAuthor: false
            )),
            .comment(Comment(
                id: "IC_ryan", databaseID: 8002, author: ryan,
                body: "This is the foundation for the in-app pull request viewer. The Files tab comes next.",
                createdAt: at(60), url: URL(string: reference.url + "#issuecomment-8002"),
                isMinimized: false, viewerDidAuthor: true
            )),
            .review(approval),
            .event(Event(id: "RNE_title", actor: ryan, date: at(130), kind: .renamed(from: "Review spike", to: "Add a review tab for pull requests"))),
            .event(Event(id: "LE_needs_tests", actor: sam, date: at(132), kind: .labeled(needsTests))),
            .event(Event(id: "ULE_review", actor: sam, date: at(133), kind: .unlabeled(review))),
            .event(Event(id: "FPE_1", actor: ryan, date: at(140), kind: .forcePushed(before: "41b8a1e", after: "277d456"))),
            .commits(laterCommits),
        ]

        return PullRequestDetail(
            reference: reference,
            id: "PR_kwDOfixture\(reference.number)",
            title: "Add a review tab for pull requests",
            body: """
            Adds a **review tab** that shows a task's changes or one GitHub pull request.

            - Overview: description, timeline, reviewers and checks
            - Files: every changed file in one diff document

            Closes PLUME-400.
            """,
            url: URL(string: reference.url)!,
            state: .open,
            isDraft: false,
            author: ryan,
            createdAt: at(0),
            updatedAt: at(150),
            baseRefName: "main",
            headRefName: "ryanm/github-pr-review-plume-400",
            baseRefOid: "3f2a1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a",
            headRefOid: laterCommits[0].oid,
            headRepositoryOwner: reference.owner,
            isCrossRepository: false,
            additions: 1_284,
            deletions: 213,
            changedFiles: 27,
            labels: [enhancement, needsTests, Label(id: "LA_ui", name: "ui", colorHex: "0e8a16")],
            assignees: [ryan],
            reviewers: [
                Reviewer(identity: .user(sam), status: .approved),
                Reviewer(identity: .team(slug: "plume-maintainers", name: "Plume Maintainers"), status: .requested),
            ],
            reviewDecision: .approved,
            checks: [
                CheckContext(name: "build", status: "SUCCESS", startedAt: at(150), url: URL(string: "https://github.com/\(reference.owner)/\(reference.repo)/actions/runs/1")),
                CheckContext(name: "test", status: "IN_PROGRESS", startedAt: at(151), url: URL(string: "https://github.com/\(reference.owner)/\(reference.repo)/actions/runs/2")),
                CheckContext(name: "lint", status: "FAILURE", startedAt: at(150), url: URL(string: "https://github.com/\(reference.owner)/\(reference.repo)/actions/runs/3")),
            ],
            mergeability: .mergeable,
            mergeStateStatus: .unstable,
            allowedMergeMethods: [.squash, .merge, .rebase],
            viewer: ViewerPermissions(
                login: ryan.login,
                canUpdate: true,
                canMerge: true,
                canResolveThreads: true,
                canComment: true,
                canReview: false,
                canClose: true,
                canEditLabels: true,
                canEditReviewers: true,
                canEditAssignees: true
            ),
            timeline: timeline,
            threads: [multiLine, resolved, outdated]
        )
    }

    static let fixtureRepositoryLabels: [Label] = [
        Label(id: "LA_enhancement", name: "enhancement", colorHex: "a2eeef", description: "New feature or request"),
        Label(id: "LA_bug", name: "bug", colorHex: "d73a4a", description: "Something isn't working"),
        Label(id: "LA_review", name: "review", colorHex: "5319e7"),
        Label(id: "LA_needs_tests", name: "needs tests", colorHex: "fbca04", description: "Add coverage before merging"),
        Label(id: "LA_ui", name: "ui", colorHex: "0e8a16"),
    ]

    static let fixtureAssignableUsers: [Actor] = [
        Actor(login: "ryanmoelter", name: "Ryan Moelter"),
        Actor(login: "samreviewer", name: "Sam Reviewer"),
        Actor(login: "alexcontributor", name: "Alex Contributor"),
    ]
}

/// An in-memory `PullRequestReviewing` over a fixture: every write edits
/// the detail in place. Set `failure` to make the next load or write fail.
@MainActor
@Observable
final class FixturePullRequestReviewing: PullRequestReviewing {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let reference: PullRequestReference
    private(set) var state: PullRequestDetailState
    private(set) var isRefreshing = false
    private(set) var lastError: String?
    /// Fails the next call with this message, then clears.
    var failure: String?
    /// How long each call waits, so previews can show progress.
    var latency: Duration = .zero

    private var nextID = 0

    init(detail: PullRequestDetail = .fixture) {
        self.reference = detail.reference
        self.state = .loaded(detail)
    }

    init(reference: PullRequestReference, state: PullRequestDetailState) {
        self.reference = reference
        self.state = state
    }

    var detail: PullRequestDetail? {
        if case .loaded(let detail) = state { return detail }
        return storedDetail
    }

    /// The detail a failed refresh keeps.
    private var storedDetail: PullRequestDetail?

    func setActive(_ active: Bool) {}

    func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await wait()
        if let message = takeFailure() {
            storedDetail = detail
            state = .failed(message)
            return
        }
        let current = detail ?? .fixture(reference: reference)
        state = .loaded(current)
        PullRequestTabTitles.shared.record(current)
    }

    func submitReview(_ submission: PullRequestReviewSubmission) async throws {
        try await write { detail in
            let reviewState: PullRequestDetail.Review.State = switch submission.event {
            case .approve: .approved
            case .requestChanges: .changesRequested
            case .comment: .commented
            }
            let author = PullRequestDetail.Actor(login: detail.viewer.login)
            var threadIDs: [String] = []
            for draft in submission.comments {
                let id = makeID("PRRT")
                threadIDs.append(id)
                detail.threads.append(PullRequestDetail.ReviewThread(
                    id: id, path: draft.path, side: draft.side, line: draft.line, startLine: draft.startLine,
                    originalLine: draft.line, isResolved: false, isOutdated: false, isCollapsed: false,
                    viewerCanResolve: true, viewerCanReply: true,
                    comments: [comment(draft.body, author: author)], diffHunk: nil,
                    originalStartLine: draft.startLine, originalCommitOid: submission.commitOID ?? detail.headRefOid
                ))
            }
            detail.timeline.append(.review(PullRequestDetail.Review(
                id: makeID("PRR"), author: author, state: reviewState, body: submission.body,
                submittedAt: Date(), threadIDs: threadIDs
            )))
            if let index = detail.reviewers.firstIndex(where: { $0.identity == .user(author) }) {
                detail.reviewers[index].status = Self.reviewerStatus(reviewState)
            } else {
                detail.reviewers.append(PullRequestDetail.Reviewer(identity: .user(author), status: Self.reviewerStatus(reviewState)))
            }
        }
    }

    func reply(toThread id: String, body: String) async throws {
        try await write { detail in
            guard let index = detail.threads.firstIndex(where: { $0.id == id }) else { throw Failure(message: "No such thread.") }
            detail.threads[index].comments.append(comment(body, author: PullRequestDetail.Actor(login: detail.viewer.login)))
        }
    }

    func setResolved(_ resolved: Bool, thread id: String) async throws {
        try await write { detail in
            guard let index = detail.threads.firstIndex(where: { $0.id == id }) else { throw Failure(message: "No such thread.") }
            detail.threads[index].isResolved = resolved
            detail.threads[index].isCollapsed = resolved
        }
    }

    func addComment(_ body: String) async throws {
        try await write { detail in
            detail.timeline.append(.comment(comment(body, author: PullRequestDetail.Actor(login: detail.viewer.login))))
        }
    }

    func setLabels(_ labels: [PullRequestDetail.Label]) async throws {
        try await write { $0.labels = labels }
    }

    func setReviewers(logins: [String]) async throws {
        try await write { detail in
            let kept = detail.reviewers.filter { reviewer in
                guard case .user(let actor) = reviewer.identity else { return true }
                return logins.contains(actor.login) || reviewer.status != .requested
            }
            let present = Set(kept.compactMap { reviewer -> String? in
                if case .user(let actor) = reviewer.identity { return actor.login }
                return nil
            })
            let added = logins.filter { !present.contains($0) }.map {
                PullRequestDetail.Reviewer(identity: .user(PullRequestDetail.Actor(login: $0)), status: .requested)
            }
            detail.reviewers = kept + added
        }
    }

    func setAssignees(logins: [String]) async throws {
        try await write { detail in
            detail.assignees = logins.map { login in
                detail.assignees.first { $0.login == login } ?? PullRequestDetail.Actor(login: login)
            }
        }
    }

    func merge(method: MergeMethod) async throws {
        try await write { detail in
            guard detail.state == .open else { throw Failure(message: "Only an open pull request can be merged.") }
            detail.state = .merged
            detail.timeline.append(.event(PullRequestDetail.Event(
                id: makeID("ME"), actor: PullRequestDetail.Actor(login: detail.viewer.login), date: Date(),
                kind: .merged(into: detail.baseRefName)
            )))
        }
    }

    func close() async throws {
        try await write { detail in
            detail.state = .closed
            detail.timeline.append(.event(PullRequestDetail.Event(
                id: makeID("CE"), actor: PullRequestDetail.Actor(login: detail.viewer.login), date: Date(), kind: .closed
            )))
        }
    }

    func reopen() async throws {
        try await write { detail in
            detail.state = .open
            detail.timeline.append(.event(PullRequestDetail.Event(
                id: makeID("REE"), actor: PullRequestDetail.Actor(login: detail.viewer.login), date: Date(), kind: .reopened
            )))
        }
    }

    func repositoryLabels() async throws -> [PullRequestDetail.Label] {
        await wait()
        if let message = takeFailure() { throw Failure(message: message) }
        return PullRequestDetail.fixtureRepositoryLabels
    }

    func assignableUsers(matching query: String) async throws -> [PullRequestDetail.Actor] {
        await wait()
        if let message = takeFailure() { throw Failure(message: message) }
        guard !query.isEmpty else { return PullRequestDetail.fixtureAssignableUsers }
        return PullRequestDetail.fixtureAssignableUsers.filter {
            $0.login.localizedCaseInsensitiveContains(query) || ($0.name?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func write(_ change: (inout PullRequestDetail) throws -> Void) async throws {
        await wait()
        if let message = takeFailure() {
            lastError = message
            throw Failure(message: message)
        }
        guard var current = detail else {
            lastError = "The pull request hasn't loaded."
            throw Failure(message: "The pull request hasn't loaded.")
        }
        do {
            try change(&current)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
        current.updatedAt = Date()
        lastError = nil
        state = .loaded(current)
    }

    private func wait() async {
        if latency > .zero { try? await Task.sleep(for: latency) }
    }

    private func takeFailure() -> String? {
        defer { failure = nil }
        return failure
    }

    private func makeID(_ prefix: String) -> String {
        nextID += 1
        return "\(prefix)_fixture_\(nextID)"
    }

    private func comment(_ body: String, author: PullRequestDetail.Actor) -> PullRequestDetail.Comment {
        PullRequestDetail.Comment(
            id: makeID("C"), databaseID: nil, author: author, body: body, createdAt: Date(),
            url: nil, isMinimized: false, viewerDidAuthor: true
        )
    }

    private static func reviewerStatus(_ state: PullRequestDetail.Review.State) -> PullRequestDetail.Reviewer.Status {
        switch state {
        case .approved: .approved
        case .changesRequested: .changesRequested
        case .commented, .pending: .commented
        case .dismissed: .dismissed
        }
    }
}
