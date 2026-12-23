import Foundation

/// The tab's Linear issues and pull requests as one list, each pull request
/// under the issue it names.
///
/// A pull request the user or the branch put here nests only under a working
/// issue, so it never disappears into the folded Mentioned group. A mentioned
/// one may nest under any issue. An issue with a branch in the stack shows
/// inside the stack, heading its branches there.
///
/// A pull request that names two or more of the listed issues flips: it
/// shows above its issues instead. So does every other pull request joined
/// to those issues, so one issue never shows both ways.
struct InfoPaneLinkedWork: Equatable {
    struct Issue: Equatable, Identifiable {
        let issue: InfoPaneFacts.LinearIssueFacts
        var pullRequests: [InfoPanePullRequestItem] = []
        /// Number labels of other pull requests that name this issue.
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

    /// A pull request shown above the issues it names.
    struct FlippedRequest: Equatable, Identifiable {
        let item: InfoPanePullRequestItem
        let issues: [Issue]
        var isLingering = false

        var id: String { item.id }
        var expansionKey: String { "request:\(item.id)" }
    }

    /// What the cap counts as one: an issue with its pull requests, or a
    /// flipped group, placed where its first issue would be.
    enum Unit: Equatable {
        case issue(Issue)
        case flipped([FlippedRequest])

        /// How many the header counts: each flipped pull request is its own.
        var count: Int {
            switch self {
            case .issue: 1
            case .flipped(let requests): requests.count
            }
        }

        fileprivate var capRank: Int {
            switch self {
            case .issue(let issue): return issue.capRank
            case .flipped(let requests):
                if requests.contains(where: { $0.item.role != .mentioned }) { return Issue.alwaysShown }
                return requests.flatMap(\.issues).map(\.capRank).min() ?? 2
            }
        }
    }

    enum Row: Equatable, Identifiable {
        case issue(Issue, isLingering: Bool, isExpanded: Bool)
        /// A collapsed issue's pull requests.
        case chips(Issue)
        /// `issueID` is the expanded issue it sits under, if any, and `isLast`
        /// whether it is that issue's last.
        case pullRequest(InfoPanePullRequestItem, issueID: String?, isLast: Bool = false)
        case flipped(FlippedRequest, isExpanded: Bool)
        /// A collapsed flipped pull request's issues.
        case issueChips(FlippedRequest)
        case flippedIssue(Issue, under: FlippedRequest, isLast: Bool)
        case capToggle(LinearIssueCap.Layout)

        var id: String {
            switch self {
            case .issue(let issue, _, _): "issue:\(issue.id)"
            case .chips(let issue): "chips:\(issue.id)"
            // One id either way, so a pull request that flips slides into place.
            case .pullRequest(let item, _, _): "request:\(item.id)"
            case .flipped(let request, _): "request:\(request.id)"
            case .issueChips(let request): "issue-chips:\(request.id)"
            case .flippedIssue(let issue, let request, _): "issue:\(issue.id)@\(request.id)"
            case .capToggle: "cap"
            }
        }
    }

    /// Working issues with no branch in the stack, and flipped groups.
    private(set) var workingUnits: [Unit] = []
    /// Working issues the stack's branches are for, by identifier. Each
    /// one's `pullRequests` are those outside the stack.
    private(set) var stackIssues: [String: Issue] = [:]
    /// The issue each of the stack's branches is for, unless it flipped.
    private(set) var stackIssueIDs: [String: String] = [:]
    /// The issues each flipped stack branch names.
    private(set) var stackFlipped: [String: [Issue]] = [:]
    /// Mentioned issues not yet settled, still among the working ones.
    private(set) var lingeringUnits: [Unit] = []
    private(set) var mentionedUnits: [Unit] = []
    private var mentionedIssueCount = 0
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

    private struct Nested {
        let item: InfoPanePullRequestItem
        /// Never empty.
        let named: [String]
    }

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
        let working = linear.main.filter { $0.role == .working }.map { Issue(issue: $0) }
        let lingering = linear.main.filter { $0.role != .working }.map { Issue(issue: $0) }
        let mentioned = linear.mentioned.map { Issue(issue: $0) }
        mentionedIssueCount = mentioned.count

        let workingIDs = Set(working.map(\.id))
        let lingeringIDs = Set(lingering.map(\.id))
        let mentionedIDs = Set(mentioned.map(\.id))
        func named(_ item: InfoPanePullRequestItem, among identifiers: Set<String>) -> [String] {
            LinearPullRequestMatcher.issues(branch: item.headBranch, title: item.summary?.title, among: identifiers)
        }

        var workingNested: [Nested] = []
        var lingeringNested: [Nested] = []
        var mentionedNested: [Nested] = []
        let stackURLs = stack?.pullRequestURLs ?? []
        for item in groups.edited + groups.pinned {
            if let reference = item.reference, stackURLs.contains(where: { reference.matches(url: $0) }) {
                stackPins.append(reference)
                continue
            }
            let names = named(item, among: workingIDs)
            if names.isEmpty { pullRequests.append(item) } else { workingNested.append(Nested(item: item, named: names)) }
        }
        for item in groups.mentioned {
            let inWorking = named(item, among: workingIDs)
            if !inWorking.isEmpty {
                workingNested.append(Nested(item: item, named: inWorking))
                continue
            }
            let inLingering = named(item, among: lingeringIDs)
            if !inLingering.isEmpty {
                lingeringNested.append(Nested(item: item, named: inLingering))
                continue
            }
            let inMentioned = named(item, among: mentionedIDs)
            if !inMentioned.isEmpty {
                mentionedNested.append(Nested(item: item, named: inMentioned))
            } else {
                mentionedPullRequests.append(item)
            }
        }

        let stackForge = stack?.forge ?? .github
        let stackNamed = (stack?.rows ?? []).map {
            (row: $0, named: LinearPullRequestMatcher.issues(branch: $0.name, title: $0.pullRequest?.title, among: workingIDs))
        }
        let flips = FlipGroups(workingNested.map(\.named) + stackNamed.map(\.named))
        var labels = Self.flippedLabels(workingNested, flips: flips)
        var seen: Set<String> = []
        var unclaimed = 0
        var flippedStackCount = 0
        for (row, names) in stackNamed {
            guard let pullRequest = row.pullRequest, let url = pullRequest.url, seen.insert(url).inserted else { continue }
            if names.isEmpty {
                unclaimed += 1
            } else if flips.group(of: names[0]) != nil {
                flippedStackCount += 1
                for id in names { labels[id, default: []].append(stackForge.requestNumberLabel(pullRequest.number)) }
            }
        }
        let workingByID = Dictionary(working.map { ($0.id, $0) }) { first, _ in first }
        for (row, names) in stackNamed {
            guard let first = names.first else { continue }
            if flips.group(of: first) != nil {
                let label = row.pullRequest.map { stackForge.requestNumberLabel($0.number) }
                stackFlipped[row.name] = names.compactMap { workingByID[$0].map { Self.flippedIssue($0, labels: labels, except: label) } }
            } else {
                stackIssueIDs[row.name] = first
            }
        }
        let claimed = Set(stackIssueIDs.values)
        for issue in working where claimed.contains(issue.id) {
            var issue = issue
            issue.pullRequests = workingNested.filter { $0.named[0] == issue.id }.map(\.item)
            issue.forge = issue.pullRequests.first?.forge ?? stackForge
            stackIssues[issue.id] = issue
        }

        workingUnits = Self.arrange(working, workingNested, flips: flips, labels: labels, claimed: claimed)
        let lingeringFlips = FlipGroups(lingeringNested.map(\.named))
        lingeringUnits = Self.arrange(
            lingering, lingeringNested, flips: lingeringFlips,
            labels: Self.flippedLabels(lingeringNested, flips: lingeringFlips), isLingering: true
        )
        let mentionedFlips = FlipGroups(mentionedNested.map(\.named))
        mentionedUnits = Self.arrange(
            mentioned, mentionedNested, flips: mentionedFlips, labels: Self.flippedLabels(mentionedNested, flips: mentionedFlips)
        )

        let count = workingUnits.map(\.count).reduce(0, +) + stackIssues.count + flippedStackCount + pullRequests.count + unclaimed
        headerCount = count > 0 ? count : nil
    }

    /// Unflipped working issues outside the stack.
    var working: [Issue] {
        workingUnits.compactMap { if case .issue(let issue) = $0 { issue } else { nil } }
    }

    var isEmpty: Bool {
        workingUnits.isEmpty && lingeringUnits.isEmpty && mentionedIssueCount == 0
            && pullRequests.isEmpty && mentionedPullRequests.isEmpty && stack == nil
    }

    /// The stack is all there is, so the section takes its name.
    var isOnlyStack: Bool {
        stack != nil && !hasOtherWork && mentionedCount == 0
    }

    private var hasOtherWork: Bool { !workingUnits.isEmpty || !lingeringUnits.isEmpty || !pullRequests.isEmpty }

    /// Work outside the stack gets its own subsection beside one.
    var showsOtherGroup: Bool { stack != nil && hasOtherWork }

    var otherCount: Int { (workingUnits + lingeringUnits).map(\.count).reduce(0, +) + pullRequests.count }

    var mentionedCount: Int { mentionedIssueCount + mentionedPullRequests.count }

    static func stackExpansionKey(_ branch: String) -> String { "stack:\(branch)" }

    /// Everything outside the stack. The cap never hides the branch's own issue
    /// or a pull request the user pinned, and folds issues the user pinned last.
    func rows(showsAll: Bool, expanded: Set<String>) -> [Row] {
        let ranked = workingUnits.indices.sorted { (workingUnits[$0].capRank, $0) < (workingUnits[$1].capRank, $1) }
        let hidden = Set(ranked.dropFirst(LinearIssueCap.limit).filter { workingUnits[$0].capRank != Issue.alwaysShown })
        let shown = workingUnits.indices.filter { showsAll || !hidden.contains($0) }.map { workingUnits[$0] }
        var rows = shown.flatMap { Self.rows(for: $0, expanded: expanded) }
        if !hidden.isEmpty { rows.append(.capToggle(LinearIssueCap.toggle(hiddenCount: hidden.count, visibleCount: shown.count, isExpanded: showsAll))) }
        rows += lingeringUnits.flatMap { Self.rows(for: $0, isLingering: true, expanded: expanded) }
        rows += pullRequests.map { .pullRequest($0, issueID: nil) }
        return rows
    }

    func mentionedRows(expanded: Set<String>) -> [Row] {
        mentionedUnits.flatMap { Self.rows(for: $0, expanded: expanded) }
            + mentionedPullRequests.map { .pullRequest($0, issueID: nil) }
    }

    /// Where each row sits, without what it says, so a status change alone
    /// moves nothing.
    var placement: [String] {
        func place(_ row: Row) -> String {
            switch row {
            case .chips(let issue): "\(row.id) \(issue.pullRequests.map(\.id))"
            case .issueChips(let request): "\(row.id) \(request.issues.map(\.id))"
            default: row.id
            }
        }
        func stackPlace(_ name: String) -> String {
            if let flipped = stackFlipped[name] { return "flipped \(flipped.map(\.id))" }
            return stackIssueIDs[name] ?? ""
        }
        return (isOnlyStack ? ["only stack"] : [])
            + (showsOtherGroup ? ["other"] : [])
            + (stack?.rows ?? []).map { "stack \($0.name) \(stackPlace($0.name))" }
            + rows(showsAll: false, expanded: []).map(place)
            + mentionedRows(expanded: []).map { "mentioned \(place($0))" }
    }

    private static func rows(for unit: Unit, isLingering: Bool = false, expanded: Set<String>) -> [Row] {
        switch unit {
        case .issue(let issue):
            guard !issue.pullRequests.isEmpty else { return [.issue(issue, isLingering: isLingering, isExpanded: false)] }
            let isExpanded = expanded.contains(issue.id)
            return [.issue(issue, isLingering: isLingering, isExpanded: isExpanded)]
                + (isExpanded ? issue.pullRequests.map {
                    .pullRequest($0, issueID: issue.id, isLast: $0.id == issue.pullRequests.last?.id)
                } : [.chips(issue)])
        case .flipped(let requests):
            return requests.flatMap { request -> [Row] in
                let isExpanded = expanded.contains(request.expansionKey)
                return [.flipped(request, isExpanded: isExpanded)]
                    + (isExpanded ? request.issues.map {
                        .flippedIssue($0, under: request, isLast: $0.id == request.issues.last?.id)
                    } : [.issueChips(request)])
            }
        }
    }

    /// Each issue with its pull requests, and each flipped group where its
    /// first issue is. `claimed` issues show in the stack instead.
    private static func arrange(
        _ issues: [Issue],
        _ nested: [Nested],
        flips: FlipGroups,
        labels: [String: [String]],
        claimed: Set<String> = [],
        isLingering: Bool = false
    ) -> [Unit] {
        let byID = Dictionary(issues.map { ($0.id, $0) }) { first, _ in first }
        var units: [Unit] = []
        var placed: Set<String> = []
        for issue in issues {
            if let group = flips.group(of: issue.id) {
                guard placed.insert(group).inserted else { continue }
                let requests = nested.filter { flips.group(of: $0.named[0]) == group }.map { request in
                    FlippedRequest(
                        item: request.item,
                        issues: request.named.compactMap { byID[$0].map { flippedIssue($0, labels: labels, except: request.item.numberLabel) } },
                        isLingering: isLingering
                    )
                }
                if !requests.isEmpty { units.append(.flipped(requests)) }
            } else if !claimed.contains(issue.id) {
                var issue = issue
                issue.pullRequests = nested.filter { $0.named[0] == issue.id }.map(\.item)
                issue.forge = issue.pullRequests.first?.forge
                units.append(.issue(issue))
            }
        }
        return units
    }

    private static func flippedIssue(_ issue: Issue, labels: [String: [String]], except label: String?) -> Issue {
        Issue(issue: issue.issue, otherRequests: (labels[issue.id] ?? []).filter { $0 != label })
    }

    /// The number labels of the flipped pull requests naming each issue.
    private static func flippedLabels(_ nested: [Nested], flips: FlipGroups) -> [String: [String]] {
        var labels: [String: [String]] = [:]
        for request in nested where flips.group(of: request.named[0]) != nil {
            for id in request.named { labels[id, default: []].append(request.item.numberLabel) }
        }
        return labels
    }
}

/// Issues joined through the pull requests that name them. A group flips
/// when any of its pull requests names two or more of them.
private struct FlipGroups {
    private var parent: [String: String] = [:]
    private var flipping: Set<String> = []

    init(_ requests: [[String]]) {
        for named in requests {
            guard let first = named.first else { continue }
            for id in named { parent[id] = parent[id] ?? id }
            for id in named.dropFirst() {
                let (a, b) = (root(first), root(id))
                if a != b { parent[b] = a }
            }
        }
        flipping = Set(requests.filter { $0.count > 1 }.map { root($0[0]) })
    }

    /// The flipping group `id` is in, if any.
    func group(of id: String) -> String? {
        let root = root(id)
        return flipping.contains(root) ? root : nil
    }

    private func root(_ id: String) -> String {
        var current = id
        while let next = parent[current], next != current { current = next }
        return current
    }
}
