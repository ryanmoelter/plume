import Foundation

/// What a reference chip knows of its target beyond its title and icon.
nonisolated enum ReferenceChipDetail: Equatable, Sendable {
    case linear(LinearIssue)
    case pullRequest(PullRequestLinkSource.Entry)
}

/// The text a reference chip's tooltip shows: the full title, then the facts
/// the chip has no room for. `includesTitle` false leaves the title out, for
/// a chip that already shows it whole.
nonisolated enum ReferenceChipTooltip {
    static func text(
        for target: ReferenceTarget,
        detail: ReferenceChipDetail?,
        title: String?,
        directory: String?,
        url: URL? = nil,
        includesTitle: Bool = true
    ) -> String {
        let title = includesTitle ? title : nil
        switch (target, detail) {
        case (.linear, .linear(let issue)):
            return linear(issue, includesTitle: includesTitle)
        case (.linear(let identifier), _):
            return lines([title, identifier])
        case (.pullRequest(let owner, let repo, _, let host), .pullRequest(let entry)):
            return pullRequest(entry, owner: owner, repo: repo, host: host, includesTitle: includesTitle)
        case (.pullRequest(let owner, let repo, let number, let host), _):
            return lines([title, "\(owner)/\(repo) \(host == "github.com" ? "#" : "!")\(number)"])
        case (.artifact, _):
            return lines([title, url?.absoluteString])
        case (.file(let path), _):
            return (path as NSString).standardizingPath
        }
    }

    static func linear(_ issue: LinearIssue, includesTitle: Bool = true) -> String {
        let facts = [
            issue.identifier,
            issue.stateName,
            issue.assigneeName.flatMap { $0.isEmpty ? nil : $0 } ?? "Unassigned",
            issue.dueDate.flatMap(formattedDueDate).map { "Due \($0)" },
        ]
        return lines([includesTitle ? issue.title : nil, joined(facts)])
    }

    static func pullRequest(
        _ entry: PullRequestLinkSource.Entry,
        owner: String,
        repo: String,
        host: String = "github.com",
        includesTitle: Bool = true
    ) -> String {
        let facts = [
            "\(owner)/\(repo) \(host == "github.com" ? "#" : "!")\(entry.number)",
            stateLabel(entry.state, isDraft: entry.isDraft),
            entry.author.map { "by \($0)" },
            reviewLabel(entry.reviewDecision, state: entry.state),
        ]
        return lines([includesTitle ? entry.title : nil, joined(facts)])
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
