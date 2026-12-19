import Foundation
import Observation

/// Unsent text and thread expansion for one pull request, in memory for the
/// app's lifetime. The views that show them are torn down on a scroll, a
/// mode switch or a tab switch, so their own state would lose a half-typed
/// reply.
@MainActor
@Observable
final class PullRequestDrafts {
    var comment = ""
    private(set) var replies: [String: String] = [:]
    private(set) var expanded: [String: Bool] = [:]

    func reply(toThread id: String) -> String { replies[id] ?? "" }

    func setReply(_ text: String, toThread id: String) {
        replies[id] = text.isEmpty ? nil : text
    }

    /// Nil until the user expands or collapses the thread.
    func isExpanded(_ id: String) -> Bool? { expanded[id] }

    func setExpanded(_ value: Bool, thread id: String) {
        expanded[id] = value
    }

    private static var all: [PullRequestReference: PullRequestDrafts] = [:]

    static func forPullRequest(_ reference: PullRequestReference) -> PullRequestDrafts {
        if let drafts = all[reference] { return drafts }
        let drafts = PullRequestDrafts()
        all[reference] = drafts
        return drafts
    }
}
