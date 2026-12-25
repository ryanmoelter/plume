import Foundation

/// A checkout's pull request and stack as the stores hold them, for every
/// view that pairs them with Linear issues: the info pane and the sidebar.
extension InfoPaneFacts {
    static func branchPullRequest(directory: String?) -> PullRequestFacts? {
        pullRequest(
            state: PullRequestStore.shared.state(for: directory),
            forge: PullRequestStore.shared.forge(for: directory),
            ignoredChecks: PullRequestStore.shared.ignoredPendingChecks(for: directory),
            headBranch: PullRequestStore.shared.pullRequestSource(for: directory)?.branch
        ) {
            PullRequestStore.shared.checkRollup(for: directory, of: $0)
        }
    }

    static func stack(
        directory: String?,
        branch: PullRequestFacts?,
        showsPullRequests: Bool
    ) -> StackFacts? {
        var stack = stack(
            snapshot: StackStore.shared.snapshot(for: directory),
            pullRequests: showsPullRequests ? StackStore.shared.pullRequests(for: directory) : nil,
            currentPullRequest: branch.flatMap { if case .pullRequest(let pull) = $0.state { pull } else { nil } },
            currentPullRequestSource: PullRequestStore.shared.pullRequestSource(for: directory),
            repository: StackStore.shared.lookupIdentity(for: directory),
            commonDirectory: StackStore.shared.commonDirectory(for: directory),
            pullRequestsFailed: showsPullRequests && StackStore.shared.pullRequestLookupFailed(for: directory),
            forge: StackStore.shared.forge(for: directory)
        )
        stack?.ignoredChecks = PullRequestStore.shared.ignoredPendingChecks(for: directory)
        return stack
    }
}
