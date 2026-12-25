import Foundation

/// The glyph a reference chip leads with, before any color scheme is known.
nonisolated struct ReferenceChipIcon: Hashable, Sendable {
    enum Tint: Hashable, Sendable {
        case neutral
        /// The chip's own text color, for an icon that names a kind rather
        /// than a state.
        case link
        case success
        case danger
        case merged
        /// A `#rrggbb` workflow state color, as Linear reports it.
        case linear(colorHex: String)
    }

    let glyph: StatusGlyph
    let tint: Tint

    init(glyph: StatusGlyph, tint: Tint) {
        self.glyph = glyph
        self.tint = tint
    }

    init(symbol: String, tint: Tint) {
        self.init(glyph: .symbol(symbol), tint: tint)
    }

    static func linear(_ stateType: LinearStateType, progress: LinearStartedProgress, colorHex: String) -> ReferenceChipIcon {
        ReferenceChipIcon(glyph: LinearIssueGlyph.glyph(for: stateType, progress: progress), tint: .linear(colorHex: colorHex))
    }

    static func linear(_ issue: LinearIssue) -> ReferenceChipIcon {
        .linear(issue.stateType, progress: issue.startedProgress, colorHex: issue.stateColor)
    }

    /// The pull request chip's own state mark: merged, closed, draft, review
    /// decision or open, in the Info Pane's single-icon priority
    /// (`PullRequestRowContent.leadingWithoutChecks`) minus its merge-conflict
    /// step — nothing on this path carries that signal.
    static func pullRequest(
        number: Int,
        state: PullRequestState,
        isDraft: Bool,
        reviewDecision: ReviewDecision = .none,
        hasReviewers: Bool = false
    ) -> ReferenceChipIcon {
        let glyph = PullRequestChipContent.finishedGlyph(state)
            ?? (isDraft ? PullRequestChipContent.draft : nil)
            ?? PullRequestChipContent.reviewGlyph(reviewDecision, hasReviewers: hasReviewers)
            ?? PullRequestChipContent.open
        guard let symbol = glyph.symbol else { return ReferenceChipIcon(symbol: "arrow.triangle.pull", tint: .neutral) }
        let tint: Tint = switch glyph.tint {
        case .success: .success
        case .danger: .danger
        case .merged: .merged
        case .attention, .conflict, .neutral: .neutral
        }
        return ReferenceChipIcon(symbol: symbol, tint: tint)
    }

    static func file(isDirectory: Bool) -> ReferenceChipIcon {
        ReferenceChipIcon(symbol: isDirectory ? "folder" : "doc", tint: .link)
    }

    static let artifact = ReferenceChipIcon(symbol: ArtifactSymbol.filled, tint: .link)

    /// Before anything has vouched for the target. An artifact needs no
    /// lookup, so this is its icon for good.
    static func placeholder(for target: ReferenceTarget) -> ReferenceChipIcon {
        switch target {
        case .linear: unresolvedIssue
        case .pullRequest: unresolvedPullRequest
        case .artifact: .artifact
        case .file: .file(isDirectory: false)
        }
    }

    static func placeholder(for kind: MentionReference.Kind) -> ReferenceChipIcon {
        switch kind {
        case .linear: unresolvedIssue
        case .pullRequest, .mergeRequest: unresolvedPullRequest
        case .file(_, let isDirectory): .file(isDirectory: isDirectory)
        }
    }

    private static let unresolvedIssue = ReferenceChipIcon(symbol: "circle.dashed", tint: .neutral)
    private static let unresolvedPullRequest = ReferenceChipIcon(symbol: "arrow.triangle.pull", tint: .neutral)
}

nonisolated extension ResolvedMention.State {
    nonisolated func chipIcon(number: Int?) -> ReferenceChipIcon {
        switch self {
        case let .linear(stateType, progress, colorHex): .linear(stateType, progress: progress, colorHex: colorHex)
        case let .pullRequest(state, isDraft, reviewDecision, hasReviewers):
            .pullRequest(number: number ?? 0, state: state, isDraft: isDraft, reviewDecision: reviewDecision, hasReviewers: hasReviewers)
        case let .file(isDirectory): .file(isDirectory: isDirectory)
        }
    }
}
