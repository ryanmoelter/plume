import Foundation

/// What a reference chip knows of its target beyond its title and icon.
nonisolated enum ReferenceChipDetail: Equatable, Sendable {
    case linear(LinearIssue)
    case pullRequest(PullRequestLinkSource.Entry)
}

/// The text a reference chip's tooltip shows: the full title, then the facts
/// the chip has no room for. A title equal to `shownTitle`, which the chip
/// already draws whole, is left out; a title the store has since changed
/// still shows.
nonisolated enum ReferenceChipTooltip {
    static func text(
        for target: ReferenceTarget,
        detail: ReferenceChipDetail?,
        title: String?,
        directory: String?,
        url: URL? = nil,
        shownTitle: String? = nil
    ) -> String {
        let title = unlessShown(title, shownTitle)
        switch (target, detail) {
        case (.linear, .linear(let issue)):
            return linear(issue, shownTitle: shownTitle)
        case (.linear(let identifier), _):
            return lines([title, identifier])
        case (.pullRequest(let owner, let repo, _, let host), .pullRequest(let entry)):
            return pullRequest(entry, owner: owner, repo: repo, host: host, shownTitle: shownTitle)
        case (.pullRequest(let owner, let repo, let number, let host), _):
            return lines([title, "\(owner)/\(repo) \(host == "github.com" ? "#" : "!")\(number)"])
        case (.artifact, _):
            return lines([title, url?.absoluteString])
        case (.file(let path), _):
            return (path as NSString).standardizingPath
        }
    }

    static func linear(_ issue: LinearIssue, shownTitle: String? = nil) -> String {
        let facts = [
            issue.identifier,
            issue.stateName,
            issue.assigneeName.flatMap { $0.isEmpty ? nil : $0 } ?? "Unassigned",
            issue.dueDate.flatMap(formattedDueDate).map { "Due \($0)" },
        ]
        return lines([unlessShown(issue.title, shownTitle), joined(facts)])
    }

    static func pullRequest(
        _ entry: PullRequestLinkSource.Entry,
        owner: String,
        repo: String,
        host: String = "github.com",
        shownTitle: String? = nil
    ) -> String {
        let facts = [
            "\(owner)/\(repo) \(host == "github.com" ? "#" : "!")\(entry.number)",
            stateLabel(entry.state, isDraft: entry.isDraft),
            entry.author.map { "by \($0)" },
            reviewLabel(entry.reviewDecision, state: entry.state),
        ]
        return lines([unlessShown(entry.title, shownTitle), joined(facts)])
    }

    private static func unlessShown(_ title: String?, _ shownTitle: String?) -> String? {
        guard let title, let shownTitle, ReferenceChipText.collapsedTitle(title) == shownTitle else { return title }
        return nil
    }

    static func stateLabel(_ state: PullRequestState, isDraft: Bool) -> String {
        switch state {
        case .open: isDraft ? "Draft" : "Open"
        case .merged: "Merged"
        case .closed: "Closed"
        }
    }

    /// A merged or closed pull request's review no longer matters.
    static func reviewLabel(_ decision: ReviewDecision, state: PullRequestState) -> String? {
        guard state == .open else { return nil }
        switch decision {
        case .approved: return "Approved"
        case .changesRequested: return "Changes requested"
        case .none: return nil
        }
    }

    /// Linear's due date is a calendar day with no time zone, so it is read
    /// and written in UTC to stay on that day.
    static func formattedDueDate(_ day: String) -> String? {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(identifier: "UTC")
        parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: day) else { return nil }
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.timeZone = TimeZone(identifier: "UTC")!
        return date.formatted(style)
    }

    private static func joined(_ facts: [String?]) -> String {
        facts.compactMap { $0 }.joined(separator: " · ")
    }

    private static func lines(_ lines: [String?]) -> String {
        lines.compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "\n")
    }
}
