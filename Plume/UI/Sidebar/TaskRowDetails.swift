import Foundation

/// The dim lines under a task's name in the sidebar.
///
/// Pure so the ordering and the omissions are testable without a view — and so
/// collapsing the row to a single joined line later is a different join of the
/// same array.
enum TaskRowDetails {
    static func titleProvider(in nestedAgentTabs: [(item: TaskTab, depth: Int)]) -> AgentProviderKind? {
        let providers = Set(nestedAgentTabs.lazy.filter { $0.depth == 0 }.map(\.item.provider))
        return providers.count == 1 ? providers.first : nil
    }

    /// One line, either words or the pull request chip's own drawing.
    enum Line: Equatable {
        case text(String)
        /// One agent tab of a task that has several, heading its own lines.
        case agentHeader(AgentHeader)
        /// The group header: which project this directory belongs to.
        case project(String)
        /// A branch, marked when its checkout is a linked worktree, and with
        /// the chip drawn beside it for the states that take no row of their
        /// own — `.localOnly` has nowhere else to appear.
        case branch(String, isWorktree: Bool = false, accompaniedBy: PullRequestFetchState? = nil)
        /// Carries its directory so the chip can ask the store for that
        /// repository's ignored checks, not the task's.
        case pullRequest(directory: String?, state: PullRequestFetchState)
        /// A working Linear issue with its pull requests as chips; a nil
        /// state means no fetch has been requested yet.
        case linearIssue(
            identifier: String,
            state: LinearIssueFetchState?,
            requests: [InfoPanePullRequestItem] = [],
            stack: SidebarStackPlace? = nil
        )
        /// A pull request with a line of its own and its issues as chips:
        /// one that names several issues, or a stack's.
        case linkedPullRequest(InfoPanePullRequestItem, issues: [InfoPaneFacts.LinearIssueFacts] = [], stack: SidebarStackPlace? = nil)
        /// A pull request pinned to the task that names none of its issues;
        /// a nil detail means GitHub has not answered yet.
        case pinnedPullRequest(PullRequestReference, detail: LinkedPullRequestStore.Detail?)
        /// How many lines of linked work the cap left out.
        case linkOverflow(Int)
        /// An agent tab's subagents and background tasks, inside its group.
        case activity(tabID: UUID)

        /// Set for a line of the checkout's stack.
        var stackPlace: SidebarStackPlace? {
            switch self {
            case .linearIssue(_, _, _, let place), .linkedPullRequest(_, _, let place): place
            default: nil
            }
        }

        var isInStack: Bool { stackPlace != nil }

        /// Whether its attached pull requests or issues take a second row.
        var hasChipRow: Bool {
            switch self {
            case .linearIssue(_, _, let requests, _): !requests.isEmpty
            case .linkedPullRequest(_, let issues, _): !issues.isEmpty
            default: false
            }
        }
    }

    /// One open directory of a task: where it is, what it is on, and its pull
    /// request. A task with one agent tab shows one per distinct directory;
    /// with several, each agent's `AgentGroup` carries one.
    struct DirectoryGroup: Equatable {
        var directory: String?
        var branch: String?
        var pullRequest: PullRequestFetchState?
        /// Nil until the lookup lands, which is why the header falls back to
        /// the directory's own name rather than waiting.
        var checkout: CheckoutFacts?
        /// The linked work shows the pull request, under its issue or in
        /// its stack, so it takes no line here.
        var pullRequestInLinks = false

        init(
            directory: String?,
            branch: String? = nil,
            pullRequest: PullRequestFetchState? = nil,
            checkout: CheckoutFacts? = nil,
            pullRequestInLinks: Bool = false
        ) {
            self.directory = directory
            self.branch = branch
            self.pullRequest = pullRequest
            self.checkout = checkout
            self.pullRequestInLinks = pullRequestInLinks
        }
    }

    struct AgentHeader: Equatable {
        var tabID: UUID
        var title: String
        var provider: AgentProviderKind?
        /// The title, numbered when another agent of the task shares it, so a
        /// driver can tell the headers apart.
        var label: String
        var status: TaskStatus
        var isUnread: Bool
        /// How far the agent nests under the one that started it.
        var depth: Int
        var isRemotelyControlled: Bool
        /// A child session outside its parent's run in the strip.
        var isDetachedChild: Bool
        /// The session that started a detached child.
        var starter: Starter?
        /// The devices the tab holds, as `DeviceLeaseStore.summary` words them.
        var heldDevices: String?
        /// The label of the agent this one nests under, set by
        /// `lines(agents:taskLines:activity:)`. Nil for a top-level agent.
        var parentLabel: String?
        /// The task's title and badge speak for this agent, so its header
        /// draws nothing and only opens its group.
        var standsForTask = false

        init(
            tabID: UUID,
            title: String,
            label: String? = nil,
            provider: AgentProviderKind? = nil,
            status: TaskStatus,
            isUnread: Bool = false,
            depth: Int = 0,
            isRemotelyControlled: Bool = false,
            isDetachedChild: Bool = false,
            starter: Starter? = nil,
            heldDevices: String? = nil,
            parentLabel: String? = nil
        ) {
            self.tabID = tabID
            self.title = title
            self.label = label ?? title
            self.provider = provider
            self.status = status
            self.isUnread = isUnread
            self.depth = depth
            self.isRemotelyControlled = isRemotelyControlled
            self.isDetachedChild = isDetachedChild
            self.starter = starter
            self.heldDevices = heldDevices
            self.parentLabel = parentLabel
        }

        /// The agent has stopped for the user, or has a reply they have not read.
        var needsAttention: Bool {
            status.wantsAttention || isUnread
        }

        func drawsBold(boldsAttention: Bool) -> Bool {
            boldsAttention && needsAttention
        }

        var statusText: String {
            ([status.label] + (isUnread ? ["unread"] : [])).joined(separator: ", ")
        }

        /// The header's control-server value: its status, then whether its
        /// group holds the task's focused tab, is hovered and is pressed.
        func controlValue(isFocused: Bool, isHovered: Bool, isPressed: Bool = false) -> String {
            ([statusText]
                + (needsAttention ? ["attention"] : [])
                + (parentLabel.map { ["child of \($0)"] } ?? [])
                + (isDetachedChild ? ["detached child"] : [])
                + (isFocused ? ["focused"] : [])
                + (isHovered ? ["hovered"] : [])
                + (isPressed ? ["pressed"] : []))
                .joined(separator: "; ")
        }
    }

    /// The open session that started a detached child, named as the sidebar
    /// names its tab.
    struct Starter: Equatable {
        var title: String
        /// The parent's task, when it is not the child's own.
        var taskTitle: String?

        /// The task's name joins only when it says something the title doesn't.
        var text: String {
            guard let taskTitle, taskTitle != title else { return title }
            return "\(title) · \(taskTitle)"
        }

        var help: String {
            taskTitle.map { "Started by \(title) in \($0)" } ?? "Started by \(title)"
        }

        var accessibilityText: String {
            "started by \(text)"
        }
    }

    /// How a child session's row line marks its parent.
    struct ChildMark: Equatable {
        /// Outside its parent's run in the strip.
        var isDetached = false
        var starter: Starter?
    }

    /// The tab the task's title stands for: the header standing for the
    /// task, or, in a row with no headers, its only agent.
    static func titleTabID(_ lines: [Line], soleAgent: UUID?) -> UUID? {
        if let header = headerStandingForTask(lines) { return header.tabID }
        return lines.contains { if case .agentHeader = $0 { true } else { false } } ? nil : soleAgent
    }

    /// An attached child nests under its parent's header, so only a
    /// detached one names its parent.
    static func childMark(of tab: TaskTab, titles: TitleStore = .shared) -> ChildMark {
        guard let parent = TaskStore.openParent(of: tab), !TaskStore.isAttachedToParent(tab),
              let parentTask = parent.task
        else { return ChildMark() }
        let isSameTask = parentTask.id == tab.task?.id
        return ChildMark(
            isDetached: true,
            starter: Starter(
                title: label(of: parent, in: parentTask, titles: titles),
                taskTitle: isSameTask ? nil : titles.displayTitle(for: parentTask)
            )
        )
    }

    /// The label the parent's own row gives it, numbered when another agent
    /// there shares its title.
    private static func label(of tab: TaskTab, in task: WorkTask, titles: TitleStore) -> String {
        let agents = TaskStore.nestedAgentTabs(of: task).map(\.item)
        let labels = distinctLabels(agents.map { titles.chipTitle(for: $0) })
        return agents.firstIndex { $0.id == tab.id }.map { labels[$0] } ?? titles.chipTitle(for: tab)
    }

    /// The mark the task's title carries: the header it stands for, or, in a
    /// row with no headers, its only agent's.
    static func titleChildMark(_ lines: [Line], soleAgent: ChildMark?) -> ChildMark? {
        if let header = headerStandingForTask(lines) {
            return ChildMark(isDetached: header.isDetachedChild, starter: header.starter)
        }
        return lines.contains { if case .agentHeader = $0 { true } else { false } } ? nil : soleAgent
    }

    /// A title that appears once stays bare; one that repeats is numbered on
    /// every copy, "Chat #1", "Chat #2". Numbering only the later copies would
    /// leave "Chat" matching all of them, since the control server matches a
    /// label as a substring.
    static func distinctLabels(_ titles: [String]) -> [String] {
        let totals = titles.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        var seen: [String: Int] = [:]
        return titles.map { title in
            guard totals[title, default: 0] > 1 else { return title }
            let count = seen[title, default: 0] + 1
            seen[title] = count
            return "\(title) #\(count)"
        }
    }

    /// One agent tab of a task, with the directory it is open in.
    struct AgentGroup: Equatable {
        var header: AgentHeader
        var workspace: DirectoryGroup
        /// The agent's own Linear and pinned pull request lines, shown after
        /// its workspace lines.
        var linkLines: [Line] = []
    }

    /// What the sidebar can show for one agent tab: its working Linear
    /// issues and its pinned pull requests.
    struct LinkSet: Equatable {
        var issues: [LinkedLinearIssue] = []
        var pinned: [PullRequestReference] = []

        var isEmpty: Bool { issues.isEmpty && pinned.isEmpty }

        fileprivate var issueKeys: Set<String> { Set(issues.map { $0.identifier.uppercased() }) }

        fileprivate func hasSameItems(as other: LinkSet) -> Bool {
            issueKeys == other.issueKeys && Set(pinned) == Set(other.pinned)
        }

        fileprivate func subtracting(_ other: LinkSet) -> LinkSet {
            let keys = other.issueKeys
            return LinkSet(
                issues: issues.filter { !keys.contains($0.identifier.uppercased()) },
                pinned: pinned.filter { !other.pinned.contains($0) }
            )
        }
    }

    /// Each agent's parent index within `tabs`, nil for the tabs in `topLevel`.
    static func parentIndices(of tabs: [TaskTab], topLevel: [TaskTab]) -> [Int?] {
        let topLevelIDs = Set(topLevel.map(\.id))
        let ids = tabs.map(\.id)
        return tabs.map { tab in
            guard !topLevelIDs.contains(tab.id), let parent = tab.parentTabID else { return nil }
            return ids.firstIndex(of: parent)
        }
    }

    /// Where each agent's links show. `parents` holds each agent's parent index
    /// within `sets`, or nil for a top-level agent as `TaskStore.topLevelAgentTabs`
    /// defines it, so a detached child follows its parent like an attached one.
    ///
    /// The task level shows what every top-level agent has, which for a sole
    /// top-level agent is all of its links. With several, each also shows
    /// the links the others lack. A child session shows nothing when its
    /// links match its parent's, and its whole set otherwise. Child sessions
    /// never count toward what the top-level agents share.
    ///
    /// `depths` are the rows' header depths. A sole top-level agent whose row
    /// draws other depth-0 headers, as a detached child makes it, does not
    /// stand for the task, so its links stay under its own header.
    static func linkPlacement(
        _ sets: [LinkSet],
        parents: [Int?],
        depths: [Int] = []
    ) -> (task: LinkSet, agents: [LinkSet]) {
        let topLevel = sets.indices.filter { parents[$0] == nil }
        guard let first = topLevel.first else { return (LinkSet(), sets.map { _ in LinkSet() }) }
        var shared = sets[first]
        if topLevel.count == 1, depths.count(where: { $0 == 0 }) > 1 { shared = LinkSet() }
        for index in topLevel.dropFirst() {
            let keys = sets[index].issueKeys
            shared.issues.removeAll { !keys.contains($0.identifier.uppercased()) }
            shared.pinned.removeAll { !sets[index].pinned.contains($0) }
        }
        let agents = sets.indices.map { index -> LinkSet in
            guard let parent = parents[index] else { return sets[index].subtracting(shared) }
            return sets[index].hasSameItems(as: sets[parent]) ? LinkSet() : sets[index]
        }
        return (shared, agents)
    }

    /// Pairs the task's links and then each agent's, parents first, dropping
    /// from an agent's the issues that show above it only because a pull
    /// request there names them. An agent left with its parent's links
    /// shows none, as `linkPlacement` has it. `pair` takes an agent's index,
    /// or nil for the task's.
    static func pairedWork(
        _ placement: (task: LinkSet, agents: [LinkSet]),
        sets: [LinkSet],
        parents: [Int?],
        pair: (LinkSet, Int?) -> SidebarLinkedWork.Result
    ) -> (task: SidebarLinkedWork.Result, agents: [SidebarLinkedWork.Result]) {
        func named(_ result: SidebarLinkedWork.Result, beyond links: LinkSet) -> Set<String> {
            Set(result.issueIDs.map { $0.uppercased() }).subtracting(links.issueKeys)
        }
        let task = pair(placement.task, nil)
        let taskNamed = named(task, beyond: placement.task)
        var namedAbove: [Set<String>] = []
        var agents: [SidebarLinkedWork.Result] = []
        for index in placement.agents.indices {
            let parent = parents[index].flatMap { $0 < index ? $0 : nil }
            let inherited = parent.map { namedAbove[$0] } ?? taskNamed
            var links = placement.agents[index]
            let count = links.issues.count
            links.issues.removeAll { inherited.contains($0.identifier.uppercased()) }
            if links.issues.count < count, let parent, links.hasSameItems(as: sets[parent]) { links = LinkSet() }
            let result = pair(links, index)
            namedAbove.append(inherited.union(named(result, beyond: links)))
            agents.append(result)
        }
        return (task, agents)
    }

    /// Which checkout's pull request each scope's links pair with its issues:
    /// the task's, when every top-level agent works in one folder and the
    /// task level shows its lines; otherwise each top-level agent's own,
    /// and a child's when it works outside its parent's folder.
    /// `depths` follow `linkPlacement`: a sole top-level agent beside other
    /// headers at depth 0 shows its links under its own header.
    static func checkoutScopes(
        directories: [String?],
        parents: [Int?],
        depths: [Int] = []
    ) -> (task: String?, agents: [String?]) {
        let topLevel = directories.indices.filter { parents[$0] == nil }
        let topDirectories = Set(topLevel.map { directories[$0] })
        let sharesTaskLevel = !(topLevel.count == 1 && depths.count(where: { $0 == 0 }) > 1)
        let task = sharesTaskLevel && topDirectories.count == 1 ? topDirectories.first ?? nil : nil
        let agents = directories.indices.map { index -> String? in
            guard let parent = parents[index] else { return task == nil ? directories[index] : nil }
            return directories[index] == directories[parent] ? nil : directories[index]
        }
        return (task, agents)
    }

    /// For each agent, whether its folder's pull request shows in the links
    /// rather than in its directory lines: shown by the task's links, by its
    /// own, or by its parent's in the same folder, whose line it would
    /// otherwise repeat.
    static func pullRequestInLinks(
        directories: [String?],
        parents: [Int?],
        task: Set<String>,
        agents: [Set<String>]
    ) -> [Bool] {
        var result: [Bool] = []
        for index in directories.indices {
            guard let directory = directories[index] else {
                result.append(false)
                continue
            }
            let inherited = parents[index].map { $0 < result.count && directories[$0] == directory && result[$0] } ?? false
            result.append(task.contains(directory) || agents[index].contains(directory) || inherited)
        }
        return result
    }

    /// The agent's status is the trailing badge's job, so it takes no line of
    /// its own.
    static func lines(groups: [DirectoryGroup]) -> [Line] {
        groups.flatMap(lines(for:))
    }

    /// One kind of line a directory contributes.
    enum Attribute: CaseIterable {
        case project, branch, pullRequest
    }

    static func attribute(of line: Line) -> Attribute? {
        switch line {
        case .project: .project
        case .branch: .branch
        case .pullRequest: .pullRequest
        default: nil
        }
    }

    /// `agents` come in `TaskStore.nestedByParent` order, each header's
    /// `depth` saying how far it nests.
    ///
    /// With several top-level agents, each takes a header, and a shared
    /// attribute, absence included, shows once at the task level, where a
    /// one-agent row shows it; the rest show under each agent's header. A
    /// sole top-level agent with children is the task, so its header
    /// `standsForTask`: its group opens straight onto its lines, and its
    /// children nest inside it as they would under a drawn header. The
    /// project is shared when every top-level agent's reads the same. A branch or pull request is shared only when
    /// every one is also in the same folder: two clones on one branch are
    /// still two checkouts, and a shared branch above per-agent projects
    /// would sit outside its header. `taskLines` follow the shared lines,
    /// before the first header, except under a sole top-level agent: the task
    /// is that agent, so they follow its own lines inside its group.
    ///
    /// A child session shows only the lines that differ from its parent's,
    /// by `lines(of:differingFrom:)`. A tab in `activity` gets an
    /// `.activity` line after its header's own lines.
    static func lines(agents: [AgentGroup], taskLines: [Line] = [], activity: Set<UUID> = []) -> [Line] {
        let perAgent = agents.map { lines(for: $0.workspace) }
        let parents = parentIndices(depths: agents.map(\.header.depth))
        let topLevel = agents.indices.filter { parents[$0] == nil }
        let shared = topLevel.count > 1
            ? sharedAttributes(topLevel.map { (agents[$0].workspace, perAgent[$0]) }) : []
        func isShared(_ line: Line) -> Bool {
            attribute(of: line).map(shared.contains) ?? false
        }
        let parentTakesTaskLines = topLevel.count == 1 && agents.count > 1
        var lines = (topLevel.first.map { perAgent[$0] } ?? []).filter(isShared)
            + (parentTakesTaskLines ? [] : taskLines)
        for index in agents.indices {
            var header = agents[index].header
            let shown: [Line]
            if let parent = parents[index] {
                header.parentLabel = agents[parent].header.label
                shown = Self.lines(of: agents[index].workspace, differingFrom: agents[parent].workspace)
            } else {
                header.standsForTask = parentTakesTaskLines
                shown = perAgent[index].filter { !isShared($0) }
            }
            lines.append(.agentHeader(header))
            lines.append(contentsOf: shown)
            if parentTakesTaskLines, parents[index] == nil { lines.append(contentsOf: taskLines) }
            lines.append(contentsOf: agents[index].linkLines)
            if activity.contains(header.tabID) { lines.append(.activity(tabID: header.tabID)) }
        }
        return lines
    }

    /// For each depth, the index of the nearest earlier one a level up.
    private static func parentIndices(depths: [Int]) -> [Int?] {
        var open: [(index: Int, depth: Int)] = []
        return depths.indices.map { index in
            open.removeAll { $0.depth >= depths[index] }
            let parent = open.last { $0.depth == depths[index] - 1 }?.index
            open.append((index, depths[index]))
            return parent
        }
    }

    private static func sharedAttributes(_ agents: [(workspace: DirectoryGroup, lines: [Line])]) -> Set<Attribute> {
        func readsTheSameEverywhere(_ attribute: Attribute) -> Bool {
            let values = agents.map { $0.lines.first { self.attribute(of: $0) == attribute } }
            return values.allSatisfy { $0 == values.first }
        }
        let sharesProject = readsTheSameEverywhere(.project)
        let sharesFolder = sharesProject && Set(agents.map(\.workspace.directory)).count <= 1
        return Set(Attribute.allCases.filter { attribute in
            switch attribute {
            case .project: sharesProject
            case .branch, .pullRequest: sharesFolder && readsTheSameEverywhere(attribute)
            }
        })
    }

    /// A child's lines, less the ones its parent already shows: the project
    /// when it reads the same, and the branch and pull request when they also
    /// sit in the same folder.
    static func lines(of child: DirectoryGroup, differingFrom parent: DirectoryGroup) -> [Line] {
        let parentLines = lines(for: parent)
        let sameFolder = child.directory == parent.directory
        return lines(for: child).filter { line in
            switch attribute(of: line) {
            case .project: !parentLines.contains(line)
            case .branch, .pullRequest: !(sameFolder && parentLines.contains(line))
            case nil: true
            }
        }
    }

    /// `lines` keeping the first `count` drawn headers, plus the header of
    /// `keptTabID` and every header above it, so a kept child never loses
    /// its parent. A header's own lines travel with it, and a header that
    /// `standsForTask` is always kept.
    static func lines(
        _ lines: [Line],
        keepingHeaders count: Int,
        alsoKeeping keptTabID: UUID? = nil
    ) -> (lines: [Line], hiddenTabIDs: [UUID]) {
        let starts = lines.indices.filter { if case .agentHeader = lines[$0] { true } else { false } }
        guard let first = starts.first else { return (lines, []) }
        let headers = starts.map { index -> AgentHeader in
            guard case .agentHeader(let header) = lines[index] else { preconditionFailure() }
            return header
        }
        let drawn = headers.indices.filter { !headers[$0].standsForTask }
        var kept = Set(headers.indices.filter { headers[$0].standsForTask } + drawn.prefix(count))
        if let keptIndex = headers.firstIndex(where: { $0.tabID == keptTabID }), !kept.contains(keptIndex) {
            kept.insert(keptIndex)
            var depth = headers[keptIndex].depth
            for index in headers.indices[..<keptIndex].reversed() where headers[index].depth < depth {
                kept.insert(index)
                depth = headers[index].depth
            }
        }
        var result = Array(lines[..<first])
        for (group, start) in starts.enumerated() where kept.contains(group) {
            let end = group + 1 < starts.count ? starts[group + 1] : lines.endIndex
            result.append(contentsOf: lines[start..<end])
        }
        return (result, headers.indices.filter { !kept.contains($0) }.map { headers[$0].tabID })
    }

    /// Only the headers a row draws.
    static func headerCount(_ lines: [Line]) -> Int {
        lines.count { if case .agentHeader(let header) = $0 { !header.standsForTask } else { false } }
    }

    static func isDrawn(_ line: Line) -> Bool {
        if case .agentHeader(let header) = line { !header.standsForTask } else { true }
    }

    /// The header the task's title stands in for, which the row never draws.
    static func headerStandingForTask(_ lines: [Line]) -> AgentHeader? {
        for line in lines {
            if case .agentHeader(let header) = line, header.standsForTask { return header }
        }
        return nil
    }

    /// Project first: it is the header the branch and pull request under it
    /// belong to, and it is labelled even when the task has only one.
    static func lines(for group: DirectoryGroup) -> [Line] {
        var lines: [Line] = []
        if let header = projectName(for: group) { lines.append(.project(header)) }
        if let branch = group.branch, !branch.isEmpty {
            lines.append(.branch(
                branch,
                isWorktree: group.checkout?.isWorktree ?? false,
                accompaniedBy: group.pullRequest.flatMap(branchCompanion)
            ))
        }
        if let pullRequest = group.pullRequest, !group.pullRequestInLinks, showsPullRequestLine(pullRequest) {
            lines.append(.pullRequest(directory: group.directory, state: pullRequest))
        }
        return lines
    }

    /// The word standing in for an issue's state when there is none to show.
    /// Offline must never read as "no such issue", so each failure has its own.
    static func linearStatusWord(_ state: LinearIssueFetchState?) -> String? {
        switch state {
        case .issue, .stale, nil: nil
        case .loading: "loading"
        case .notFound: "not found"
        case .noWorkspace: "no workspace"
        case .failed: "offline"
        case .unauthorized: "key rejected"
        case .rateLimited: "rate limited"
        }
    }

    /// Each agent tab's folder, in tab order, nil where none resolves. When
    /// no agent tab has a folder, every one takes `taskDirectory`, which may
    /// come from any tab. When some do, a folderless one takes only
    /// `savedAgentDirectory`, a folder an agent tab saved: a terminal's folder
    /// follows `cd`, which must not move an agent's lines.
    static func agentTabDirectories(
        _ directories: [String?],
        savedAgentDirectory: String?,
        taskDirectory: String?
    ) -> [String?] {
        let anyHasFolder = directories.contains { nonEmpty($0) != nil }
        let fallback = anyHasFolder ? savedAgentDirectory : taskDirectory
        return directories.map { nonEmpty($0) ?? nonEmpty(fallback) }
    }

    /// The distinct directories a task shows a group for, in the order its
    /// agent tabs report them. Two tabs in one folder are one group; a task
    /// whose agent tabs have no folder falls back to `fallbackDirectory`.
    static func distinctDirectories(
        agentTabDirectories: [String?],
        fallbackDirectory: String?
    ) -> [String] {
        var seen: Set<String> = []
        var directories: [String] = []
        for directory in agentTabDirectories.compactMap(nonEmpty) where seen.insert(directory).inserted {
            directories.append(directory)
        }
        if directories.isEmpty, let fallbackDirectory = nonEmpty(fallbackDirectory) {
            directories = [fallbackDirectory]
        }
        return directories
    }

    private static func nonEmpty(_ directory: String?) -> String? {
        guard let directory, !directory.isEmpty else { return nil }
        return directory
    }

    /// Drawing nothing and taking no row are separate facts: these states keep
    /// their glyphs for the accessibility label, but a row holding one faint
    /// mark reads as dead space, so they take none. `.timedOut` and `.failed`
    /// stay — an offline Plume must not look like a repository with no pull
    /// requests.
    static func showsPullRequestLine(_ state: PullRequestFetchState) -> Bool {
        switch state {
        case .forgeUnsupported, .noPR, .localOnly, .loading: false
        default: !PullRequestChipContent.glyphs(for: state).isEmpty
        }
    }

    /// A branch with no upstream is a fact about the branch, so it rides on
    /// the branch line rather than vanishing with the pull request row. The
    /// other hidden states say nothing a branch name does not already.
    static func branchCompanion(_ state: PullRequestFetchState) -> PullRequestFetchState? {
        state == .localOnly ? state : nil
    }

    /// The project every worktree of a repository shares, so two tasks in two
    /// worktrees read as the same project rather than as two unrelated
    /// folders. Falls back to the folder's own name until the lookup lands,
    /// and for a directory that is not a repository at all.
    static func projectName(for group: DirectoryGroup) -> String? {
        group.checkout?.projectName ?? directoryName(group.directory)
    }

    static func directoryName(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? nil : name
    }

    /// For each line, the label of the agent header it sits under. Lines
    /// that belong to the task, not to a header, have none.
    static func owningAgentLabels(_ lines: [Line]) -> [String?] {
        var owner: String?
        return lines.map { line in
            switch line {
            case .agentHeader(let header):
                owner = header.label
                return nil
            case .project, .branch, .pullRequest, .linearIssue, .pinnedPullRequest, .linkedPullRequest:
                return owner
            default:
                return nil
            }
        }
    }

    /// For each line, what its text belongs to, so a line that shifts into
    /// another's place changes its text without a wipe. A header is its tab,
    /// an issue its identifier and a pull request itself; any other line is
    /// the agent above it, its kind, and how many of that kind came before it
    /// in that agent's group.
    static func wipeKeys(_ lines: [Line]) -> [String] {
        var owner = "task"
        var seen: [String: Int] = [:]
        return lines.map { line in
            let kind: String
            switch line {
            case .agentHeader(let header):
                owner = header.tabID.uuidString
                return "agent \(owner)"
            case .linearIssue(let identifier, _, _, _):
                return owner == "task" ? "linear \(identifier)" : "linear \(owner) \(identifier)"
            case .linkedPullRequest(let item, _, _):
                return owner == "task" ? "request \(item.id)" : "request \(owner) \(item.id)"
            case .pinnedPullRequest(let reference, _):
                return owner == "task" ? "pinned \(reference.id)" : "pinned \(owner) \(reference.id)"
            case .pullRequest(_, .pullRequest(let pullRequest)):
                return "pullRequest \(pullRequest.url ?? "#\(pullRequest.number)")"
            case .text: kind = "text"
            case .project: kind = "project"
            case .branch: kind = "branch"
            case .pullRequest: kind = "pullRequest"
            case .linkOverflow: kind = "linkOverflow"
            case .activity: kind = "activity"
            }
            let slot = "\(owner) \(kind)"
            let ordinal = seen[slot, default: 0]
            seen[slot] = ordinal + 1
            return "\(slot) \(ordinal)"
        }
    }

    /// For each line, an identity that outlives its place in the row and what
    /// it says, so the row can tell an arriving line from a changed one.
    static func lineIDs(_ lines: [Line]) -> [String] {
        var seen: [String: Int] = [:]
        return wipeKeys(lines).map { key in
            let repeats = seen[key, default: 0]
            seen[key] = repeats + 1
            return repeats == 0 ? key : "\(key) repeat \(repeats)"
        }
    }

    /// The forge mark tucked behind an issue's status glyph.
    static func forgeMark(_ line: Line) -> ForgeKind? {
        let forge: ForgeKind? = switch line {
        case .linearIssue(_, _, let requests, _): requests.first.map { $0.forge ?? .github }
        default: nil
        }
        return forge?.markImageName == nil ? nil : forge
    }

    /// What leads a pull request's line outside a stack, where its status
    /// sits beside the title. A stack's line has its status as its node.
    static func requestLead(_ line: Line, forgeForDirectory: (String?) -> ForgeKind? = { _ in nil }) -> LinkedLineLook.RequestLead? {
        switch line {
        case .linkedPullRequest(let item, _, nil): LinkedLineLook.RequestLead(forge: item.forge)
        case .pinnedPullRequest(let reference, _): LinkedLineLook.RequestLead(forge: reference.forge)
        case .pullRequest(let directory, .pullRequest(let pull)): LinkedLineLook.RequestLead(forge: forgeForDirectory(directory) ?? .forRequestURL(pull.url))
        default: nil
        }
    }

    /// Whether each line leaves room for a forge mark: a line beside one that
    /// has it does, so their titles share an edge.
    static func reservesForgeMark(_ lines: [Line]) -> [Bool] {
        func isLinked(_ line: Line) -> Bool {
            switch line {
            case .linearIssue, .linkedPullRequest, .pinnedPullRequest, .linkOverflow, .pullRequest(_, .pullRequest): true
            default: false
            }
        }
        var result = lines.map { _ in false }
        for run in lines.indices.split(whereSeparator: { !isLinked(lines[$0]) }) where run.contains(where: { forgeMark(lines[$0]) != nil }) {
            for index in run { result[index] = true }
        }
        return result
    }

    /// For each line, the agent groups it sits in, outermost first, each named
    /// by its header's index. A child's group sits inside its parent's, so the
    /// parent's group runs on past its children. Lines above the first header
    /// sit in none.
    static func agentGroupNesting(_ lines: [Line]) -> [[Int]] {
        var open: [(index: Int, depth: Int)] = []
        return lines.indices.map { index in
            switch lines[index] {
            case .agentHeader(let header):
                open.removeAll { $0.depth >= header.depth }
                open.append((index, header.depth))
            case .project, .branch, .pullRequest, .activity,
                 .linearIssue, .linkedPullRequest, .pinnedPullRequest, .linkOverflow:
                break
            default:
                open = []
            }
            return open.map(\.index)
        }
    }

    /// For each line, the agent tab a click on it selects: its innermost
    /// group's, since a child's lines sit inside its parent's group too.
    static func agentTabTargets(_ lines: [Line], nesting: [[Int]]) -> [UUID?] {
        nesting.map { groups in groups.last.flatMap { agentTabID(ofGroup: $0, in: lines) } }
    }

    /// The group headed by the task's focused tab, if an agent header shows it.
    static func focusedAgentGroup(_ lines: [Line], focusedTabID: UUID?) -> Int? {
        guard let focusedTabID else { return nil }
        return lines.indices.first { agentTabID(ofGroup: $0, in: lines) == focusedTabID }
    }

    /// A selected agent with a header of its own takes the wash; one whose
    /// header stands for the task leaves it on the whole row.
    static func washedAgentGroup(_ lines: [Line], focused: Int?) -> Int? {
        guard let focused, lines.indices.contains(focused),
              case .agentHeader(let header) = lines[focused], !header.standsForTask
        else { return nil }
        return focused
    }

    /// The innermost group under the pointer. Moving between two lines can
    /// briefly hover both; the deeper group wins, then the later one.
    static func hoveredAgentGroup(hoveredLines: Set<Int>, nesting: [[Int]]) -> Int? {
        hoveredLines
            .compactMap { nesting.indices.contains($0) ? nesting[$0] : nil }
            .compactMap { groups in groups.last.map { (depth: groups.count, group: $0) } }
            .max { ($0.depth, $0.group) < ($1.depth, $1.group) }?
            .group
    }

    private static func agentTabID(ofGroup index: Int, in lines: [Line]) -> UUID? {
        guard lines.indices.contains(index), case .agentHeader(let header) = lines[index] else { return nil }
        return header.tabID
    }

    /// The control-server label for a directory line: the text it shows.
    static func controlLabel(_ line: Line, forge: ForgeKind? = nil) -> String? {
        switch line {
        case .project(let name): name
        case .branch(let branch, _, _): branch
        case .pullRequest(_, let state): PullRequestChipContent.accessibilityText(for: state, forge: forge)
        default: nil
        }
    }

    /// The control-server value for a directory line: what tells two lines
    /// with the same text apart.
    static func controlValue(_ line: Line, owner: String?) -> String? {
        var parts = [owner.map { "agent: \($0)" }]
        switch line {
        case .branch(_, let isWorktree, let companion):
            parts.append(isWorktree ? "worktree" : nil)
            parts.append(companion.flatMap { PullRequestChipContent.accessibilityText(for: $0, forge: ForgeKind.none) })
        case .pullRequest(let directory, _):
            parts.append(directory.map { "directory: \($0)" })
        default:
            break
        }
        let value = parts.compactMap { $0 }.joined(separator: "; ")
        return value.isEmpty ? nil : value
    }

    private static func pinnedRequestAccessibilityText(
        _ reference: PullRequestReference,
        detail: LinkedPullRequestStore.Detail?
    ) -> String {
        let kind = reference.forge == .gitlab ? "Merge request" : "Pull request"
        let label = "\(kind) \(reference.number)"
        if case .pullRequest(let pull) = detail { return "\(label), \(pull.title)" }
        return label
    }

    private static func linearIssueAccessibilityText(_ identifier: String, state: LinearIssueFetchState?) -> String {
        if let issue = state?.issue { return "Linear \(identifier), \(issue.stateName), \(issue.title)" }
        if let word = linearStatusWord(state) { return "Linear \(identifier), \(word)" }
        return "Linear \(identifier)"
    }

    private static func stackAccessibilityText(_ place: SidebarStackPlace?) -> [String] {
        guard let place else { return [] }
        return ["in a stack"] + (place.isCurrent ? ["checked out"] : [])
    }

    static func accessibilityText(_ line: Line, forgeForDirectory: (String?) -> ForgeKind? = { _ in nil }) -> String? {
        switch line {
        case .text(let text): text
        case .agentHeader(let header):
            // The row's own label names the starter of a header it stands for.
            header.standsForTask ? nil : ([header.provider?.displayName, header.title, header.starter?.accessibilityText, header.statusText])
                .compactMap { $0 }
                .joined(separator: ", ")
        case .project(let name): name
        case .branch(let branch, let isWorktree, let companion):
            [isWorktree ? "worktree" : nil, branch,
             companion.flatMap { PullRequestChipContent.accessibilityText(for: $0, forge: ForgeKind.none) }]
                .compactMap { $0 }.joined(separator: " ")
        case .pullRequest(let directory, let state):
            PullRequestChipContent.accessibilityText(for: state, forge: forgeForDirectory(directory))
        case .linearIssue(let identifier, let state, let requests, let place):
            ([linearIssueAccessibilityText(identifier, state: state)]
                + stackAccessibilityText(place)
                + requests.map { request in
                    [request.numberLabel, request.summary.map(PullRequestRowContent.accessibilityText), request.isCurrent ? "checked out" : nil]
                        .compactMap { $0 }.joined(separator: " ")
                })
                .joined(separator: ", ")
        case .linkedPullRequest(let item, let issues, let place):
            ([
                (item.forge == .gitlab ? "Merge request" : "Pull request") + " \(item.number)",
                item.summary?.title,
                item.summary.map(PullRequestRowContent.accessibilityText),
            ].compactMap { $0 }
                + (issues.isEmpty ? [] : ["for " + issues.map(\.identifier).joined(separator: " and ")])
                + stackAccessibilityText(place))
                .joined(separator: ", ")
        case .pinnedPullRequest(let reference, let detail):
            pinnedRequestAccessibilityText(reference, detail: detail)
        case .linkOverflow(let count): "\(count) more linked item\(count == 1 ? "" : "s")"
        // The row's label speaks for every tab's activity at once.
        case .activity: nil
        }
    }
}
