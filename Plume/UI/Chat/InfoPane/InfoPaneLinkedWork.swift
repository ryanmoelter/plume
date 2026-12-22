import Foundation

/// The tab's Linear issues and pull requests as one list, each pull request
/// under the issue it names.
///
/// A pull request the user or the branch put here nests only under a working
/// issue, so it never disappears into the folded Mentioned group. A mentioned
/// one may nest under any issue. The stack keeps its graph whole, so an issue
/// only names the stack's pull requests rather than taking them out of it.
struct InfoPaneLinkedWork: Equatable {
    struct Issue: Equatable, Identifiable {
        let issue: InfoPaneFacts.LinearIssueFacts
        var pullRequests: [InfoPanePullRequestItem] = []
        /// Number labels of pull requests that name this issue but show
        /// elsewhere: in the stack, or under another issue they also name.
        var otherRequests: [String] = []
        /// The forge of its first pull request, wherever that one shows.
        var forge: ForgeKind?
        /// The stack's current branch names this issue.
        fileprivate var isCurrentInStack = false

        var id: String { issue.id }

        /// Which issues keep their place when the cap folds the rest: lowest
        /// first, and `alwaysShown` whatever the limit.
        fileprivate var capRank: Int {
            if isCurrentInStack || issue.sources.contains(.branch) || pullRequests.contains(where: { $0.role != .mentioned }) { return Self.alwaysShown }
            return issue.sources.isDisjoint(with: [.manual, .promoted]) ? 2 : 1
        }

        fileprivate static let alwaysShown = 0
    }

    enum Row: Equatable, Identifiable {
        case issue(Issue, isLingering: Bool)
        case pullRequest(InfoPanePullRequestItem, isNested: Bool)
        case capToggle(LinearIssueCap.Layout)

        var id: String {
            switch self {
            case .issue(let issue, _): "issue:\(issue.id)"
            case .pullRequest(let item, _): "request:\(item.id)"
            case .capToggle: "cap"
            }
        }
    }

    private(set) var working: [Issue]
    /// Mentioned issues not yet settled, still among the working ones.
    private(set) var lingering: [Issue]
    private(set) var mentionedIssues: [Issue]
    /// The branch's own and pinned pull requests that match no working issue.
    private(set) var pullRequests: [InfoPanePullRequestItem] = []
    private(set) var mentionedPullRequests: [InfoPanePullRequestItem] = []
    private(set) var stack: InfoPaneFacts.StackFacts?
    /// The branch's own, whose checks the stack draws under its current row.
    private(set) var branchItem: InfoPanePullRequestItem?
    /// Units of work the tab owns or the user added: an issue counts once
    /// with its pull requests. Nil rather than zero, so nothing draws.
    private(set) var headerCount: Int?

    init(
        linear: InfoPaneFacts.LinearFacts,
        items: [InfoPanePullRequestItem],
        stack: InfoPaneFacts.StackFacts? = nil
    ) {
        self.stack = stack
        let groups = InfoPanePullRequestGroups(items, stack: stack)
        branchItem = groups.branch
        working = linear.main.filter { $0.role == .working }.map { Issue(issue: $0) }
        lingering = linear.main.filter { $0.role != .working }.map { Issue(issue: $0) }
        mentionedIssues = linear.mentioned.map { Issue(issue: $0) }

        let workingIDs = Set(working.map(\.id))
        for item in groups.edited + groups.pinned where !nest(item, among: workingIDs, in: \.working) {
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

        let count = working.count + pullRequests.count + countStackOnly(among: workingIDs, pinned: groups.pinned)
        headerCount = count > 0 ? count : nil
    }

    var isEmpty: Bool {
        working.isEmpty && lingering.isEmpty && mentionedIssues.isEmpty
            && pullRequests.isEmpty && mentionedPullRequests.isEmpty && stack == nil
    }

    var mentionedCount: Int { mentionedIssues.count + mentionedPullRequests.count }

    /// Everything above the stack. The cap never hides the branch's own issue
    /// or a pull request the user pinned, and folds issues the user pinned last.
    func rows(showsAll: Bool) -> [Row] {
        let ranked = working.enumerated().sorted { ($0.element.capRank, $0.offset) < ($1.element.capRank, $1.offset) }
        let hidden = Set(ranked.dropFirst(LinearIssueCap.limit).map(\.element).filter { $0.capRank != Issue.alwaysShown }.map(\.id))
        let shown = showsAll ? working : working.filter { !hidden.contains($0.id) }
        var rows = shown.flatMap { Self.rows(for: $0) }
        if !hidden.isEmpty { rows.append(.capToggle(LinearIssueCap.toggle(hiddenCount: hidden.count, visibleCount: shown.count, isExpanded: showsAll))) }
        rows += lingering.flatMap { Self.rows(for: $0, isLingering: true) }
        rows += pullRequests.map { .pullRequest($0, isNested: false) }
        return rows
    }

    var mentionedRows: [Row] {
        mentionedIssues.flatMap { Self.rows(for: $0) } + mentionedPullRequests.map { .pullRequest($0, isNested: false) }
    }

    /// Where each row sits, without what it says, so a status change alone
    /// moves nothing.
    var placement: [String] {
        func place(_ row: Row) -> String {
            if case .pullRequest(_, isNested: true) = row { "nested \(row.id)" } else { row.id }
        }
        return rows(showsAll: false).map(place)
            + (stack == nil ? [] : ["stack"])
            + mentionedRows.map { "mentioned \(place($0))" }
    }

    private static func rows(for issue: Issue, isLingering: Bool = false) -> [Row] {
        [.issue(issue, isLingering: isLingering)] + issue.pullRequests.map { .pullRequest($0, isNested: true) }
    }

    /// Nests `item` under the first issue it names and notes it on the rest.
    private mutating func nest(
        _ item: InfoPanePullRequestItem,
        among identifiers: Set<String>,
        in list: WritableKeyPath<InfoPaneLinkedWork, [Issue]>
    ) -> Bool {
        // The stack may know a pin whose own lookup hasn't answered.
        let stackRow = item.reference.flatMap { reference in
            stack?.rows.first { reference.matches(url: $0.pullRequest?.url) }
        }
        let named = LinearPullRequestMatcher.issues(
            branch: item.headBranch ?? stackRow?.name,
            title: item.summary?.title ?? stackRow?.pullRequest?.title,
            among: identifiers
        )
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

    /// Notes each of the stack's pull requests on the working issues it
    /// names, and counts the ones no working issue or pinned row accounts for.
    private mutating func countStackOnly(among workingIDs: Set<String>, pinned: [InfoPanePullRequestItem]) -> Int {
        guard let stack else { return 0 }
        var unaccounted = 0
        var seen: Set<String> = []
        for row in stack.rows {
            guard let pullRequest = row.pullRequest, let url = pullRequest.url, seen.insert(url).inserted else { continue }
            if pinned.contains(where: { $0.reference?.matches(url: url) == true }) { continue }
            let named = LinearPullRequestMatcher.issues(branch: row.name, title: pullRequest.title, among: workingIDs)
            if named.isEmpty { unaccounted += 1 }
            for index in working.indices where named.contains(working[index].id) {
                working[index].otherRequests.append(stack.forge.requestNumberLabel(pullRequest.number))
                if working[index].forge == nil { working[index].forge = stack.forge }
                if row.isCurrent { working[index].isCurrentInStack = true }
            }
        }
        return unaccounted
    }
}
