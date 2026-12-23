import Foundation

/// Decides which Linear issues a pull request is for. Neither Linear nor the
/// forge tells Plume, so the answer comes from the identifiers in the pull
/// request's branch name and title.
nonisolated enum LinearPullRequestMatcher {
    /// The issues of `identifiers` a pull request names, best match first:
    /// the branch's in order, then any only the title names.
    ///
    /// `identifiers` are the issues already in view, so a token that merely
    /// looks like an identifier, such as `UTF-8`, matches nothing.
    static func issues(branch: String?, title: String?, among identifiers: Set<String>) -> [String] {
        guard !identifiers.isEmpty else { return [] }
        var found: [String] = []
        for text in [branch, title].compactMap(\.self) {
            for identifier in LinearIdentifier.candidates(inBranch: text)
            where identifiers.contains(identifier) && !found.contains(identifier) {
                found.append(identifier)
            }
        }
        return found
    }

    /// What a shown pull request says about itself.
    struct Request: Equatable {
        var branch: String?
        var title: String?
        /// Only mentioned in the conversation, so its issues are too.
        var isMentioned = false
    }

    /// `links` plus every issue `requests` name, so no pull request shows
    /// without its issue. This overrides an unlinked issue.
    ///
    /// `.pullRequest` keeps an issue pinned, so a mentioned request adds it
    /// only to an issue it leaves mentioned: it never stops a working issue
    /// from being unpinned.
    static func adding(
        _ requests: [Request],
        to links: [LinkedLinearIssue],
        teamKeys: Set<String>
    ) -> [LinkedLinearIssue] {
        var links = links
        for request in requests {
            let named = [request.branch, request.title].compactMap(\.self)
                .flatMap { LinearIdentifier.filter(LinearIdentifier.candidates(inBranch: $0), teamKeys: teamKeys) }
            for identifier in named {
                let role: LinearLinkRole = request.isMentioned ? .mentioned : .working
                if let index = links.firstIndex(where: { $0.identifier == identifier }) {
                    let link = links[index]
                    let merged = min(link.role, role)
                    links[index] = LinkedLinearIssue(
                        identifier: identifier,
                        role: merged,
                        sources: request.isMentioned && merged == .working ? link.sources : link.sources.union([.pullRequest]),
                        subagents: link.subagents,
                        touchedByMainAgent: link.touchedByMainAgent,
                        createdByAgent: link.createdByAgent
                    )
                } else {
                    links.append(LinkedLinearIssue(
                        identifier: identifier, role: role, sources: [.pullRequest], subagents: [], touchedByMainAgent: false
                    ))
                }
            }
        }
        return links
    }
}
