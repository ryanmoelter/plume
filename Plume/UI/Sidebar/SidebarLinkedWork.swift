import Foundation

/// A task row's working issues and pull requests, paired by
/// `InfoPaneLinkedWork` the way the info pane pairs them, as static sidebar
/// lines: a pull request rides as a chip on its issue's line, one for no
/// issue keeps a line of its own, one for several issues flips into a line
/// with issue chips, and a stack's lines follow one another, each with its
/// place in the stack's graph.
///
/// Only the task's own work shows: working issues, the checkouts' pull
/// requests and pinned ones. Mentioned pull requests and lingering issues
/// stay in the info pane.
enum SidebarLinkedWork {
    /// Counted across issues and pull requests. Hard, so even a checkout's
    /// own pull request folds past it, back to its directory line.
    static let cap = 4

    /// One checkout an agent works in.
    struct Checkout: Equatable {
        var directory: String
        /// Nil until the store has an answer.
        var pullRequest: InfoPaneFacts.PullRequestFacts?
        var stack: InfoPaneFacts.StackFacts?
        var branch: String?
        /// The stores have not answered for the pull request, or for the
        /// stack's, yet.
        var isLoading = false

        init(
            directory: String,
            pullRequest: InfoPaneFacts.PullRequestFacts? = nil,
            stack: InfoPaneFacts.StackFacts? = nil,
            branch: String? = nil,
            isLoading: Bool = false
        ) {
            self.directory = directory
            self.pullRequest = pullRequest
            self.stack = stack
            self.branch = branch
            self.isLoading = isLoading
        }

        /// Whether, once loaded, this checkout's or its stack's pull request
        /// may turn out to be `reference`. Unknown branches may.
        func mayHold(_ reference: PullRequestReference, detail: LinkedPullRequestStore.Detail?) -> Bool {
            guard isLoading else { return false }
            guard let branch, case .pullRequest(let pull) = detail, let head = pull.headBranch else { return true }
            return head == branch || stack?.rows.contains { $0.name == head } == true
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
        /// The working issues paired, the ones these pull requests name
        /// included.
        var issueIDs: Set<String> = []
    }

    /// The stack `lines` groups: `InfoPaneLinkedWork` lets a stack stand for
    /// the checkout's own pull request, so one comes in only when no other
    /// checkout has one.
    static func pairedStack(_ checkouts: [Checkout]) -> InfoPaneFacts.StackFacts? {
        guard let candidate = checkouts.first(where: { ($0.stack?.count ?? 0) > 1 }),
              checkouts.allSatisfy({ $0.item == nil || $0.itemID == candidate.itemID })
        else { return nil }
        return candidate.stack
    }

    /// `issues` are working ones, paired with `checkouts`' pull requests,
    /// and with the issues those pull requests name in `teamKeys`' teams.
    /// Only the pull requests these lines draw name issues, so an added
    /// issue always shows with its pull request. `otherCheckouts` show
    /// their pull requests elsewhere in the row, so a pin of one takes no
    /// line, and until a loading checkout's pull request may still be the
    /// pin's, the pin waits rather than show and then vanish.
    static func lines(
        issues: [LinkedLinearIssue],
        states: (String) -> LinearIssueFetchState?,
        pinned: [PullRequestReference],
        details: (PullRequestReference) -> LinkedPullRequestStore.Detail?,
        checkouts: [Checkout],
        otherCheckouts: [Checkout] = [],
        teamKeys: Set<String> = [],
        cap: Int = cap
    ) -> Result {
        let branchItems = checkouts.compactMap(\.item)
        let allCheckouts = checkouts + otherCheckouts
        let branchURLs = allCheckouts.compactMap { $0.item?.url?.absoluteString }
        let linked = pinned
            .filter { reference in
                !branchURLs.contains { reference.matches(url: $0) }
                    && !allCheckouts.contains { $0.mayHold(reference, detail: details(reference)) }
            }
            .map { reference in
                var facts = InfoPaneFacts.LinkedPullRequestFacts(reference: reference, role: .pinned)
                if case .pullRequest(let pull) = details(reference) { facts.pullRequest = pull }
                return facts
            }
        let stack = pairedStack(checkouts)
        let named = LinearPullRequestMatcher.adding(
            drawnRequests(checkouts: checkouts, stack: stack, linked: linked),
            to: issues.filter { $0.role == .working },
            teamKeys: teamKeys
        )
        let working = InfoPaneFacts.linearIssues(links: named.filter { $0.role == .working }, state: states)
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

        let ownIDs = Set(checkouts.compactMap { $0.item?.id })
        let ownURLs = Set(checkouts.compactMap { $0.item?.url?.absoluteString })
        func isOwn(_ item: InfoPanePullRequestItem) -> Bool {
            ownIDs.contains(item.id) || item.url.map { ownURLs.contains($0.absoluteString) } == true
        }
        /// The stack knows the checked-out branch before the checkout's own
        /// pull request has loaded.
        func leads(_ item: InfoPanePullRequestItem) -> Bool { item.isCurrent || isOwn(item) }
        for index in entries.indices {
            if entries[index].isCurrent || entries[index].requests.contains(where: isOwn) { entries[index].rank = Entry.ownRank }
            // First, so it is the last chip to fold.
            if case .linearIssue(let identifier, let state, let requests, let stack) = entries[index].line {
                let ordered = requests.filter(leads) + requests.filter { !leads($0) }
                entries[index].line = .linearIssue(identifier: identifier, state: state, requests: ordered, stack: stack)
            }
        }
        let lines = capped(entries, stack: stack, cap: cap)
        let shown = lines.flatMap { line in Entry(line: line, rank: 0).requests }
        var result = Result(lines: lines, issueIDs: Set(working.map(\.id)))
        for checkout in checkouts {
            guard let item = checkout.item else { continue }
            if shown.contains(where: { $0.id == item.id || ($0.url != nil && $0.url == item.url) }) {
                result.shownDirectories.insert(checkout.directory)
            }
        }
        return result
    }

    private static func drawnRequests(
        checkouts: [Checkout],
        stack: InfoPaneFacts.StackFacts?,
        linked: [InfoPaneFacts.LinkedPullRequestFacts]
    ) -> [LinearPullRequestMatcher.Request] {
        var requests: [LinearPullRequestMatcher.Request] = []
        for checkout in checkouts {
            if let facts = checkout.pullRequest, case .pullRequest(let pull) = facts.state {
                requests.append(.init(branch: facts.headBranch, title: pull.title))
            }
        }
        requests += (stack?.rows ?? []).map { .init(branch: $0.name, title: $0.pullRequest?.title) }
        requests += linked.compactMap { $0.pullRequest.map { .init(branch: $0.headBranch, title: $0.title) } }
        return requests
    }

    private struct Entry {
        /// The checkout's own work, ahead of everything.
        static let ownRank = InfoPaneLinkedWork.Issue.alwaysShown - 1
        /// A stack's pull request for no issue, behind every issue.
        static let unlinkedStackRank = 3

        var line: TaskRowDetails.Line
        /// `InfoPaneLinkedWork.Unit.capRank`: lower keeps its place first.
        var rank: Int
        /// The stack's branches the line stands for, by its chips or itself.
        var branches: Set<String> = []
        /// The checked-out branch is among `branches`.
        var isCurrent = false

        var requests: [InfoPanePullRequestItem] {
            switch line {
            case .linearIssue(_, _, let requests, _): requests
            case .linkedPullRequest(let item, _, _): [item]
            default: []
            }
        }

        /// Work with nothing left to do. Whatever has not loaded counts as open.
        var isFinished: Bool {
            func isOpen(_ state: PullRequestState?) -> Bool { state == nil || state == .open }
            switch line {
            case .linearIssue(_, let state, let requests, _):
                return state?.issue?.stateType.isFinished == true && !requests.contains { isOpen($0.summary?.state) }
            case .linkedPullRequest(let item, _, _): return !isOpen(item.summary?.state)
            case .pinnedPullRequest(_, .pullRequest(let pull)): return !isOpen(pull.state)
            default: return false
            }
        }

        /// Lower keeps its place first: the checkout's own work, then open
        /// work, then finished work.
        var keepOrder: (tier: Int, rank: Int) {
            (rank == Self.ownRank ? 0 : isFinished ? 2 : 1, rank)
        }

        mutating func add(_ row: InfoPaneFacts.StackFacts.Row) {
            branches.insert(row.name)
            if row.isCurrent { isCurrent = true }
        }

        /// An issue's chip for the checked-out branch marks it instead.
        var marksLine: Bool {
            if case .linearIssue(_, _, let requests, _) = line, requests.contains(where: \.isCurrent) { return false }
            return isCurrent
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
        var entries: [Entry] = []
        var issueEntry: [String: Int] = [:]
        var requestEntry: [String: Int] = [:]
        func issueLine(_ issue: InfoPaneLinkedWork.Issue) -> Int {
            if let index = issueEntry[issue.id] { return index }
            issueEntry[issue.id] = entries.count
            entries.append(Entry(
                line: .linearIssue(identifier: issue.id, state: states(issue.id), stack: SidebarStackPlace()),
                rank: issue.capRank
            ))
            return entries.count - 1
        }
        for row in stack.rows {
            var item = InfoPanePullRequestItem(stackRow: row, stack: stack)
            item?.isCurrent = row.isCurrent
            if let url = item?.url?.absoluteString {
                if let index = requestEntry[url] {
                    entries[index].add(row)
                    continue
                }
            }
            let index: Int
            if let issues = work.stackFlipped[row.name] {
                if let item {
                    index = entries.count
                    entries.append(Entry(
                        line: .linkedPullRequest(item, issues: issues.map(\.issue), stack: SidebarStackPlace()),
                        rank: InfoPaneLinkedWork.Issue.alwaysShown
                    ))
                } else {
                    guard let first = issues.first else { continue }
                    index = issueLine(first)
                    for issue in issues.dropFirst() { entries[issueLine(issue)].branches.insert(row.name) }
                }
            } else if let id = work.stackIssueIDs[row.name], let issue = work.stackIssues[id] {
                index = issueLine(issue)
                if let item, case .linearIssue(let identifier, let state, let requests, let place) = entries[index].line {
                    entries[index].line = .linearIssue(identifier: identifier, state: state, requests: requests + [item], stack: place)
                    entries[index].rank = InfoPaneLinkedWork.Issue.alwaysShown
                }
            } else if let item {
                index = entries.count
                entries.append(Entry(line: .linkedPullRequest(item, stack: SidebarStackPlace()), rank: Entry.unlinkedStackRank))
            } else {
                continue
            }
            entries[index].add(row)
            if let url = item?.url?.absoluteString { requestEntry[url] = index }
        }
        for (id, index) in issueEntry {
            guard let others = work.stackIssues[id]?.pullRequests, !others.isEmpty,
                  case .linearIssue(let identifier, let state, let requests, let place) = entries[index].line
            else { continue }
            entries[index].line = .linearIssue(identifier: identifier, state: state, requests: requests + others, stack: place)
        }
        return entries
    }

    /// Keeps `cap` lines by `keepOrder`, in their own order, and counts the
    /// rest on one line. The stack's graph dots its own hidden lines, so they
    /// count only when none of the stack shows, or when every branch they
    /// stand for is on a line that does and leaves nothing to dot.
    private static func capped(_ entries: [Entry], stack: InfoPaneFacts.StackFacts?, cap: Int) -> [TaskRowDetails.Line] {
        let keepOrders = entries.map(\.keepOrder)
        let ranked = entries.indices.sorted {
            (keepOrders[$0].tier, keepOrders[$0].rank, $0) < (keepOrders[$1].tier, keepOrders[$1].rank, $1)
        }
        let hidden = Set(ranked.dropFirst(cap))
        let shown = entries.indices.filter { !hidden.contains($0) }.map { entries[$0] }
        let inStack = shown.filter(\.line.isInStack)
        var places = SidebarStackPlace.places(
            rows: (stack?.rows ?? []).map { ($0.name, $0.parent) },
            lines: inStack.map(\.branches)
        )
        for index in inStack.indices { places[index].isCurrent = inStack[index].marksLine }
        var nextPlace = places.makeIterator()
        var lines = shown.map { entry -> TaskRowDetails.Line in
            switch entry.line {
            case .linearIssue(let identifier, let state, let requests, .some):
                .linearIssue(identifier: identifier, state: state, requests: requests, stack: nextPlace.next())
            case .linkedPullRequest(let item, let issues, .some):
                .linkedPullRequest(item, issues: issues, stack: nextPlace.next())
            default: entry.line
            }
        }
        let shownBranches = inStack.reduce(into: Set<String>()) { $0.formUnion($1.branches) }
        let counted = hidden.count {
            inStack.isEmpty || !entries[$0].line.isInStack || entries[$0].branches.isSubset(of: shownBranches)
        }
        if counted > 0 { lines.append(.linkOverflow(counted)) }
        return lines
    }
}
