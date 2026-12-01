import Foundation

/// What a `.review` tab shows, persisted in `TaskTab.reviewTargetRaw`.
nonisolated enum ReviewTarget: Hashable, Sendable {
    /// The task folder's own changes.
    case local
    case pullRequest(PullRequestReference)

    private static let gitHubPrefix = "github:"

    /// Nil, empty or unreadable reads as `.local`, so a damaged value still
    /// opens a usable tab.
    init(rawValue: String?) {
        guard let rawValue, rawValue.hasPrefix(Self.gitHubPrefix),
              let reference = PullRequestReference(parsing: String(rawValue.dropFirst(Self.gitHubPrefix.count))),
              reference.number > 0
        else {
            self = .local
            return
        }
        self = .pullRequest(reference)
    }

    /// Nil for `.local`; `github:owner/repo#123` for a pull request.
    var rawValue: String? {
        switch self {
        case .local: nil
        case .pullRequest(let reference): Self.gitHubPrefix + reference.shorthand
        }
    }

    var pullRequest: PullRequestReference? {
        if case .pullRequest(let reference) = self { return reference }
        return nil
    }
}
