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
}
