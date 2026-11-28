import Foundation

/// What the Files view derives from a pull request and its drafts.
nonisolated enum PullRequestFilesLogic {
    /// The threads the diff shows inline. Outdated threads have no line in
    /// the current diff, so they stay in the Overview.
    static func inlineThreads(
        _ threads: [PullRequestDetail.ReviewThread],
        hidingResolved: Bool
    ) -> [ReviewInlineThread] {
        threads.compactMap { thread in
            guard !thread.isOutdated, let line = thread.line, !(hidingResolved && thread.isResolved) else { return nil }
            let start = thread.startLine.flatMap { $0 == line ? nil : $0 }
            return ReviewInlineThread(id: thread.id, path: thread.path, side: thread.side, line: line, startLine: start)
        }
    }

    static func draftThreads(_ comments: [ReviewComment]) -> [PullRequestReviewSubmission.DraftThread] {
        comments.compactMap { comment in
            let body = comment.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return nil }
            let range = comment.lines
            return PullRequestReviewSubmission.DraftThread(
                path: comment.path,
                side: comment.side,
                line: range.upperBound,
                startLine: range.count > 1 ? range.lowerBound : nil,
                body: body
            )
        }
    }

    /// Why the drafts can't go with a review of `shownHeadOid`, or nil when
    /// they can. A draft counts lines in the head it was written against, so
    /// one on any other head would land on the wrong code.
    static func draftBlocker(_ drafts: [ReviewComment], shownHeadOid: String?) -> String? {
        let comments = drafts.filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let stale = comments.count(where: \.isStale)
        if stale > 0 {
            return stale == 1
                ? "1 comment needs a new place — the code changed. Delete it or copy its text first."
                : "\(stale) comments need a new place — the code changed. Delete them or copy their text first."
        }
        if comments.contains(where: { $0.headOid != shownHeadOid }) {
            return "Some comments are still being placed on the new commits."
        }
        return nil
    }

    static func resolvedCount(_ threads: [PullRequestDetail.ReviewThread]) -> Int {
        threads.count { !$0.isOutdated && $0.line != nil && $0.isResolved }
    }
}

/// The Submit review form's choice and the rules on it.
nonisolated enum PullRequestReviewEvent: String, CaseIterable, Hashable, Sendable {
    case comment
    case approve
    case requestChanges = "request-changes"

    var title: String {
        switch self {
        case .comment: "Comment"
        case .approve: "Approve"
        case .requestChanges: "Request changes"
        }
    }

    var help: String {
        switch self {
        case .comment: "Submit general feedback without explicit approval."
        case .approve: "Give your approval to merge these changes."
        case .requestChanges: "Submit feedback that must be addressed before merging."
        }
    }

    var submissionEvent: PullRequestReviewSubmission.Event {
        switch self {
        case .comment: .comment
        case .approve: .approve
        case .requestChanges: .requestChanges
        }
    }

    /// Why this choice can't be picked at all, or nil when it can.
    func unavailableReason(canReview: Bool, isAuthor: Bool) -> String? {
        guard self != .comment, !canReview else { return nil }
        return isAuthor
            ? "You can't \(self == .approve ? "approve" : "request changes on") your own pull request."
            : "You don't have permission to \(self == .approve ? "approve" : "request changes")."
    }

    /// Why the form can't submit with this choice, or nil when it can.
    func submitBlocker(body: String, draftCount: Int, canReview: Bool, isAuthor: Bool) -> String? {
        if let reason = unavailableReason(canReview: canReview, isAuthor: isAuthor) { return reason }
        let hasBody = !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch self {
        case .approve:
            return nil
        case .comment:
            return hasBody || draftCount > 0 ? nil : "Write a summary or add a comment to the diff first."
        case .requestChanges:
            return hasBody || draftCount > 0 ? nil : "Say what to change: write a summary or add a comment to the diff."
        }
    }
}
