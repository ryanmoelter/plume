import Foundation
import Observation

/// Everything a review tab shows about one pull request, in forge-neutral
/// terms. The forge client decodes into this; the UI reads only this.
nonisolated struct PullRequestDetail: Hashable, Sendable, Identifiable {
    let reference: PullRequestReference
    /// The forge's node id, which every mutation names.
    let id: String
    var title: String
    /// Markdown.
    var body: String
    let url: URL
    var state: PullRequestState
    var isDraft: Bool
    var author: Actor?
    let createdAt: Date
    var updatedAt: Date

    var baseRefName: String
    var headRefName: String
    var baseRefOid: String
    var headRefOid: String
    /// Nil when the head repository is gone, as after a fork is deleted.
    var headRepositoryOwner: String?
    var isCrossRepository: Bool

    var additions: Int
    var deletions: Int
    var changedFiles: Int

    var labels: [Label]
    var assignees: [Actor]
    var reviewers: [Reviewer]
    var reviewDecision: ReviewDecision
    var checks: [CheckContext]
    var mergeability: Mergeability
    var mergeStateStatus: MergeStateStatus
    /// The methods the repository allows, in the forge's preferred order.
    var allowedMergeMethods: [MergeMethod]
    var viewer: ViewerPermissions

    /// Oldest first.
    var timeline: [TimelineItem]
    var threads: [ReviewThread]
    /// GitHub holds older items than `timeline` or `threads` carry.
    var isTimelineTruncated = false
    var areThreadsTruncated = false

    var checkRollup: CheckRollup { CheckRollup.folding(checks) }

    func thread(id: String) -> ReviewThread? {
        threads.first { $0.id == id }
    }

    func threads(in path: String) -> [ReviewThread] {
        threads.filter { $0.path == path }
    }
}

// MARK: - People and labels

nonisolated extension PullRequestDetail {
    struct Actor: Hashable, Sendable, Identifiable {
        let login: String
        var name: String?
        var avatarURL: URL?
        var isBot: Bool

        var id: String { login }

        init(login: String, name: String? = nil, avatarURL: URL? = nil, isBot: Bool = false) {
            self.login = login
            self.name = name
            self.avatarURL = avatarURL
            self.isBot = isBot
        }
    }

    struct Label: Hashable, Sendable, Identifiable {
        let id: String
        var name: String
        /// Six hex digits, no `#`.
        var colorHex: String
        var description: String?

        init(id: String, name: String, colorHex: String, description: String? = nil) {
            self.id = id
            self.name = name
            self.colorHex = colorHex
            self.description = description
        }
    }

    /// Someone asked to review, or who reviewed without being asked.
    struct Reviewer: Hashable, Sendable, Identifiable {
        enum Identity: Hashable, Sendable {
            case user(Actor)
            case team(slug: String, name: String)
        }

        enum Status: Hashable, Sendable {
            /// Asked, and not reviewed since.
            case requested
            case approved
            case changesRequested
            case commented
            case dismissed
        }

        var identity: Identity
        var status: Status

        var id: String {
            switch identity {
            case .user(let actor): "user:\(actor.login)"
            case .team(let slug, _): "team:\(slug)"
            }
        }

        var displayName: String {
            switch identity {
            case .user(let actor): actor.login
            case .team(_, let name): name
            }
        }
    }

    struct ViewerPermissions: Hashable, Sendable {
        let login: String
        var canUpdate: Bool
        var canMerge: Bool
        var canResolveThreads: Bool
        var canComment: Bool
        var canReview: Bool
        var canClose: Bool
        var canEditLabels: Bool
        var canEditReviewers: Bool
        var canEditAssignees: Bool

        init(
            login: String,
            canUpdate: Bool = false,
            canMerge: Bool = false,
            canResolveThreads: Bool = false,
            canComment: Bool = false,
            canReview: Bool = false,
            canClose: Bool = false,
            canEditLabels: Bool = false,
            canEditReviewers: Bool = false,
            canEditAssignees: Bool = false
        ) {
            self.login = login
            self.canUpdate = canUpdate
            self.canMerge = canMerge
            self.canResolveThreads = canResolveThreads
            self.canComment = canComment
            self.canReview = canReview
            self.canClose = canClose
            self.canEditLabels = canEditLabels
            self.canEditReviewers = canEditReviewers
            self.canEditAssignees = canEditAssignees
        }
    }
}

// MARK: - Merging

nonisolated extension PullRequestDetail {
    /// Whether the head merges into the base without a conflict. The forge
    /// computes this lazily, so a fresh pull request reads `.unknown` first.
    enum Mergeability: String, Hashable, Sendable {
        case mergeable
        case conflicting
        case unknown
    }

    /// What stands between the pull request and a merge.
    enum MergeStateStatus: String, Hashable, Sendable {
        case clean
        /// Required reviews or checks are missing.
        case blocked
        /// The head is behind the base, and the base requires it be current.
        case behind
        /// A conflict.
        case dirty
        /// Mergeable, with failing checks that are not required.
        case unstable
        case draft
        case unknown
    }
}

nonisolated enum MergeMethod: String, Hashable, Sendable, CaseIterable {
    case merge
    case squash
    case rebase
}

// MARK: - Review threads and comments

nonisolated extension PullRequestDetail {
    /// A conversation anchored on lines of one file.
    struct ReviewThread: Hashable, Sendable, Identifiable {
        let id: String
        let path: String
        var side: DiffSide
        /// The last line the thread covers in the current diff. Nil once the
        /// thread is outdated and its lines are gone.
        var line: Int?
        /// The first line of a multi-line thread; nil for a single line.
        var startLine: Int?
        /// `line` in the commit the thread was started on.
        var originalLine: Int?
        var isResolved: Bool
        var isOutdated: Bool
        var isCollapsed: Bool
        var viewerCanResolve: Bool
        var viewerCanReply: Bool
        /// Oldest first; never empty.
        var comments: [Comment]
        /// The first comment's diff hunk, ending at the commented line.
        var diffHunk: String?
        /// `startLine` in the commit the thread was started on.
        var originalStartLine: Int? = nil
        /// The commit the thread was started on, where `originalLine` counts.
        var originalCommitOid: String? = nil

        /// The lines the thread covers, or nil once outdated.
        var lines: ClosedRange<Int>? {
            guard let line else { return nil }
            return min(startLine ?? line, line)...line
        }
    }

    /// One comment, in a thread or on the conversation.
    struct Comment: Hashable, Sendable, Identifiable {
        let id: String
        /// The REST id, which a reply through the REST API needs.
        var databaseID: Int?
        var author: Actor?
        /// Markdown.
        var body: String
        let createdAt: Date
        var url: URL?
        var isMinimized: Bool
        var viewerDidAuthor: Bool
    }
}

// MARK: - Timeline

nonisolated extension PullRequestDetail {
    enum TimelineItem: Hashable, Sendable, Identifiable {
        case comment(Comment)
        case review(Review)
        /// Consecutive commits, grouped as GitHub's page groups them.
        case commits([Commit])
        case event(Event)

        var id: String {
            switch self {
            case .comment(let comment): comment.id
            case .review(let review): review.id
            case .commits(let commits): "commits:" + (commits.first?.oid ?? "")
            case .event(let event): event.id
            }
        }

        var date: Date {
            switch self {
            case .comment(let comment): comment.createdAt
            case .review(let review): review.submittedAt ?? .distantPast
            case .commits(let commits): commits.first?.date ?? .distantPast
            case .event(let event): event.date
            }
        }
    }

    struct Review: Hashable, Sendable, Identifiable {
        enum State: Hashable, Sendable {
            case approved
            case changesRequested
            case commented
            case dismissed
            /// The viewer's own unsubmitted review.
            case pending
        }

        let id: String
        var author: Actor?
        var state: State
        /// Markdown; empty for a review left only as line comments.
        var body: String
        /// Nil while pending.
        var submittedAt: Date?
        /// Threads this review started, looked up in `PullRequestDetail.threads`.
        var threadIDs: [String]
    }

    struct Commit: Hashable, Sendable, Identifiable {
        let oid: String
        var abbreviatedOid: String
        var messageHeadline: String
        var author: Actor?
        var date: Date
        var checkRollup: CheckRollup?

        var id: String { oid }
    }

    struct Event: Hashable, Sendable, Identifiable {
        enum Kind: Hashable, Sendable {
            case labeled(Label)
            case unlabeled(Label)
            /// A login or a team name.
            case reviewRequested(String)
            case reviewRequestRemoved(String)
            /// A login.
            case assigned(String)
            case unassigned(String)
            case renamed(from: String, to: String)
            /// Abbreviated oids.
            case forcePushed(before: String, after: String)
            /// A branch name.
            case merged(into: String)
            case closed
            case reopened
            case readyForReview
            case convertedToDraft
            case baseChanged(from: String, to: String)
            /// An event this model does not name, by the forge's type name.
            case other(String)
        }

        let id: String
        var actor: Actor?
        var date: Date
        var kind: Kind
    }
}

// MARK: - Writes

/// A review to submit, with its new line comments.
nonisolated struct PullRequestReviewSubmission: Hashable, Sendable {
    enum Event: Hashable, Sendable {
        case approve
        case requestChanges
        case comment
    }

    /// A new thread on a review's lines.
    struct DraftThread: Hashable, Sendable {
        var path: String
        var side: DiffSide
        /// The last line covered.
        var line: Int
        /// The first line, for a multi-line thread.
        var startLine: Int?
        var body: String

        init(path: String, side: DiffSide, line: Int, startLine: Int? = nil, body: String) {
            self.path = path
            self.side = side
            self.line = line
            self.startLine = startLine
            self.body = body
        }
    }

    var event: Event
    var body: String
    var comments: [DraftThread]
    /// The head the drafts were written against. Nil uses the head loaded
    /// when the review is sent.
    var commitOID: String?

    init(event: Event, body: String = "", comments: [DraftThread] = [], commitOID: String? = nil) {
        self.event = event
        self.body = body
        self.comments = comments
        self.commitOID = commitOID
    }
}

nonisolated enum PullRequestDetailState: Hashable, Sendable {
    case loading
    case loaded(PullRequestDetail)
    case failed(String)
}

/// One pull request, loaded and kept current, and the writes a review tab
/// makes to it. Every write throws on failure and also records it in
/// `lastError`; on success it updates `detail` before returning.
@MainActor
protocol PullRequestReviewing: AnyObject, Observable {
    var reference: PullRequestReference { get }
    var state: PullRequestDetailState { get }
    /// The last loaded detail, kept while a refresh runs or after one fails.
    var detail: PullRequestDetail? { get }
    var isRefreshing: Bool { get }
    /// The last failed write, for a banner.
    var lastError: String? { get }

    func refresh() async
    /// Polling runs while any caller holds it active; calls must pair.
    func setActive(_ active: Bool)
    func submitReview(_ submission: PullRequestReviewSubmission) async throws
    func reply(toThread id: String, body: String) async throws
    func setResolved(_ resolved: Bool, thread id: String) async throws
    /// A comment on the conversation, not on a line.
    func addComment(_ body: String) async throws
    func setLabels(_ labels: [PullRequestDetail.Label]) async throws
    func setReviewers(logins: [String]) async throws
    func setAssignees(logins: [String]) async throws
    func merge(method: MergeMethod) async throws
    func close() async throws
    func reopen() async throws
    func repositoryLabels() async throws -> [PullRequestDetail.Label]
    func assignableUsers(matching query: String) async throws -> [PullRequestDetail.Actor]
}
