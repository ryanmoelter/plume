import Foundation

/// A task row's working issues and pull requests, paired by
/// `InfoPaneLinkedWork` the way the info pane pairs them, as static sidebar
/// lines: a pull request rides as a chip on its issue's line, one for no
/// issue keeps a line of its own, one for several issues flips into a line
/// with issue chips, and a stack's pull requests sit under one stack line.
///
/// Only the task's own work shows: working issues, the checkouts' pull
/// requests and pinned ones. Mentioned pull requests and lingering issues
/// stay in the info pane.
enum SidebarLinkedWork {
    /// Shared with the info pane, and counted across issues and pull requests.
    static let cap = LinearIssueCap.limit

    /// One checkout an agent works in.
    struct Checkout: Equatable {
        var directory: String
        /// Nil until the store has an answer.
        var pullRequest: InfoPaneFacts.PullRequestFacts?
        var stack: InfoPaneFacts.StackFacts?
        /// The store has not answered for the pull request yet.
        var isLoading = false

        init(
            directory: String,
            pullRequest: InfoPaneFacts.PullRequestFacts? = nil,
            stack: InfoPaneFacts.StackFacts? = nil,
            isLoading: Bool = false
        ) {
            self.directory = directory
            self.pullRequest = pullRequest
            self.stack = stack
            self.isLoading = isLoading
        }

        var itemID: String { "directory:\(directory)" }

        var item: InfoPanePullRequestItem? {
            pullRequest.flatMap { InfoPanePullRequestItem(branch: $0, id: itemID) }
        }
    }

    struct Result: Equatable {
        var lines: [TaskRowDetails.Line] = []
        /// The checkouts whose own pull request these lines show, so their
        /// directory lines leave it out.
        var shownDirectories: Set<String> = []
    }

    /// How many chips a line shows before it counts the rest.
    static let chipLimit = 2

    static func chips<Chip>(_ chips: [Chip], limit: Int = chipLimit) -> (chips: [Chip], hiddenCount: Int) {
        (Array(chips.prefix(limit)), max(0, chips.count - limit))
    }

    /// A stack groups only when it holds two pull requests or more; with
    /// fewer it would be a header over one line.
    static func groupedStack(_ stack: InfoPaneFacts.StackFacts?) -> InfoPaneFacts.StackFacts? {
        guard let stack, stack.pullRequestURLs.count >= 2 else { return nil }
        return stack
    }

    /// The stack `lines` groups: `InfoPaneLinkedWork` lets a stack stand for
    /// the checkout's own pull request, so one comes in only when no other
    /// checkout has one.
    static func pairedStack(_ checkouts: [Checkout]) -> InfoPaneFacts.StackFacts? {
        guard let candidate = checkouts.first(where: { groupedStack($0.stack) != nil }),
              checkouts.allSatisfy({ $0.item == nil || $0.itemID == candidate.itemID })
        else { return nil }
        return groupedStack(candidate.stack)
    }

    /// What the checkouts' and pinned pull requests say about themselves, so
    /// `LinearPullRequestMatcher.adding` can add the issues they name. Pass
    /// the checkouts `lines` pairs for the same links.
    static func requests(
        checkouts: [Checkout],
        pinned: [PullRequestReference],
        details: (PullRequestReference) -> LinkedPullRequestStore.Detail?
    ) -> [LinearPullRequestMatcher.Request] {
        var requests: [LinearPullRequestMatcher.Request] = []
        for checkout in checkouts {
            if let facts = checkout.pullRequest, case .pullRequest(let pull) = facts.state {
                requests.append(.init(branch: facts.headBranch, title: pull.title))
            }
        }
        requests += (pairedStack(checkouts)?.rows ?? []).map { .init(branch: $0.name, title: $0.pullRequest?.title) }
        for reference in pinned {
            if case .pullRequest(let pull) = details(reference) {
                requests.append(.init(branch: pull.headBranch, title: pull.title))
            }
        }
        return requests
    }

    /// `issues` are working ones, paired with `checkouts`' pull requests.
    /// `otherCheckouts` show their pull requests elsewhere in the row, so a
    /// pin of one takes no line. Until every checkout's pull request has
    /// loaded, no pinned one shows, rather than one that may then vanish.
    static func lines(
        issues: [LinkedLinearIssue],
        states: (String) -> LinearIssueFetchState?,
        pinned: [PullRequestReference],
        details: (PullRequestReference) -> LinkedPullRequestStore.Detail?,
        checkouts: [Checkout],
        otherCheckouts: [Checkout] = [],
        cap: Int = cap
    ) -> Result {
        let branchItems = checkouts.compactMap(\.item)
        let waiting = (checkouts + otherCheckouts).contains(where: \.isLoading)
        let branchURLs = (checkouts + otherCheckouts).compactMap { $0.item?.url?.absoluteString }
        let linked = (waiting ? [] : pinned)
            .filter { reference in !branchURLs.contains { reference.matches(url: $0) } }
            .map { reference in
                var facts = InfoPaneFacts.LinkedPullRequestFacts(reference: reference, role: .pinned)
                if case .pullRequest(let pull) = details(reference) { facts.pullRequest = pull }
                return facts
            }
        let stack = pairedStack(checkouts)
        let working = InfoPaneFacts.linearIssues(links: issues.filter { $0.role == .working }, state: states)
        let work = InfoPaneLinkedWork(
            linear: InfoPaneFacts.LinearFacts(main: working, mentioned: []),
            items: branchItems + InfoPanePullRequestItem.items(branch: nil, linked: linked),
            stack: stack
        )

        var entries: [Entry] = []
        if let stack { entries += stackEntries(stack, work: work, states: states) }
        for unit in work.workingUnits {
            switch unit {
            case .issue(let issue):
                entries.append(Entry(
                    line: .linearIssue(identifier: issue.id, state: states(issue.id), requests: issue.pullRequests),
                    rank: unit.capRank
                ))
            case .flipped(let requests):
                for request in requests {
                    entries.append(Entry(line: .linkedPullRequest(request.item, issues: request.issues.map(\.issue)), rank: unit.capRank))
                }
            }
        }
        for item in work.pullRequests {
            guard let reference = item.reference else { continue }
            entries.append(Entry(line: .pinnedPullRequest(reference, detail: details(reference)), rank: InfoPaneLinkedWork.Issue.alwaysShown))
        }

        // A checkout's own pull request never folds, so its directory line
        // can always leave it out.
        let ownIDs = Set(checkouts.compactMap { $0.item?.id })
        let ownURLs = Set(checkouts.compactMap { $0.item?.url?.absoluteString })
        func isOwn(_ item: InfoPanePullRequestItem) -> Bool {
            ownIDs.contains(item.id) || item.url.map { ownURLs.contains($0.absoluteString) } == true
        }
        for index in entries.indices {
            entries[index].isOwn = entries[index].requests.contains(where: isOwn)
            // First, so the line's chip limit never folds it.
            if case .linearIssue(let identifier, let state, let requests, let inStack) = entries[index].line {
                let ordered = requests.filter(isOwn) + requests.filter { !isOwn($0) }
                entries[index].line = .linearIssue(identifier: identifier, state: state, requests: ordered, inStack: inStack)
            }
        }
        let lines = capped(entries, cap: cap)
        let shown = lines.flatMap { line in Entry(line: line, rank: 0).requests }
        var result = Result(lines: lines)
        for checkout in checkouts {
            guard let item = checkout.item else { continue }
            if shown.contains(where: { $0.id == item.id || ($0.url != nil && $0.url == item.url) }) {
                result.shownDirectories.insert(checkout.directory)
            }
        }
        return result
    }

    private struct Entry {
        var line: TaskRowDetails.Line
        /// `InfoPaneLinkedWork.Unit.capRank`: lower keeps its place first.
        var rank: Int
        var isHeader = false
        var isOwn = false

        var requests: [InfoPanePullRequestItem] {
            switch line {
            case .linearIssue(_, _, let requests, _): requests
            case .linkedPullRequest(let item, _, _): [item]
            default: []
            }
        }
    }

    /// The stack's lines top to bottom: a branch for an issue joins that
    /// issue's line, with the issue's other pull requests after it, a
    /// flipped branch takes a line with its issues, and a branch for none
    /// takes a plain line. A branch with no pull request adds only its issues.
    private static func stackEntries(
        _ stack: InfoPaneFacts.StackFacts,
        work: InfoPaneLinkedWork,
        states: (String) -> LinearIssueFetchState?
    ) -> [Entry] {
        var entries = [Entry(line: .stack(trunk: stack.trunk, count: stack.pullRequestURLs.count), rank: 0, isHeader: true)]
        var issueEntry: [String: Int] = [:]
        var seen: Set<String> = []
        for row in stack.rows {
            let item = InfoPanePullRequestItem(stackRow: row, stack: stack)
            if let url = item?.url?.absoluteString, !seen.insert(url).inserted { continue }
            if let issues = work.stackFlipped[row.name] {
                if let item {
                    entries.append(Entry(line: .linkedPullRequest(item, issues: issues.map(\.issue), inStack: true), rank: 0))
                } else {
                    for issue in issues where issueEntry[issue.id] == nil {
                        issueEntry[issue.id] = entries.count
                        entries.append(Entry(line: .linearIssue(identifier: issue.id, state: states(issue.id), inStack: true), rank: 0))
                    }
                }
            } else if let id = work.stackIssueIDs[row.name] {
                if issueEntry[id] == nil {
                    issueEntry[id] = entries.count
                    entries.append(Entry(line: .linearIssue(identifier: id, state: states(id), inStack: true), rank: 0))
                }
                if let item, let index = issueEntry[id],
                   case .linearIssue(let identifier, let state, let requests, _) = entries[index].line {
                    entries[index].line = .linearIssue(identifier: identifier, state: state, requests: requests + [item], inStack: true)
                }
            } else if let item {
                entries.append(Entry(line: .linkedPullRequest(item, inStack: true), rank: 0))
            }
        }
        for (id, index) in issueEntry {
            guard let others = work.stackIssues[id]?.pullRequests, !others.isEmpty,
                  case .linearIssue(let identifier, let state, let requests, _) = entries[index].line
            else { continue }
            entries[index].line = .linearIssue(identifier: identifier, state: state, requests: requests + others, inStack: true)
        }
        return entries
    }

    /// Keeps `cap` lines by rank, in their own order, and counts the rest
    /// on one line. A line with a checkout's own pull request always shows,
    /// and a stack line goes with its last branch.
    private static func capped(_ entries: [Entry], cap: Int) -> [TaskRowDetails.Line] {
        let counted = entries.indices.filter { !entries[$0].isHeader }
        let own = counted.filter { entries[$0].isOwn }
        let ranked = counted.filter { !entries[$0].isOwn }.sorted { (entries[$0].rank, $0) < (entries[$1].rank, $1) }
        let hidden = Set(ranked.dropFirst(max(0, cap - own.count)))
        let shown = entries.indices.filter { index in
            guard !hidden.contains(index) else { return false }
            guard entries[index].isHeader else { return true }
            return entries.indices.dropFirst(index + 1)
                .prefix { entries[$0].line.isInStack }
                .contains { !hidden.contains($0) }
        }
        var lines = shown.map { entries[$0].line }
        if !hidden.isEmpty {
            lines.append(.linkOverflow(hidden.count, mark: overflowMark(hidden.map { entries[$0].line })))
        }
        return lines
    }

    private static func overflowMark(_ lines: [TaskRowDetails.Line]) -> TaskRowDetails.OverflowMark {
        if lines.allSatisfy({ if case .linearIssue = $0 { true } else { false } }) { return .linear }
        var forges: Set<ForgeKind> = []
        for line in lines {
            switch line {
            case .linkedPullRequest(let item, _, _): forges.insert(item.forge ?? .github)
            case .pinnedPullRequest(let reference, _): forges.insert(reference.forge)
            default: return .mixed
            }
        }
        return .requests(forges.count == 1 ? forges.first : nil)
    }
}
