import Foundation

/// The tab's Linear issues and pull requests as one list, each pull request
/// under the issue it names.
///
/// A pull request the user or the branch put here nests only under a working
/// issue, so it never disappears into the folded Mentioned group. A mentioned
/// one may nest under any issue. An issue with a branch in the stack shows
/// inside the stack, heading its branches there.
struct InfoPaneLinkedWork: Equatable {
    struct Issue: Equatable, Identifiable {
        let issue: InfoPaneFacts.LinearIssueFacts
        var pullRequests: [InfoPanePullRequestItem] = []
        /// Number labels of pull requests that name this issue but show
        /// under another issue they also name.
        var otherRequests: [String] = []
        /// The forge of its first pull request, wherever that one shows.
        var forge: ForgeKind?

        var id: String { issue.id }

        /// Which issues keep their place when the cap folds the rest: lowest
        /// first, and `alwaysShown` whatever the limit.
        fileprivate var capRank: Int {
            if issue.sources.contains(.branch) || pullRequests.contains(where: { $0.role != .mentioned }) { return Self.alwaysShown }
            return issue.sources.isDisjoint(with: [.manual, .promoted]) ? 2 : 1
        }

        fileprivate static let alwaysShown = 0
    }

    enum Row: Equatable, Identifiable {
        case issue(Issue, isLingering: Bool, isExpanded: Bool)
        /// A collapsed issue's pull requests.
        case chips(Issue)
        /// `issueID` is the expanded issue it sits under, if any, and `isLast`
        /// whether it is that issue's last.
        case pullRequest(InfoPanePullRequestItem, issueID: String?, isLast: Bool = false)
        case capToggle(LinearIssueCap.Layout)

        var id: String {
            switch self {
            case .issue(let issue, _, _): "issue:\(issue.id)"
            case .chips(let issue): "chips:\(issue.id)"
            case .pullRequest(let item, _, _): "request:\(item.id)"
            case .capToggle: "cap"
            }
        }
    }

    /// Working issues with no branch in the stack.
    private(set) var working: [Issue]
    /// Working issues the stack's branches are for, by identifier. Each
    /// one's `pullRequests` are those outside the stack.
    private(set) var stackIssues: [String: Issue] = [:]
    /// The issue each of the stack's branches is for.
    private(set) var stackIssueIDs: [String: String] = [:]
    /// Mentioned issues not yet settled, still among the working ones.
    private(set) var lingering: [Issue]
    private(set) var mentionedIssues: [Issue]
    /// The branch's own and pinned pull requests that match no working issue.
    private(set) var pullRequests: [InfoPanePullRequestItem] = []
    private(set) var mentionedPullRequests: [InfoPanePullRequestItem] = []
    private(set) var stack: InfoPaneFacts.StackFacts?
    /// The branch's own, whose checks the stack draws under its current row.
    private(set) var branchItem: InfoPanePullRequestItem?
    /// Pins the stack shows, so they take no row of their own.
    private(set) var stackPins: [PullRequestReference] = []
    /// The forge the section's icon names.
    private(set) var forge: ForgeKind?
    /// Units of work the tab owns or the user added: an issue counts once
    /// with its pull requests. Nil rather than zero, so nothing draws.
    private(set) var headerCount: Int?

    init(
        linear: InfoPaneFacts.LinearFacts,
        items: [InfoPanePullRequestItem],
        stack: InfoPaneFacts.StackFacts? = nil,
        branchForge: ForgeKind? = nil
    ) {
        self.stack = stack
        forge = stack?.forge ?? items.lazy.compactMap(\.forge).first ?? branchForge
        let groups = InfoPanePullRequestGroups(items, stack: stack)
        branchItem = groups.branch
        working = linear.main.filter { $0.role == .working }.map { Issue(issue: $0) }
        lingering = linear.main.filter { $0.role != .working }.map { Issue(issue: $0) }
        mentionedIssues = linear.mentioned.map { Issue(issue: $0) }

        let workingIDs = Set(working.map(\.id))
        let stackURLs = stack?.pullRequestURLs ?? []
        for item in groups.edited + groups.pinned {
            if let reference = item.reference, stackURLs.contains(where: { reference.matches(url: $0) }) {
                stackPins.append(reference)
                continue
            }
            if nest(item, among: workingIDs, in: \.working) { continue }
            pullRequests.append(item)
        }
        let lingeringIDs = Set(lingering.map(\.id))
        let mentionedIDs = Set(mentionedIssues.map(\.id))
        for item in groups.mentioned
        where !nest(item, among: workingIDs, in: \.working)
            && !nest(item, among: lingeringIDs, in: \.lingering)
            && !nest(item, among: mentionedIDs, in: \.mentionedIssues) {
            mentionedPullRequests.append(item)
        }

        let unclaimed = claimStackBranches(among: workingIDs)
        let count = working.count + stackIssues.count + pullRequests.count + unclaimed
        headerCount = count > 0 ? count : nil
    }

    var isEmpty: Bool {
        working.isEmpty && lingering.isEmpty && mentionedIssues.isEmpty
            && pullRequests.isEmpty && mentionedPullRequests.isEmpty && stack == nil
    }

    /// The stack is all there is, so the section takes its name.
    var isOnlyStack: Bool {
        stack != nil && working.isEmpty && lingering.isEmpty && pullRequests.isEmpty && mentionedCount == 0
    }

    var mentionedCount: Int { mentionedIssues.count + mentionedPullRequests.count }

    /// Everything outside the stack. The cap never hides the branch's own issue
    /// or a pull request the user pinned, and folds issues the user pinned last.
    func rows(showsAll: Bool, expanded: Set<String>) -> [Row] {
        let ranked = working.enumerated().sorted { ($0.element.capRank, $0.offset) < ($1.element.capRank, $1.offset) }
        let hidden = Set(ranked.dropFirst(LinearIssueCap.limit).map(\.element).filter { $0.capRank != Issue.alwaysShown }.map(\.id))
        let shown = showsAll ? working : working.filter { !hidden.contains($0.id) }
        var rows = shown.flatMap { Self.rows(for: $0, expanded: expanded) }
        if !hidden.isEmpty { rows.append(.capToggle(LinearIssueCap.toggle(hiddenCount: hidden.count, visibleCount: shown.count, isExpanded: showsAll))) }
        rows += lingering.flatMap { Self.rows(for: $0, isLingering: true, expanded: expanded) }
        rows += pullRequests.map { .pullRequest($0, issueID: nil) }
        return rows
    }

    func mentionedRows(expanded: Set<String>) -> [Row] {
        mentionedIssues.flatMap { Self.rows(for: $0, expanded: expanded) }
            + mentionedPullRequests.map { .pullRequest($0, issueID: nil) }
    }

    /// Where each row sits, without what it says, so a status change alone
    /// moves nothing.
    var placement: [String] {
        func place(_ row: Row) -> String {
            if case .chips(let issue) = row { "\(row.id) \(issue.pullRequests.map(\.id))" } else { row.id }
        }
        return (isOnlyStack ? ["only stack"] : [])
            + (stack?.rows ?? []).map { "stack \($0.name) \(stackIssueIDs[$0.name] ?? "")" }
            + rows(showsAll: false, expanded: []).map(place)
            + mentionedRows(expanded: []).map { "mentioned \(place($0))" }
    }

    private static func rows(for issue: Issue, isLingering: Bool = false, expanded: Set<String>) -> [Row] {
        guard !issue.pullRequests.isEmpty else { return [.issue(issue, isLingering: isLingering, isExpanded: false)] }
        let isExpanded = expanded.contains(issue.id)
        return [.issue(issue, isLingering: isLingering, isExpanded: isExpanded)]
            + (isExpanded ? issue.pullRequests.map {
                .pullRequest($0, issueID: issue.id, isLast: $0.id == issue.pullRequests.last?.id)
            } : [.chips(issue)])
    }

    /// Nests `item` under the first issue it names and notes it on the rest.
    private mutating func nest(
        _ item: InfoPanePullRequestItem,
        among identifiers: Set<String>,
        in list: WritableKeyPath<InfoPaneLinkedWork, [Issue]>
    ) -> Bool {
        let named = LinearPullRequestMatcher.issues(branch: item.headBranch, title: item.summary?.title, among: identifiers)
        for (offset, identifier) in named.enumerated() {
            guard let index = self[keyPath: list].firstIndex(where: { $0.id == identifier }) else { continue }
            if offset == 0 {
                self[keyPath: list][index].pullRequests.append(item)
            } else {
                self[keyPath: list][index].otherRequests.append(item.numberLabel)
            }
            if self[keyPath: list][index].forge == nil { self[keyPath: list][index].forge = item.forge }
        }
        return !named.isEmpty
    }

    /// Moves each issue a stack branch names into the stack. Returns how many
    /// of the stack's pull requests name no working issue.
    private mutating func claimStackBranches(among workingIDs: Set<String>) -> Int {
        guard let stack else { return 0 }
        var unclaimed = 0
        var seen: Set<String> = []
        for row in stack.rows {
            let named = LinearPullRequestMatcher.issues(branch: row.name, title: row.pullRequest?.title, among: workingIDs)
            stackIssueIDs[row.name] = named.first
            guard let pullRequest = row.pullRequest, let url = pullRequest.url, seen.insert(url).inserted else { continue }
            if named.isEmpty { unclaimed += 1 }
            for index in working.indices where named.contains(working[index].id) {
                if working[index].id != named.first {
                    working[index].otherRequests.append(stack.forge.requestNumberLabel(pullRequest.number))
                }
                if working[index].forge == nil { working[index].forge = stack.forge }
            }
        }
        let claimed = Set(stackIssueIDs.values)
        for issue in working where claimed.contains(issue.id) { stackIssues[issue.id] = issue }
        working.removeAll { claimed.contains($0.id) }
        return unclaimed
    }
}
