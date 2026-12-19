#if DEBUG
import Foundation

/// GitHub's side of one fake pull request: the state a fetch returns, and
/// every mutation, applied the way GitHub applies it. Refusals throw
/// `GitHubGraphQLError` with GitHub's wording where we have seen it
/// (`docs/review.md` lists which), so the UI meets the same failures it
/// would meet live.
///
/// Changes made by someone else, like a push or an incoming comment, land
/// here at once and reach the viewer on their next fetch.
nonisolated struct FakeGitHubServer: Sendable {
    typealias Detail = PullRequestDetail

    private(set) var detail: Detail
    let repository: FakeGitHubRepository.Built
    var repositoryLabels: [Detail.Label]
    var assignableUsers: [Detail.Actor]
    /// Someone other than the viewer, who authors incoming comments and reviews.
    var collaborator: Detail.Actor
    private(set) var isPushed = false
    private var incoming: [Detail.TimelineItem] = []
    private var incomingThreads: [Detail.ReviewThread] = []
    private var nextID = 1
    private let now: @Sendable () -> Date

    init(
        detail: Detail,
        repository: FakeGitHubRepository.Built,
        repositoryLabels: [Detail.Label],
        assignableUsers: [Detail.Actor],
        collaborator: Detail.Actor,
        now: @escaping @Sendable () -> Date
    ) {
        self.detail = detail
        self.repository = repository
        self.repositoryLabels = repositoryLabels
        self.assignableUsers = assignableUsers
        self.collaborator = collaborator
        self.now = now
    }

    var viewer: Detail.Actor {
        assignableUsers.first { $0.login == detail.viewer.login } ?? Detail.Actor(login: detail.viewer.login)
    }

    var isViewersOwn: Bool { detail.author?.login == detail.viewer.login }

    /// The commits a review may be pinned to.
    var pullRequestCommits: [FakeGitHubRepository.Commit] {
        repository.commits + (isPushed ? [repository.pushed] : [])
    }

    /// What a fetch returns. Delivers whatever arrived from others since.
    mutating func fetch() -> Detail {
        if !incoming.isEmpty || !incomingThreads.isEmpty {
            let arrived = incoming
            detail.threads += incomingThreads
            detail.timeline += arrived
            for case .review(let review) in arrived {
                if let author = review.author, author.login != detail.author?.login { recordReview(by: author, state: review.state) }
            }
            incoming = []
            incomingThreads = []
        }
        return detail
    }

    // MARK: Reviews and threads

    mutating func submitReview(_ submission: PullRequestReviewSubmission, clientHeadOid: String) throws {
        switch submission.event {
        case .approve where isViewersOwn: throw refusal("Can not approve your own pull request")
        case .requestChanges where isViewersOwn: throw refusal("Can not request changes on your own pull request")
        case .approve, .requestChanges: try require(detail.viewer.canReview, "AddPullRequestReview")
        case .comment: try require(detail.viewer.canComment, "AddPullRequestReview")
        }
        let commitOid = submission.commitOID ?? clientHeadOid
        guard let commit = pullRequestCommits.first(where: { $0.oid == commitOid }) else {
            throw refusal("Commit \(commitOid.prefix(7)) is not part of this pull request")
        }
        let hunks = repository.hunks[commit.oid] ?? [:]
        let author = viewer
        let submittedAt = now()
        var threads: [Detail.ReviewThread] = []
        for draft in submission.comments {
            guard let fileHunks = hunks[draft.path] else { throw refusal("Path could not be resolved") }
            guard let hunk = Self.hunkIndex(containing: draft.line, side: draft.side, in: fileHunks) else {
                throw refusal("Line could not be resolved")
            }
            if let start = draft.startLine, Self.hunkIndex(containing: start, side: draft.side, in: fileHunks) != hunk {
                throw refusal("Start line must be part of the same hunk as the line")
            }
            var thread = Detail.ReviewThread(
                id: makeID("PRRT"), path: draft.path, side: draft.side, line: draft.line, startLine: draft.startLine,
                originalLine: draft.line, isResolved: false, isOutdated: false, isCollapsed: false,
                viewerCanResolve: true, viewerCanReply: true,
                comments: [comment(draft.body, by: author, at: submittedAt)],
                diffHunk: Self.diffHunkText(fileHunks[hunk], endingAt: draft.line, side: draft.side),
                originalStartLine: draft.startLine, originalCommitOid: commit.oid
            )
            if commit.oid != detail.headRefOid, let head = repository.commit(detail.headRefOid) {
                thread = Self.relocate(thread, from: commit.spec.tree, to: head.spec.tree, hunks: repository.hunks[head.oid] ?? [:])
            }
            threads.append(thread)
        }
        let state: Detail.Review.State = switch submission.event {
        case .approve: .approved
        case .requestChanges: .changesRequested
        case .comment: .commented
        }
        detail.threads += threads
        // GitHub hides a commented review that says nothing.
        if !submission.body.isEmpty || !threads.isEmpty || state != .commented {
            let review = Detail.Review(
                id: makeID("PRR"), author: author, state: state, body: submission.body,
                submittedAt: submittedAt, threadIDs: threads.map(\.id)
            )
            detail.timeline.append(.review(review))
        }
        if !isViewersOwn { recordReview(by: author, state: state) }
        touch()
    }

    mutating func reply(toThread id: String, body: String) throws {
        let index = try threadIndex(id)
        guard detail.threads[index].viewerCanReply else { throw permission("AddPullRequestReviewThreadReply") }
        let reply = comment(body, by: viewer, at: now())
        detail.threads[index].comments.append(reply)
        touch()
    }

    mutating func setResolved(_ resolved: Bool, thread id: String) throws {
        let index = try threadIndex(id)
        guard detail.threads[index].viewerCanResolve else {
            throw permission(resolved ? "ResolveReviewThread" : "UnresolveReviewThread")
        }
        detail.threads[index].isResolved = resolved
        detail.threads[index].isCollapsed = resolved
        touch()
    }

    // MARK: Conversation

    mutating func addComment(_ body: String) throws {
        try require(detail.viewer.canComment, "AddComment")
        let added = comment(body, by: viewer, at: now())
        detail.timeline.append(.comment(added))
        touch()
    }

    mutating func setLabels(_ labels: [Detail.Label]) throws {
        try require(detail.viewer.canEditLabels, "AddLabelsToLabelable")
        for label in labels where !repositoryLabels.contains(where: { $0.id == label.id }) {
            throw refusal("Could not resolve to a node with the global id of '\(label.id)'")
        }
        let date = now()
        let current = Set(detail.labels.map(\.id))
        let desired = Set(labels.map(\.id))
        for label in labels where !current.contains(label.id) {
            appendEvent(.labeled(label), at: date)
        }
        for label in detail.labels where !desired.contains(label.id) {
            appendEvent(.unlabeled(label), at: date)
        }
        detail.labels = labels.compactMap { label in repositoryLabels.first { $0.id == label.id } }
        touch()
    }

    /// `requestReviews(union: false)` for users: exactly `logins` stay
    /// requested, requested teams stay, and reviews already given stay.
    mutating func requestReviews(logins: [String]) throws {
        try require(detail.viewer.canEditReviewers, "RequestReviews")
        let users = try resolveUsers(logins)
        if let author = detail.author, users.contains(where: { $0.login == author.login }) {
            throw refusal("Review cannot be requested from pull request author.")
        }
        let date = now()
        let wanted = Set(users.map(\.login))
        var reviewers: [Detail.Reviewer] = []
        for reviewer in detail.reviewers {
            guard case .user(let actor) = reviewer.identity else {
                reviewers.append(reviewer)
                continue
            }
            if wanted.contains(actor.login) {
                reviewers.append(Detail.Reviewer(identity: reviewer.identity, status: .requested))
            } else if reviewer.status == .requested {
                appendEvent(.reviewRequestRemoved(actor.login), at: date)
            } else {
                reviewers.append(reviewer)
            }
        }
        for user in users where !detail.reviewers.contains(where: { $0.identity == .user(user) || $0.displayName == user.login }) {
            reviewers.append(Detail.Reviewer(identity: .user(user), status: .requested))
            appendEvent(.reviewRequested(user.login), at: date)
        }
        detail.reviewers = reviewers
        recomputeReviewDecision()
        touch()
    }

    mutating func setAssignees(logins: [String]) throws {
        try require(detail.viewer.canEditAssignees, "AddAssigneesToAssignable")
        let users = try resolveUsers(logins)
        let date = now()
        let current = Set(detail.assignees.map(\.login))
        let desired = Set(users.map(\.login))
        for user in users where !current.contains(user.login) { appendEvent(.assigned(user.login), at: date) }
        for user in detail.assignees where !desired.contains(user.login) { appendEvent(.unassigned(user.login), at: date) }
        detail.assignees = users
        touch()
    }

    // MARK: State

    mutating func merge(method: MergeMethod, expectedHeadOid: String) throws {
        try require(detail.viewer.canMerge, "MergePullRequest")
        switch detail.state {
        case .merged: throw refusal("Pull request is already merged")
        case .closed: throw refusal("Pull request is closed")
        case .open: break
        }
        if detail.isDraft { throw refusal("Pull Request is still a draft") }
        if detail.mergeability == .conflicting || detail.mergeStateStatus == .dirty {
            throw refusal("Pull Request is not mergeable")
        }
        if expectedHeadOid != detail.headRefOid { throw refusal("Head branch was modified. Review and try the merge again.") }
        guard detail.allowedMergeMethods.contains(method) else {
            throw refusal("\(Self.methodName(method)) are not allowed on this repository.")
        }
        if detail.mergeStateStatus == .blocked, let failing = detail.checks.first(where: { CheckRollup.folding([$0]) == .failure }) {
            throw refusal("Required status check \"\(failing.name)\" is failing.")
        }
        detail.state = .merged
        detail.mergeStateStatus = .unknown
        appendEvent(.merged(into: detail.baseRefName), at: now())
        touch()
    }

    mutating func close() throws {
        try require(detail.viewer.canClose, "ClosePullRequest")
        guard detail.state == .open else {
            throw refusal(detail.state == .merged ? "Pull request is already merged" : "Pull request is already closed")
        }
        detail.state = .closed
        appendEvent(.closed, at: now())
        touch()
    }

    mutating func reopen() throws {
        try require(detail.viewer.canClose, "ReopenPullRequest")
        guard detail.state == .closed else {
            throw refusal(detail.state == .merged ? "Pull request is already merged" : "Pull request is already open")
        }
        detail.state = .open
        appendEvent(.reopened, at: now())
        touch()
    }

    // MARK: Someone else

    /// Moves the head to the repository's pushed commit: a new commit group
    /// in the timeline, pending checks, and every thread re-placed or
    /// outdated the way GitHub does it.
    mutating func pushNewCommits() throws {
        guard !isPushed else { throw refusal("The fake pull request has no more commits to push") }
        guard detail.state == .open else { throw refusal("Pull request is \(detail.state == .merged ? "merged" : "closed")") }
        let pushed = repository.pushed
        let previous = repository.commit(detail.headRefOid)?.spec.tree ?? [:]
        let hunks = repository.hunks[pushed.oid] ?? [:]
        detail.threads = detail.threads.map { Self.relocate($0, from: previous, to: pushed.spec.tree, hunks: hunks) }
        isPushed = true
        detail.headRefOid = pushed.oid
        let stats = repository.stats(at: pushed.oid)
        detail.additions = stats.additions
        detail.deletions = stats.deletions
        detail.changedFiles = stats.changedFiles
        detail.checks = detail.checks.map { CheckContext(name: $0.name, status: "IN_PROGRESS", startedAt: now(), url: $0.url) }
        detail.timeline.append(.commits([Detail.Commit(
            oid: pushed.oid, abbreviatedOid: String(pushed.oid.prefix(7)), messageHeadline: pushed.headline,
            author: detail.author, date: now(), checkRollup: .pending
        )]))
        touch()
    }

    mutating func queueIncomingComment(_ body: String = "Thanks for the update. I'll take another look this afternoon.") {
        let arriving = comment(body, by: collaborator, at: now(), viewerDidAuthor: false)
        incoming.append(.comment(arriving))
    }

    /// A changes-requested review with one thread on the head's first
    /// added line in the greeter.
    mutating func queueIncomingReview() {
        let date = now()
        var threadIDs: [String] = []
        let path = "Sources/Greeter/Greeter.swift"
        if let hunks = repository.hunks[detail.headRefOid]?[path],
           let index = hunks.firstIndex(where: { $0.lines.contains { $0.kind == .added } }),
           let line = hunks[index].lines.first(where: { $0.kind == .added })?.newNumber {
            let thread = Detail.ReviewThread(
                id: makeID("PRRT"), path: path, side: .new, line: line, startLine: nil, originalLine: line,
                isResolved: false, isOutdated: false, isCollapsed: false, viewerCanResolve: true, viewerCanReply: true,
                comments: [comment("Could this read the trimmed name once, up front?", by: collaborator, at: date, viewerDidAuthor: false)],
                diffHunk: Self.diffHunkText(hunks[index], endingAt: line, side: .new),
                originalStartLine: nil, originalCommitOid: detail.headRefOid
            )
            incomingThreads.append(thread)
            threadIDs.append(thread.id)
        }
        let review = Detail.Review(
            id: makeID("PRR"), author: collaborator, state: .changesRequested,
            body: "One more thing before this goes in.", submittedAt: date, threadIDs: threadIDs
        )
        incoming.append(.review(review))
    }

    // MARK: Lookups

    func assignableUsers(matching query: String) -> [Detail.Actor] {
        guard !query.isEmpty else { return assignableUsers }
        return assignableUsers.filter {
            $0.login.localizedCaseInsensitiveContains(query) || ($0.name?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    // MARK: Diff placement

    /// The hunk holding `line` on `side`, context lines included.
    static func hunkIndex(containing line: Int, side: DiffSide, in hunks: [DiffHunk]) -> Int? {
        hunks.firstIndex { hunk in
            hunk.lines.contains { (side == .new ? $0.newNumber : $0.oldNumber) == line }
        }
    }

    /// GitHub's `diffHunk`: the hunk from its header down to the commented line.
    static func diffHunkText(_ hunk: DiffHunk, endingAt line: Int, side: DiffSide) -> String {
        var rows = [hunk.header]
        for diffLine in hunk.lines {
            let marker = switch diffLine.kind {
            case .added: "+"
            case .removed: "-"
            case .context: " "
            }
            rows.append(marker + diffLine.text)
            if (side == .new ? diffLine.newNumber : diffLine.oldNumber) == line { break }
        }
        return rows.joined(separator: "\n")
    }

    /// Where a thread sits once the head moves from `old` to `new`: on the
    /// same text nearest its old place, if that is still in a hunk, and
    /// outdated otherwise. The old side is the base, which never moves.
    static func relocate(_ thread: Detail.ReviewThread, from old: FakeGitHubRepository.Tree, to new: FakeGitHubRepository.Tree, hunks: [String: [DiffHunk]]) -> Detail.ReviewThread {
        guard let line = thread.line, !thread.isOutdated else { return thread }
        var moved = thread
        let fileHunks = hunks[thread.path] ?? []
        if thread.side == .old {
            if hunkIndex(containing: line, side: .old, in: fileHunks) == nil { moved.outdate() }
            return moved
        }
        let oldLines = GitDiffEngine.lines(of: old[thread.path] ?? "")
        let newLines = GitDiffEngine.lines(of: new[thread.path] ?? "")
        let first = thread.startLine ?? line
        guard first >= 1, line <= oldLines.count else {
            moved.outdate()
            return moved
        }
        let block = Array(oldLines[(first - 1)..<line])
        let candidates = newLines.indices.filter { start in
            start + block.count <= newLines.count && Array(newLines[start..<(start + block.count)]) == block
        }
        guard let start = candidates.min(by: { abs($0 + 1 - first) < abs($1 + 1 - first) }) else {
            moved.outdate()
            return moved
        }
        let offset = start + 1 - first
        let newLine = line + offset
        let newStart = thread.startLine.map { $0 + offset }
        guard let hunk = hunkIndex(containing: newLine, side: .new, in: fileHunks),
              newStart.map({ hunkIndex(containing: $0, side: .new, in: fileHunks) == hunk }) ?? true
        else {
            moved.outdate()
            return moved
        }
        moved.line = newLine
        moved.startLine = newStart
        return moved
    }

    // MARK: Helpers

    private func refusal(_ message: String) -> GitHubGraphQLError {
        GitHubGraphQLError(message: message)
    }

    private func permission(_ mutation: String) -> GitHubGraphQLError {
        refusal("\(detail.viewer.login) does not have the correct permissions to execute `\(mutation)`")
    }

    private func require(_ allowed: Bool, _ mutation: String) throws {
        if !allowed { throw permission(mutation) }
    }

    private func threadIndex(_ id: String) throws -> Int {
        guard let index = detail.threads.firstIndex(where: { $0.id == id }) else {
            throw refusal("Could not resolve to a node with the global id of '\(id)'")
        }
        return index
    }

    private func resolveUsers(_ logins: [String]) throws -> [Detail.Actor] {
        try logins.map { login in
            guard let user = assignableUsers.first(where: { $0.login.lowercased() == login.lowercased() }) else {
                throw refusal("Could not resolve to a User with the login of '\(login)'.")
            }
            return user
        }
    }

    private mutating func recordReview(by author: Detail.Actor, state: Detail.Review.State) {
        let status: Detail.Reviewer.Status = switch state {
        case .approved: .approved
        case .changesRequested: .changesRequested
        case .commented, .pending: .commented
        case .dismissed: .dismissed
        }
        if let index = detail.reviewers.firstIndex(where: { $0.identity == .user(author) || $0.displayName == author.login }) {
            // A comment leaves an earlier approval or request for changes standing.
            if status != .commented || detail.reviewers[index].status == .requested {
                detail.reviewers[index].status = status
            }
        } else {
            detail.reviewers.append(Detail.Reviewer(identity: .user(author), status: status))
        }
        recomputeReviewDecision()
    }

    private mutating func recomputeReviewDecision() {
        let statuses = detail.reviewers.map(\.status)
        detail.reviewDecision = if statuses.contains(.changesRequested) {
            .changesRequested
        } else if statuses.contains(.approved) {
            .approved
        } else {
            .none
        }
    }

    private mutating func appendEvent(_ kind: Detail.Event.Kind, at date: Date) {
        let event = Detail.Event(id: makeID("EV"), actor: viewer, date: date, kind: kind)
        detail.timeline.append(.event(event))
    }

    private mutating func touch() {
        detail.updatedAt = now()
    }

    private mutating func makeID(_ prefix: String) -> String {
        defer { nextID += 1 }
        return "\(prefix)_fake_\(nextID)"
    }

    private mutating func comment(_ body: String, by author: Detail.Actor, at date: Date, viewerDidAuthor: Bool = true) -> Detail.Comment {
        let id = makeID("C")
        return Detail.Comment(
            id: id, databaseID: 50_000 + nextID, author: author, body: body, createdAt: date,
            url: URL(string: detail.url.absoluteString + "#discussion_r\(50_000 + nextID)"),
            isMinimized: false, viewerDidAuthor: viewerDidAuthor
        )
    }

    private static func methodName(_ method: MergeMethod) -> String {
        switch method {
        case .merge: "Merge commits"
        case .squash: "Squash merges"
        case .rebase: "Rebase merges"
        }
    }
}

nonisolated extension PullRequestDetail.ReviewThread {
    fileprivate mutating func outdate() {
        line = nil
        startLine = nil
        isOutdated = true
    }
}
#endif
