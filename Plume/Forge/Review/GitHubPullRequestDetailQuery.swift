import Foundation

/// Fetches one pull request as a `PullRequestDetail`: one query for the
/// whole pull request, then cursor pages for a timeline or a thread list
/// longer than one page. Both connections page backward from the newest, so
/// a list past `maxPages` loses its oldest items.
nonisolated enum GitHubPullRequestDetailQuery {
    static let pageSize = 100
    /// Pages fetched per connection, the first included.
    static let maxPages = 10

    static let timelineItemTypes = [
        "ISSUE_COMMENT", "PULL_REQUEST_REVIEW", "PULL_REQUEST_COMMIT",
        "LABELED_EVENT", "UNLABELED_EVENT", "REVIEW_REQUESTED_EVENT", "REVIEW_REQUEST_REMOVED_EVENT",
        "ASSIGNED_EVENT", "UNASSIGNED_EVENT", "RENAMED_TITLE_EVENT", "HEAD_REF_FORCE_PUSHED_EVENT",
        "BASE_REF_CHANGED_EVENT", "MERGED_EVENT", "CLOSED_EVENT", "REOPENED_EVENT",
        "READY_FOR_REVIEW_EVENT", "CONVERT_TO_DRAFT_EVENT",
    ]

    private static func timelineConnection(_ pageSize: Int) -> String {
        "timelineItems(last: \(pageSize), before: $timelineBefore, itemTypes: [\(timelineItemTypes.joined(separator: ", "))]) "
            + "{ pageInfo { hasPreviousPage startCursor } nodes { ...TimelineItem } }"
    }

    private static func threadsConnection(_ pageSize: Int) -> String {
        "reviewThreads(last: \(pageSize), before: $threadsBefore) { pageInfo { hasPreviousPage startCursor } nodes { ...Thread } }"
    }

    private static let actorFragment = "fragment Who on Actor { __typename login avatarUrl ... on User { name } }"
    private static let labelFragment = "fragment Tag on Label { id name color description }"

    private static let threadFragment = """
        fragment Thread on PullRequestReviewThread { id path diffSide line startLine originalLine originalStartLine \
        isResolved isOutdated isCollapsed viewerCanResolve viewerCanUnresolve viewerCanReply \
        comments(first: 100) { nodes { id databaseId author { ...Who } body createdAt url isMinimized \
        viewerDidAuthor diffHunk pullRequestReview { id } originalCommit { oid } } } }
        """

    private static let eventFields = "id actor { ...Who } createdAt"
    private static let requested = "requestedReviewer { __typename ... on Actor { login } ... on Team { name } }"

    private static var timelineFragment: String {
        "fragment TimelineItem on PullRequestTimelineItems { __typename "
            + "... on IssueComment { id databaseId author { ...Who } body createdAt url isMinimized viewerDidAuthor } "
            + "... on PullRequestReview { id author { ...Who } state body submittedAt createdAt viewerDidAuthor } "
            + "... on PullRequestCommit { id commit { oid abbreviatedOid messageHeadline committedDate "
            + "author { name user { ...Who } } statusCheckRollup { state } } } "
            + "... on LabeledEvent { \(eventFields) label { ...Tag } } "
            + "... on UnlabeledEvent { \(eventFields) label { ...Tag } } "
            + "... on ReviewRequestedEvent { \(eventFields) \(requested) } "
            + "... on ReviewRequestRemovedEvent { \(eventFields) \(requested) } "
            + "... on AssignedEvent { \(eventFields) assignee { __typename ... on Actor { login } } } "
            + "... on UnassignedEvent { \(eventFields) assignee { __typename ... on Actor { login } } } "
            + "... on RenamedTitleEvent { \(eventFields) previousTitle currentTitle } "
            + "... on HeadRefForcePushedEvent { \(eventFields) beforeCommit { abbreviatedOid } afterCommit { abbreviatedOid } } "
            + "... on BaseRefChangedEvent { \(eventFields) previousRefName currentRefName } "
            + "... on MergedEvent { \(eventFields) mergeRefName } "
            + "... on ClosedEvent { \(eventFields) } "
            + "... on ReopenedEvent { \(eventFields) } "
            + "... on ReadyForReviewEvent { \(eventFields) } "
            + "... on ConvertToDraftEvent { \(eventFields) } }"
    }

    /// GitHub rejects a declared variable the operation never uses, so each
    /// query declares only the cursors it reads.
    private static func header(_ cursors: String...) -> String {
        "query($owner: String!, $name: String!, $number: Int!\(cursors.map { ", $\($0): String" }.joined()))"
    }

    static func detailQuery(pageSize: Int = pageSize) -> String {
        """
        \(header("timelineBefore", "threadsBefore")) { viewer { login } repository(owner: $owner, name: $name) { \
        mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed viewerPermission \
        pullRequest(number: $number) { id number title body url state isDraft createdAt updatedAt locked \
        author { ...Who } baseRefName headRefName baseRefOid headRefOid headRepositoryOwner { login } \
        isCrossRepository additions deletions changedFiles \
        labels(first: 50) { nodes { ...Tag } } assignees(first: 50) { nodes { ...Who } } \
        reviewRequests(first: 50) { nodes { requestedReviewer { __typename ... on Actor { ...Who } ... on Team { id slug name } } } } \
        latestOpinionatedReviews(first: 50) { nodes { state author { ...Who } } } \
        latestReviews(first: 50) { nodes { state author { ...Who } } } \
        reviewDecision mergeable mergeStateStatus viewerCanUpdate viewerCanMergeAsAdmin viewerCanClose \
        viewerCanReopen viewerCanLabel viewerCanAssign viewerDidAuthor \
        commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes { __typename \
        ... on StatusContext { context state createdAt targetUrl } \
        ... on CheckRun { name conclusion status startedAt detailsUrl } } } } } } } \
        \(threadsConnection(pageSize)) \(timelineConnection(pageSize)) } } } \
        \(actorFragment) \(labelFragment) \(threadFragment) \(timelineFragment)
        """
    }

    static func timelinePageQuery(pageSize: Int = pageSize) -> String {
        "\(header("timelineBefore")) { repository(owner: $owner, name: $name) { pullRequest(number: $number) { \(timelineConnection(pageSize)) } } } "
            + "\(actorFragment) \(labelFragment) \(timelineFragment)"
    }

    static func threadsPageQuery(pageSize: Int = pageSize) -> String {
        "\(header("threadsBefore")) { repository(owner: $owner, name: $name) { pullRequest(number: $number) { \(threadsConnection(pageSize)) } } } "
            + "\(actorFragment) \(threadFragment)"
    }

    private static func variables(_ reference: PullRequestReference, cursors: [String: String?]) -> [String: JSONValue] {
        var variables: [String: JSONValue] = [
            "owner": .string(reference.owner),
            "name": .string(reference.repo),
            "number": JSONValue(reference.number),
        ]
        for (name, cursor) in cursors { variables[name] = JSONValue(cursor) }
        return variables
    }

    static func detailRequest(_ reference: PullRequestReference, pageSize: Int = pageSize) -> GitHubGraphQLRequest {
        GitHubGraphQLRequest(
            query: detailQuery(pageSize: pageSize),
            variables: variables(reference, cursors: ["timelineBefore": nil, "threadsBefore": nil])
        )
    }

    static func timelinePageRequest(_ reference: PullRequestReference, before cursor: String, pageSize: Int = pageSize) -> GitHubGraphQLRequest {
        GitHubGraphQLRequest(query: timelinePageQuery(pageSize: pageSize), variables: variables(reference, cursors: ["timelineBefore": cursor]))
    }

    static func threadsPageRequest(_ reference: PullRequestReference, before cursor: String, pageSize: Int = pageSize) -> GitHubGraphQLRequest {
        GitHubGraphQLRequest(query: threadsPageQuery(pageSize: pageSize), variables: variables(reference, cursors: ["threadsBefore": cursor]))
    }

    /// A pull request as fetched: the detail plus what writes need that the
    /// model does not carry.
    struct Fetched: Sendable, Equatable {
        var detail: PullRequestDetail
        /// Requested teams' node ids by slug, since replacing review requests
        /// must name the teams it keeps.
        var teamIDs: [String: String]
    }

    @concurrent
    static func fetch(_ reference: PullRequestReference, pageSize: Int = pageSize, run: GitHubGraphQL.Runner) async throws -> Fetched {
        let first = try await GitHubGraphQL.send(detailRequest(reference, pageSize: pageSize), decoding: Response.self, run: run)
        guard var pullRequest = first.data?.repository?.pullRequest else {
            throw GitHubGraphQLError(message: "Could not resolve to a PullRequest with the number of \(reference.number).")
        }
        var timeline = pullRequest.timelineItems?.nodes ?? []
        var timelinePage = pullRequest.timelineItems?.pageInfo
        var pages = 1
        while let cursor = timelinePage?.previousCursor, pages < maxPages {
            let page = try await GitHubGraphQL.send(timelinePageRequest(reference, before: cursor, pageSize: pageSize), decoding: Response.self, run: run)
            let connection = page.data?.repository?.pullRequest?.timelineItems
            timeline = (connection?.nodes ?? []) + timeline
            timelinePage = connection?.pageInfo
            pages += 1
        }
        var threads = pullRequest.reviewThreads?.nodes ?? []
        var threadsPage = pullRequest.reviewThreads?.pageInfo
        pages = 1
        while let cursor = threadsPage?.previousCursor, pages < maxPages {
            let page = try await GitHubGraphQL.send(threadsPageRequest(reference, before: cursor, pageSize: pageSize), decoding: Response.self, run: run)
            let connection = page.data?.repository?.pullRequest?.reviewThreads
            threads = (connection?.nodes ?? []) + threads
            threadsPage = connection?.pageInfo
            pages += 1
        }
        pullRequest.timelineItems = Page(pageInfo: timelinePage, nodes: timeline)
        pullRequest.reviewThreads = Page(pageInfo: threadsPage, nodes: threads)
        return try assemble(first, pullRequest: pullRequest, reference: reference)
    }

    /// Decodes one detail response with no further pages.
    static func decode(_ data: Data, reference: PullRequestReference) throws -> Fetched {
        try GitHubGraphQL.checkErrors(in: data)
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard let pullRequest = response.data?.repository?.pullRequest else {
            throw GitHubGraphQLError(message: "Could not resolve to a PullRequest with the number of \(reference.number).")
        }
        return try assemble(response, pullRequest: pullRequest, reference: reference)
    }
}

// MARK: - Response

nonisolated extension GitHubPullRequestDetailQuery {
    struct PageInfo: Decodable, Sendable {
        var hasNextPage: Bool?
        var endCursor: String?
        var hasPreviousPage: Bool?
        var startCursor: String?

        var nextCursor: String? { hasNextPage == true ? endCursor : nil }
        var previousCursor: String? { hasPreviousPage == true ? startCursor : nil }
    }

    struct Page<Node: Decodable & Sendable>: Decodable, Sendable {
        var pageInfo: PageInfo?
        /// GitHub nulls a node it cannot show, such as one by a blocked user.
        var nodes: [Node?]?

        init(pageInfo: PageInfo?, nodes: [Node?]) {
            self.pageInfo = pageInfo
            self.nodes = nodes
        }

        var present: [Node] { (nodes ?? []).compactMap { $0 } }
    }

    struct ActorNode: Decodable, Sendable {
        let __typename: String?
        let login: String?
        let avatarUrl: String?
        let name: String?

        var actor: PullRequestDetail.Actor? {
            guard let login else { return nil }
            return PullRequestDetail.Actor(
                login: login,
                name: name.flatMap { $0.isEmpty ? nil : $0 },
                avatarURL: avatarUrl.flatMap(URL.init(string:)),
                isBot: __typename == "Bot"
            )
        }
    }

    struct LabelNode: Decodable, Sendable {
        let id: String
        let name: String
        let color: String?
        let description: String?

        var label: PullRequestDetail.Label {
            PullRequestDetail.Label(
                id: id,
                name: name,
                colorHex: color ?? "ededed",
                description: description.flatMap { $0.isEmpty ? nil : $0 }
            )
        }
    }

    struct IDNode: Decodable, Sendable { let id: String? }

    struct OidNode: Decodable, Sendable { let oid: String? }

    struct RequestedReviewerNode: Decodable, Sendable {
        let __typename: String?
        let id: String?
        let login: String?
        let avatarUrl: String?
        /// A user's display name or a team's name.
        let name: String?
        let slug: String?
    }

    struct ReviewRequestNode: Decodable, Sendable { let requestedReviewer: RequestedReviewerNode? }

    struct ReviewStateNode: Decodable, Sendable {
        let state: String?
        let author: ActorNode?
    }

    struct ThreadCommentNode: Decodable, Sendable {
        let id: String
        let databaseId: Int?
        let author: ActorNode?
        let body: String?
        let createdAt: String?
        let url: String?
        let isMinimized: Bool?
        let viewerDidAuthor: Bool?
        let diffHunk: String?
        let pullRequestReview: IDNode?
        let originalCommit: OidNode?

        var comment: PullRequestDetail.Comment {
            PullRequestDetail.Comment(
                id: id,
                databaseID: databaseId,
                author: author?.actor,
                body: body ?? "",
                createdAt: GitHubDate.parse(createdAt) ?? .distantPast,
                url: url.flatMap(URL.init(string:)),
                isMinimized: isMinimized ?? false,
                viewerDidAuthor: viewerDidAuthor ?? false
            )
        }
    }

    struct ThreadNode: Decodable, Sendable {
        let id: String
        let path: String
        let diffSide: String?
        let line: Int?
        let startLine: Int?
        let originalLine: Int?
        let originalStartLine: Int?
        let isResolved: Bool?
        let isOutdated: Bool?
        let isCollapsed: Bool?
        let viewerCanResolve: Bool?
        let viewerCanUnresolve: Bool?
        let viewerCanReply: Bool?
        let comments: Page<ThreadCommentNode>?
    }

    struct CommitAuthor: Decodable, Sendable {
        let name: String?
        let user: ActorNode?
    }

    struct RollupState: Decodable, Sendable { let state: String? }

    struct CommitNode: Decodable, Sendable {
        let oid: String
        let abbreviatedOid: String?
        let messageHeadline: String?
        let committedDate: String?
        let author: CommitAuthor?
        let statusCheckRollup: RollupState?
    }

    struct AbbreviatedCommit: Decodable, Sendable { let abbreviatedOid: String? }

    struct AssigneeNode: Decodable, Sendable { let login: String? }

    /// Every timeline member's fields in one flat shape, told apart by
    /// `__typename`.
    struct TimelineNode: Decodable, Sendable {
        let __typename: String
        let id: String?
        let databaseId: Int?
        let author: ActorNode?
        let actor: ActorNode?
        let body: String?
        let createdAt: String?
        let url: String?
        let isMinimized: Bool?
        let viewerDidAuthor: Bool?
        let state: String?
        let submittedAt: String?
        let commit: CommitNode?
        let label: LabelNode?
        let requestedReviewer: RequestedReviewerNode?
        let assignee: AssigneeNode?
        let previousTitle: String?
        let currentTitle: String?
        let beforeCommit: AbbreviatedCommit?
        let afterCommit: AbbreviatedCommit?
        let previousRefName: String?
        let currentRefName: String?
        let mergeRefName: String?
    }

    struct PullRequestNode: Decodable, Sendable {
        let id: String?
        let number: Int?
        let title: String?
        let body: String?
        let url: String?
        let state: String?
        let isDraft: Bool?
        let createdAt: String?
        let updatedAt: String?
        let locked: Bool?
        let author: ActorNode?
        let baseRefName: String?
        let headRefName: String?
        let baseRefOid: String?
        let headRefOid: String?
        let headRepositoryOwner: AssigneeNode?
        let isCrossRepository: Bool?
        let additions: Int?
        let deletions: Int?
        let changedFiles: Int?
        let labels: Page<LabelNode>?
        let assignees: Page<ActorNode>?
        let reviewRequests: Page<ReviewRequestNode>?
        let latestOpinionatedReviews: Page<ReviewStateNode>?
        let latestReviews: Page<ReviewStateNode>?
        let reviewDecision: String?
        let mergeable: String?
        let mergeStateStatus: String?
        let viewerCanUpdate: Bool?
        let viewerCanMergeAsAdmin: Bool?
        let viewerCanClose: Bool?
        let viewerCanReopen: Bool?
        let viewerCanLabel: Bool?
        let viewerCanAssign: Bool?
        let viewerDidAuthor: Bool?
        let commits: GitHubPRNode.Commits?
        var reviewThreads: Page<ThreadNode>?
        var timelineItems: Page<TimelineNode>?
    }

    struct RepositoryNode: Decodable, Sendable {
        let mergeCommitAllowed: Bool?
        let squashMergeAllowed: Bool?
        let rebaseMergeAllowed: Bool?
        let viewerPermission: String?
        let pullRequest: PullRequestNode?
    }

    struct Viewer: Decodable, Sendable { let login: String? }

    struct Payload: Decodable, Sendable {
        let viewer: Viewer?
        let repository: RepositoryNode?
    }

    struct Response: Decodable, Sendable { let data: Payload? }
}

// MARK: - Assembly

nonisolated extension GitHubPullRequestDetailQuery {
    static func assemble(_ response: Response, pullRequest node: PullRequestNode, reference: PullRequestReference) throws -> Fetched {
        guard let id = node.id else { throw GitHubGraphQLError(message: "GitHub returned a pull request with no id.") }
        let repository = response.data?.repository
        let state = PullRequestState(rawValue: node.state ?? "") ?? .open
        let author = node.author?.actor
        let viewerLogin = response.data?.viewer?.login ?? ""

        let threads = (node.reviewThreads?.present ?? []).compactMap(thread)
        let threadReviewIDs = threads.reduce(into: [String: [String]]()) { result, entry in
            if let reviewID = entry.reviewID { result[reviewID, default: []].append(entry.thread.id) }
        }

        var teamIDs: [String: String] = [:]
        for request in node.reviewRequests?.present ?? [] {
            if let reviewer = request.requestedReviewer, reviewer.__typename == "Team", let slug = reviewer.slug, let teamID = reviewer.id {
                teamIDs[slug] = teamID
            }
        }

        let permission = repository?.viewerPermission ?? ""
        let canWrite = ["ADMIN", "MAINTAIN", "WRITE"].contains(permission)
        let canTriage = canWrite || permission == "TRIAGE"
        let viewerDidAuthor = node.viewerDidAuthor ?? false

        let detail = PullRequestDetail(
            reference: reference,
            id: id,
            title: node.title ?? "",
            body: node.body ?? "",
            url: node.url.flatMap(URL.init(string:)) ?? URL(string: reference.url)!,
            state: state,
            isDraft: node.isDraft ?? false,
            author: author,
            createdAt: GitHubDate.parse(node.createdAt) ?? .distantPast,
            updatedAt: GitHubDate.parse(node.updatedAt) ?? .distantPast,
            baseRefName: node.baseRefName ?? "",
            headRefName: node.headRefName ?? "",
            baseRefOid: node.baseRefOid ?? "",
            headRefOid: node.headRefOid ?? "",
            headRepositoryOwner: node.headRepositoryOwner?.login,
            isCrossRepository: node.isCrossRepository ?? false,
            additions: node.additions ?? 0,
            deletions: node.deletions ?? 0,
            changedFiles: node.changedFiles ?? 0,
            labels: (node.labels?.present ?? []).map(\.label),
            assignees: (node.assignees?.present ?? []).compactMap(\.actor),
            reviewers: reviewers(node, authorLogin: author?.login),
            reviewDecision: ReviewDecision(rawValue: node.reviewDecision),
            checks: CheckContext.latestRuns(
                (node.commits?.nodes?.first?.commit?.statusCheckRollup?.contexts?.nodes ?? []).map(\.checkContext)
            ),
            mergeability: PullRequestDetail.Mergeability(rawValue: (node.mergeable ?? "").lowercased()) ?? .unknown,
            mergeStateStatus: mergeStateStatus(node.mergeStateStatus),
            allowedMergeMethods: [
                repository?.mergeCommitAllowed == true ? MergeMethod.merge : nil,
                repository?.squashMergeAllowed == true ? .squash : nil,
                repository?.rebaseMergeAllowed == true ? .rebase : nil,
            ].compactMap { $0 },
            viewer: PullRequestDetail.ViewerPermissions(
                login: viewerLogin,
                canUpdate: node.viewerCanUpdate ?? false,
                canMerge: state == .open && (canWrite || node.viewerCanMergeAsAdmin == true),
                canResolveThreads: canWrite || viewerDidAuthor,
                canComment: node.locked != true || canWrite,
                canReview: state == .open && !viewerDidAuthor,
                canClose: state == .open ? node.viewerCanClose ?? false : node.viewerCanReopen ?? false,
                canEditLabels: node.viewerCanLabel ?? canTriage,
                canEditReviewers: canTriage,
                canEditAssignees: node.viewerCanAssign ?? canTriage
            ),
            timeline: timeline(node.timelineItems?.present ?? [], threadIDsByReview: threadReviewIDs),
            threads: threads.map(\.thread),
            isTimelineTruncated: node.timelineItems?.pageInfo?.hasPreviousPage == true,
            areThreadsTruncated: node.reviewThreads?.pageInfo?.hasPreviousPage == true
        )
        return Fetched(detail: detail, teamIDs: teamIDs)
    }

    private static func thread(_ node: ThreadNode) -> (thread: PullRequestDetail.ReviewThread, reviewID: String?)? {
        let comments = node.comments?.present ?? []
        guard let first = comments.first else { return nil }
        let isResolved = node.isResolved ?? false
        let thread = PullRequestDetail.ReviewThread(
            id: node.id,
            path: node.path,
            side: node.diffSide == "LEFT" ? .old : .new,
            line: node.line,
            // GitHub repeats `line` here for a single-line thread.
            startLine: node.startLine == node.line ? nil : node.startLine,
            originalLine: node.originalLine,
            isResolved: isResolved,
            isOutdated: node.isOutdated ?? false,
            isCollapsed: node.isCollapsed ?? isResolved,
            viewerCanResolve: (isResolved ? node.viewerCanUnresolve : node.viewerCanResolve) ?? false,
            viewerCanReply: node.viewerCanReply ?? false,
            comments: comments.map(\.comment),
            diffHunk: first.diffHunk,
            originalStartLine: node.originalStartLine == node.originalLine ? nil : node.originalStartLine,
            originalCommitOid: first.originalCommit?.oid
        )
        return (thread, first.pullRequestReview?.id)
    }

    /// Requested reviewers stay `.requested` even after an earlier review;
    /// everyone else shows their latest review, opinionated ones first. The
    /// author's own comments are not a review of their pull request.
    static func reviewers(_ node: PullRequestNode, authorLogin: String?) -> [PullRequestDetail.Reviewer] {
        var result: [PullRequestDetail.Reviewer] = []
        var seen: Set<String> = []
        func add(_ reviewer: PullRequestDetail.Reviewer) {
            guard !seen.contains(reviewer.id) else { return }
            seen.insert(reviewer.id)
            result.append(reviewer)
        }
        for request in node.reviewRequests?.present ?? [] {
            guard let requested = request.requestedReviewer else { continue }
            if requested.__typename == "Team", let slug = requested.slug {
                add(.init(identity: .team(slug: slug, name: requested.name ?? slug), status: .requested))
            } else if let actor = ActorNode(__typename: requested.__typename, login: requested.login, avatarUrl: requested.avatarUrl, name: requested.name).actor {
                add(.init(identity: .user(actor), status: .requested))
            }
        }
        let reviews = (node.latestOpinionatedReviews?.present ?? []) + (node.latestReviews?.present ?? [])
        for review in reviews {
            guard let actor = review.author?.actor, actor.login != authorLogin,
                  let status = reviewerStatus(review.state) else { continue }
            add(.init(identity: .user(actor), status: status))
        }
        return result
    }

    static func reviewerStatus(_ state: String?) -> PullRequestDetail.Reviewer.Status? {
        switch state {
        case "APPROVED": .approved
        case "CHANGES_REQUESTED": .changesRequested
        case "COMMENTED": .commented
        case "DISMISSED": .dismissed
        default: nil
        }
    }

    static func mergeStateStatus(_ raw: String?) -> PullRequestDetail.MergeStateStatus {
        switch raw {
        case "CLEAN", "HAS_HOOKS": .clean
        case "BLOCKED": .blocked
        case "BEHIND": .behind
        case "DIRTY": .dirty
        case "UNSTABLE": .unstable
        case "DRAFT": .draft
        default: .unknown
        }
    }

    /// Oldest first, with consecutive commits grouped. A pending review shows
    /// only to its author, and an empty `COMMENTED` review that started no
    /// thread is hidden: replying to a thread from the diff wraps the reply
    /// in one, and GitHub's own page hides it the same way.
    static func timeline(_ nodes: [TimelineNode], threadIDsByReview: [String: [String]]) -> [PullRequestDetail.TimelineItem] {
        var items: [PullRequestDetail.TimelineItem] = []
        var commits: [PullRequestDetail.Commit] = []
        func flushCommits() {
            if !commits.isEmpty { items.append(.commits(commits)) }
            commits = []
        }
        for node in nodes {
            if node.__typename == "PullRequestCommit" {
                if let commit = node.commit { commits.append(self.commit(commit)) }
                continue
            }
            guard let item = item(node, threadIDsByReview: threadIDsByReview) else { continue }
            flushCommits()
            items.append(item)
        }
        flushCommits()
        return items
    }

    private static func commit(_ node: CommitNode) -> PullRequestDetail.Commit {
        let author: PullRequestDetail.Actor? = node.author?.user?.actor
            ?? node.author?.name.map { PullRequestDetail.Actor(login: $0, name: $0) }
        return PullRequestDetail.Commit(
            oid: node.oid,
            abbreviatedOid: node.abbreviatedOid ?? String(node.oid.prefix(7)),
            messageHeadline: node.messageHeadline ?? "",
            author: author,
            date: GitHubDate.parse(node.committedDate) ?? .distantPast,
            checkRollup: rollup(node.statusCheckRollup?.state)
        )
    }

    static func rollup(_ state: String?) -> CheckRollup? {
        switch state {
        case "SUCCESS": .success
        case "FAILURE", "ERROR": .failure
        case "PENDING", "EXPECTED": .pending
        default: nil
        }
    }

    private static func item(_ node: TimelineNode, threadIDsByReview: [String: [String]]) -> PullRequestDetail.TimelineItem? {
        guard let id = node.id else { return nil }
        let date = GitHubDate.parse(node.createdAt) ?? .distantPast
        switch node.__typename {
        case "IssueComment":
            return .comment(PullRequestDetail.Comment(
                id: id,
                databaseID: node.databaseId,
                author: node.author?.actor,
                body: node.body ?? "",
                createdAt: date,
                url: node.url.flatMap(URL.init(string:)),
                isMinimized: node.isMinimized ?? false,
                viewerDidAuthor: node.viewerDidAuthor ?? false
            ))
        case "PullRequestReview":
            return review(node, id: id, threadIDs: threadIDsByReview[id] ?? []).map(PullRequestDetail.TimelineItem.review)
        default:
            return event(node, id: id, date: date).map(PullRequestDetail.TimelineItem.event)
        }
    }

    private static func review(_ node: TimelineNode, id: String, threadIDs: [String]) -> PullRequestDetail.Review? {
        let state: PullRequestDetail.Review.State
        switch node.state {
        case "APPROVED": state = .approved
        case "CHANGES_REQUESTED": state = .changesRequested
        case "DISMISSED": state = .dismissed
        case "PENDING":
            guard node.viewerDidAuthor == true else { return nil }
            state = .pending
        default: state = .commented
        }
        let body = node.body ?? ""
        if state == .commented, threadIDs.isEmpty, body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        return PullRequestDetail.Review(
            id: id,
            author: node.author?.actor,
            state: state,
            body: body,
            submittedAt: state == .pending ? nil : GitHubDate.parse(node.submittedAt ?? node.createdAt),
            threadIDs: threadIDs
        )
    }

    private static func event(_ node: TimelineNode, id: String, date: Date) -> PullRequestDetail.Event? {
        let kind: PullRequestDetail.Event.Kind
        switch node.__typename {
        case "LabeledEvent":
            guard let label = node.label?.label else { return nil }
            kind = .labeled(label)
        case "UnlabeledEvent":
            guard let label = node.label?.label else { return nil }
            kind = .unlabeled(label)
        case "ReviewRequestedEvent": kind = .reviewRequested(reviewerName(node.requestedReviewer))
        case "ReviewRequestRemovedEvent": kind = .reviewRequestRemoved(reviewerName(node.requestedReviewer))
        case "AssignedEvent": kind = .assigned(node.assignee?.login ?? ghost)
        case "UnassignedEvent": kind = .unassigned(node.assignee?.login ?? ghost)
        case "RenamedTitleEvent": kind = .renamed(from: node.previousTitle ?? "", to: node.currentTitle ?? "")
        case "HeadRefForcePushedEvent":
            kind = .forcePushed(before: node.beforeCommit?.abbreviatedOid ?? "", after: node.afterCommit?.abbreviatedOid ?? "")
        case "BaseRefChangedEvent": kind = .baseChanged(from: node.previousRefName ?? "", to: node.currentRefName ?? "")
        case "MergedEvent": kind = .merged(into: node.mergeRefName ?? "")
        case "ClosedEvent": kind = .closed
        case "ReopenedEvent": kind = .reopened
        case "ReadyForReviewEvent": kind = .readyForReview
        case "ConvertToDraftEvent": kind = .convertedToDraft
        default: kind = .other(node.__typename)
        }
        return PullRequestDetail.Event(id: id, actor: node.actor?.actor, date: date, kind: kind)
    }

    /// GitHub's name for a deleted account.
    private static let ghost = "ghost"

    private static func reviewerName(_ node: RequestedReviewerNode?) -> String {
        node?.login ?? node?.name ?? ghost
    }
}
