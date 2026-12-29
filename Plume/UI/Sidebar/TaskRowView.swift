import SwiftData
import SwiftUI

struct TaskRowView: View {
    @Bindable var task: WorkTask
    var isSelected = false
    let showsAgentProviders: Bool
    var onSelect: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.theme) private var theme
    /// What this row currently holds watches on, so a directory leaving the
    /// set releases the watch it took rather than whatever the task points at
    /// now.
    @State private var watched = DirectoryWatchSet()
    /// IDs of the detail lines under the pointer. A set, not one line,
    /// so moving between two lines of a group never drops its hover when the
    /// exit lands after the enter.
    @State private var hoveredLines: Set<String> = []
    @State private var isHoveringCapToggle = false
    /// The last change to the row's lines, which their animations run to the end by.
    @State private var lineChange = RowLineChange()
    @State private var lineChangeBegan: Date?
    /// Whether the left button is down over the hovered group.
    @State private var isPressingGroup = false
    @State private var pressMonitor = AgentGroupPressMonitor()
    @State private var showsAllAgents = false

    private var appearance: SidebarTaskAppearance {
        SidebarTaskAppearance(task: task, settings: .shared)
    }

    static let inactiveTintOpacity = 0.7
    fileprivate static func tintOpacity(isInactive: Bool) -> Double { isInactive ? inactiveTintOpacity : 1 }

    /// Live status once the engine knows the task; the persisted snapshot
    /// covers the window before any agent has run this launch. Aggregates
    /// every tab, so a `body` reads it once.
    static func liveStatus(of task: WorkTask) -> TaskStatus {
        let live = StatusEngine.shared.status(forTask: task.id, tabIDs: task.liveTabs.map(\.id))
        return live == .notStarted ? task.lastStatus.afterRelaunch : live
    }

    /// A task that hasn't started, or that a relaunch resumed mid-turn
    /// (`TaskStatus.afterRelaunch` maps those to `.notStarted`). An interrupted
    /// task has real content the user stopped on purpose, so it stays at full
    /// strength. Status comes only from agents, so a task of plain terminals
    /// never dims.
    static func isInactive(status: TaskStatus, tabKinds: [TabKind]) -> Bool {
        tabKinds.contains(.agent) && status == .notStarted
    }

    /// Every distinct directory the task's agent tabs are open in, which is
    /// what the row watches. A terminal's cwd follows `cd`, so including
    /// terminal tabs would make the list shift as the user moves around a
    /// shell.
    private var directories: [String] {
        task.agentDirectories
    }

    private func group(for directory: String) -> TaskRowDetails.DirectoryGroup {
        TaskRowDetails.DirectoryGroup(
            directory: directory,
            branch: branch(for: directory),
            pullRequest: PullRequestStore.shared.state(for: directory),
            checkout: CheckoutFactsStore.shared.facts(for: directory)
        )
    }

    /// Folders come from the rule `directories` uses, so every group's
    /// directory is one the row watches.
    private func agentGroups(
        for nested: [(item: TaskTab, depth: Int)],
        directories: [String?],
        linkLines: [[TaskRowDetails.Line]],
        pullRequestInLinks: [Bool]
    ) -> [TaskRowDetails.AgentGroup] {
        let tabs = nested.map(\.item)
        let titles = tabs.map { TitleStore.shared.chipTitle(for: $0) }
        let labels = TaskRowDetails.distinctLabels(titles)
        var groupsByDirectory: [String: TaskRowDetails.DirectoryGroup] = [:]
        return tabs.indices.map { index in
            let tab = tabs[index]
            var workspace: TaskRowDetails.DirectoryGroup
            if let directory = directories[index] {
                workspace = groupsByDirectory[directory] ?? group(for: directory)
                groupsByDirectory[directory] = workspace
            } else {
                workspace = TaskRowDetails.DirectoryGroup(directory: nil)
            }
            workspace.pullRequestInLinks = pullRequestInLinks[index]
            return TaskRowDetails.AgentGroup(
                header: header(for: tab, title: titles[index], label: labels[index], depth: nested[index].depth),
                workspace: workspace,
                linkLines: linkLines[index]
            )
        }
    }

    private func header(for tab: TaskTab, title: String, label: String, depth: Int) -> TaskRowDetails.AgentHeader {
        let status = Self.status(of: tab)
        let held = DeviceLeaseStore.shared.leases(ownedBy: [tab.id])
        let mark = TaskRowDetails.childMark(of: tab)
        return TaskRowDetails.AgentHeader(
            tabID: tab.id,
            title: title,
            label: label,
            provider: showsAgentProviders ? tab.provider : nil,
            status: status,
            isUnread: UnreadStore.showsUnread(
                taskStatus: status,
                hasUnreadTab: UnreadStore.shared.isUnread(tabID: tab.id)
            ),
            depth: depth,
            isRemotelyControlled: Self.isRemoteControlled(tabIDs: [tab.id]),
            isDetachedChild: mark.isDetached,
            starter: mark.starter,
            heldDevices: held.isEmpty ? nil : DeviceLeaseStore.summary(held)
        )
    }

    static func status(of tab: TaskTab) -> TaskStatus {
        let live = StatusEngine.shared.status(forTab: tab.id)
        return live == .notStarted ? tab.lastStatus.afterRelaunch : live
    }

    private func branch(for directory: String) -> String? {
        task.displayedBranch(in: directory)
    }

    private var showsLinear: Bool {
        AppSettings.shared.showsLinearIssues && LinearStore.shared.isConfigured
    }

    private var showsPullRequests: Bool {
        AppSettings.shared.showsPullRequestStatus
    }

    /// Each watched directory's pull request and stack, as the links pair them.
    private func checkouts() -> [String: SidebarLinkedWork.Checkout] {
        var checkouts: [String: SidebarLinkedWork.Checkout] = [:]
        for directory in directories {
            let state = PullRequestStore.shared.state(for: directory)
            let pullRequest = showsPullRequests ? InfoPaneFacts.branchPullRequest(directory: directory) : nil
            checkouts[directory] = SidebarLinkedWork.Checkout(
                directory: directory,
                pullRequest: pullRequest,
                stack: showsPullRequests ? InfoPaneFacts.stack(directory: directory, branch: pullRequest, showsPullRequests: true) : nil,
                branch: branch(for: directory),
                isLoading: state == nil || state == .loading
                    || (showsPullRequests && StackStore.shared.awaitsStackPullRequests(for: directory))
            )
        }
        return checkouts
    }

    private func pinnedDetail(_ reference: PullRequestReference) -> LinkedPullRequestStore.Detail? {
        LinkedPullRequestStore.shared.detail(for: reference)
    }

    /// Each agent tab's working issues and pinned pull requests. The issues
    /// its pull requests name come in where `SidebarLinkedWork.lines` pairs
    /// them.
    private func linkSets(of nestedAgentTabs: [(item: TaskTab, depth: Int)]) -> [TaskRowDetails.LinkSet] {
        func linkSet(_ links: () -> [LinkedLinearIssue], pinned: [PullRequestReference]) -> TaskRowDetails.LinkSet {
            guard showsLinear else { return TaskRowDetails.LinkSet(pinned: pinned) }
            return TaskRowDetails.LinkSet(issues: links().filter { $0.role == .working }, pinned: pinned)
        }
        guard !nestedAgentTabs.isEmpty else {
            return [linkSet(
                { LinearStore.shared.legacyLinks(for: task) },
                pinned: showsPullRequests ? TaskStore.legacyPinnedPullRequests(of: task) : []
            )]
        }
        return nestedAgentTabs.map { nested in
            linkSet(
                { LinearStore.shared.links(for: nested.item, in: task) },
                pinned: showsPullRequests ? TaskStore.pinnedPullRequests(of: nested.item) : []
            )
        }
    }

    private func linkedWork(
        _ links: TaskRowDetails.LinkSet,
        in scope: [String?],
        checkouts: [String: SidebarLinkedWork.Checkout],
        repositories: [String]
    ) -> SidebarLinkedWork.Result {
        let scoped = Set(scope.compactMap { $0 })
        return SidebarLinkedWork.lines(
            issues: links.issues,
            states: { LinearStore.shared.state(for: $0) },
            pinned: links.pinned,
            details: pinnedDetail,
            checkouts: directories.filter(scoped.contains).compactMap { checkouts[$0] },
            otherCheckouts: directories.filter { !scoped.contains($0) }.compactMap { checkouts[$0] },
            teamKeys: showsLinear ? LinearStore.shared.teamKeys(forRepositories: repositories) : []
        )
    }

    private func detailLines(
        nestedAgentTabs: [(item: TaskTab, depth: Int)],
        links: [TaskRowDetails.LinkSet],
        checkouts: [String: SidebarLinkedWork.Checkout]
    ) -> (lines: [TaskRowDetails.Line], issueIDs: Set<String>) {
        let tabs = nestedAgentTabs.map(\.item)
        let topLevel = TaskStore.topLevelAgentTabs(of: task)
        let parents = TaskRowDetails.parentIndices(of: tabs, topLevel: topLevel)
        let placement = nestedAgentTabs.isEmpty
            ? (task: links.first ?? TaskRowDetails.LinkSet(), agents: [])
            : TaskRowDetails.linkPlacement(links, parents: parents, depths: nestedAgentTabs.map(\.depth))
        if nestedAgentTabs.count <= 1 {
            let work = linkedWork(
                placement.task,
                in: directories,
                checkouts: checkouts,
                repositories: tabs.first.map(LinearStore.scopeRepositories(of:)) ?? task.tabRepositories
            )
            let groups = directories.map { directory in
                var group = group(for: directory)
                group.pullRequestInLinks = work.shownDirectories.contains(directory)
                return group
            }
            return (TaskRowDetails.lines(groups: groups) + work.lines, work.issueIDs)
        }
        let tabDirectories = task.agentTabDirectories(of: tabs)
        let scopes = TaskRowDetails.checkoutScopes(
            directories: tabDirectories,
            parents: parents,
            depths: nestedAgentTabs.map(\.depth)
        )
        let (taskWork, agentWork) = TaskRowDetails.pairedWork(placement, sets: links, parents: parents) { links, agent in
            linkedWork(
                links,
                in: [agent.map { scopes.agents[$0] } ?? scopes.task],
                checkouts: checkouts,
                repositories: (agent.map { [tabs[$0]] } ?? topLevel).flatMap(LinearStore.scopeRepositories(of:))
            )
        }
        let agents = agentGroups(
            for: nestedAgentTabs,
            directories: tabDirectories,
            linkLines: agentWork.map(\.lines),
            pullRequestInLinks: TaskRowDetails.pullRequestInLinks(
                directories: tabDirectories,
                parents: parents,
                task: taskWork.shownDirectories,
                agents: agentWork.map(\.shownDirectories)
            )
        )
        let lines = TaskRowDetails.lines(
            agents: agents,
            taskLines: taskWork.lines,
            activity: Set(tabs.map(\.id).filter { TaskActivityRow.hasActivity(tabIDs: [$0]) })
        )
        return (lines, agentWork.reduce(taskWork.issueIDs) { $0.union($1.issueIDs) })
    }

    private func linkedLooks(_ lines: [TaskRowDetails.Line]) -> [LinkedLineLook] {
        let reserves = TaskRowDetails.reservesForgeMark(lines)
        return lines.indices.map { index in
            LinkedLineLook(
                stack: lines[index].stackPlace,
                mark: TaskRowDetails.forgeMark(lines[index]),
                reservesMark: reserves[index],
                requestLead: TaskRowDetails.requestLead(lines[index], forgeForDirectory: PullRequestStore.shared.forge(for:))
            )
        }
    }

    private struct DrawnLine: Identifiable {
        let id: String
        let index: Int
        let line: TaskRowDetails.Line
    }

    private func nextLineChange(to slots: [String]) -> RowLineChange {
        lineChange.next(to: slots, elapsed: lineChangeBegan.map { Date.now.timeIntervalSince($0) })
    }

    /// Each line, and each chip row under one, so lines slide for both.
    private func drawnRowIDs(_ lines: [DrawnLine]) -> [String] {
        lines.flatMap { $0.line.hasChipRow ? [$0.id, "\($0.id) chips"] : [$0.id] }
    }

    /// The remote-control and device icons of a task with one agent tab. Its
    /// project header repeats per directory, and the icons belong to the task
    /// rather than to any one of them, so they ride on the first, or on the
    /// title when there is no project line. With several agent tabs, each
    /// header carries its own tab's icons instead, except a header that
    /// stands for the task: its icons ride on its group's first line when
    /// that is a project line, and on the title otherwise.
    private struct ProjectLineIcons {
        var lineIndex: Int?
        var isRemoteControlled: Bool
        var heldDevices: [DeviceLease]
    }

    private func projectLineIcons(in lines: [TaskRowDetails.Line], agentTabIDs: [UUID]) -> ProjectLineIcons {
        ProjectLineIcons(
            lineIndex: lines.firstIndex { if case .project = $0 { true } else { false } },
            isRemoteControlled: Self.isRemoteControlled(tabIDs: agentTabIDs),
            heldDevices: DeviceLeaseStore.shared.leases(ownedBy: task.orderedLiveTabs.map(\.id))
        )
    }

    private func taskAgentIcons(in lines: [TaskRowDetails.Line]) -> ProjectLineIcons? {
        guard let start = lines.firstIndex(where: { !TaskRowDetails.isDrawn($0) }),
              case .agentHeader(let header) = lines[start]
        else { return nil }
        let next = lines.index(after: start)
        let startsWithProject = if lines.indices.contains(next), case .project = lines[next] { true } else { false }
        return ProjectLineIcons(
            lineIndex: startsWithProject ? next : nil,
            isRemoteControlled: header.isRemotelyControlled,
            heldDevices: DeviceLeaseStore.shared.leases(ownedBy: [header.tabID])
        )
    }

    /// With several agent tabs, a lease owned by a terminal or device tab
    /// belongs to no header, so it shows beside the task's title.
    private func taskLevelHeldDevices() -> [DeviceLease] {
        DeviceLeaseStore.shared.leases(ownedBy: task.orderedLiveTabs.filter { $0.kind != .agent }.map(\.id))
    }

    private func titleHeldDevices(_ held: [DeviceLease]) -> String? {
        held.isEmpty ? nil : DeviceLeaseStore.summary(held)
    }

    /// Whether any of these tabs can be driven from elsewhere. Only the
    /// headless transport carries the bridge; a terminal tab's own TUI serves
    /// `/rc` itself.
    private static func isRemoteControlled(tabIDs: [UUID]) -> Bool {
        tabIDs.contains { AgentSessionManager.shared.existingSession(for: $0)?.isRemotelyControlled == true }
    }

    var body: some View {
        let status = Self.liveStatus(of: task)
        let isInactive = Self.isInactive(status: status, tabKinds: task.liveTabs.map(\.kind))
        let isUnread = Self.isUnread(task, status: status)
        let nestedAgentTabs = TaskStore.nestedAgentTabs(of: task)
        let titleProvider = showsAgentProviders ? TaskRowDetails.titleProvider(in: nestedAgentTabs) : nil
        let agentTabIDs = nestedAgentTabs.map(\.item.id)
        let progress = sidebarProgress
        let hasSeveralAgents = agentTabIDs.count > 1
        let checkouts = checkouts()
        let links = linkSets(of: nestedAgentTabs)
        let details = detailLines(nestedAgentTabs: nestedAgentTabs, links: links, checkouts: checkouts)
        let working = Set(links.flatMap(\.issues).map(\.identifier)).union(details.issueIDs)
        let pinned = Self.distinct(links.flatMap(\.pinned))
        let allLines = details.lines
        let folded = AgentRowCap.fold(allLines, isExpanded: showsAllAgents, focusedTabID: focusedAgentTabID)
        let cap = folded.layout
        let rawLines = folded.lines
        let lineIDs = TaskRowDetails.lineIDs(rawLines)
        let lines = rawLines.indices.map { DrawnLine(id: lineIDs[$0], index: $0, line: rawLines[$0]) }
        let badgeLineCount = Self.badgeLineCount(of: rawLines)
        let icons = hasSeveralAgents ? taskAgentIcons(in: rawLines) : projectLineIcons(in: rawLines, agentTabIDs: agentTabIDs)
        let titleIcons = icons?.lineIndex == nil ? icons : nil
        let firstDrawnLine = rawLines.firstIndex(where: TaskRowDetails.isDrawn)
        let owners = TaskRowDetails.owningAgentLabels(rawLines)
        let wipeKeys = TaskRowDetails.wipeKeys(rawLines)
        let looks = linkedLooks(rawLines)
        let nesting = TaskRowDetails.agentGroupNesting(rawLines)
        let focused = hasSeveralAgents && isSelected
            ? TaskRowDetails.focusedAgentGroup(rawLines, focusedTabID: task.selectedTabID) : nil
        let hoveredIndices = Set(lineIDs.indices.filter { hoveredLines.contains(lineIDs[$0]) })
        let hovered = hasSeveralAgents ? TaskRowDetails.hoveredAgentGroup(hoveredLines: hoveredIndices, nesting: nesting) : nil
        let groups = AgentGroupState(
            nesting: hasSeveralAgents ? nesting : rawLines.map { _ in [] },
            targets: TaskRowDetails.agentTabTargets(rawLines, nesting: nesting),
            focused: focused,
            hovered: hovered,
            pressed: isPressingGroup ? hovered : nil,
            washed: TaskRowDetails.washedAgentGroup(rawLines, focused: focused)
        )
        let titleMark = TaskRowDetails.titleChildMark(
            rawLines,
            soleAgent: nestedAgentTabs.count == 1 ? TaskRowDetails.childMark(of: nestedAgentTabs[0].item) : nil
        )
        let activityTabIDs = (hasSeveralAgents ? [] : agentTabIDs) + folded.hiddenTabIDs
        let hasActivity = TaskActivityRow.hasActivity(tabIDs: activityTabIDs)
        let slots = (titleMark?.starter == nil ? [] : ["starter"])
            + (task.taskDescription.isEmpty ? [] : ["description"])
            + drawnRowIDs(lines)
            + (cap.toggleTitle == nil ? [] : ["toggle"])
            + (progress?.sidebarStep == nil ? [] : ["progress"])
            + (hasActivity ? ["activity"] : [])
        let change = lineChange.current == slots || lineChange.current.isEmpty
            ? lineChange : nextLineChange(to: slots)
        VStack(alignment: .leading, spacing: Self.lineSpacing) {
            // Above the title's line, so the task's badge stays beside the title.
            if let starter = titleMark?.starter {
                SidebarIconTitle(icon: icon(isInactive: isInactive).map { AnyView($0.hidden()) }, iconMinWidth: SidebarMetrics.taskIconMinWidth, spacing: Spacing.xxs) {
                    starterLine(
                        starter,
                        label: TitleStore.shared.displayTitle(for: task),
                        key: TaskRowDetails.titleTabID(
                            rawLines,
                            soleAgent: nestedAgentTabs.count == 1 ? nestedAgentTabs[0].item.id : nil
                        )
                    )
                }
                .transition(.rowLine(change))
            }
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: Self.lineSpacing) {
                    title(
                        provider: titleProvider,
                        heldDevices: titleHeldDevices(
                            (titleIcons?.heldDevices ?? []) + (hasSeveralAgents ? taskLevelHeldDevices() : [])
                        ),
                        isRemoteControlled: titleIcons?.isRemoteControlled ?? false,
                        isDetachedChild: titleMark?.isDetached == true,
                        isInactive: isInactive
                    )
                    .rowLineSlide()
                    descriptionLine
                        .transition(.rowLine(change))
                    ForEach(lines.prefix(badgeLineCount).filter { TaskRowDetails.isDrawn($0.line) }) { drawn in
                        let index = drawn.index
                        groupedDetailLine(drawn, look: looks[index], lineIDs: lineIDs, owner: owners[index], wipeKey: wipeKeys[index], icons: icons, groups: groups, firstDrawnLine: firstDrawnLine)
                            .transition(.rowLine(change))
                    }
                }
                Spacer(minLength: Spacing.xxs)
                StatusBadge(
                    status: status,
                    workStartedAt: StatusEngine.shared.workStarted(forTask: task.id),
                    isUnread: isUnread,
                    delegatedWorkHidesUnread: false,
                    glyphWidth: hasSeveralAgents ? Self.badgeColumnWidth : nil
                )
                .rowLineSlide()
            }
            // On the line rather than the badge, which draws no view while blank.
            .plumeID(AccessibilityID.taskStatusBadge, label: TitleStore.shared.displayTitle(for: task), value: status.rawValue)

            ForEach(lines.dropFirst(badgeLineCount).filter { TaskRowDetails.isDrawn($0.line) }) { drawn in
                let index = drawn.index
                groupedDetailLine(drawn, look: looks[index], lineIDs: lineIDs, owner: owners[index], wipeKey: wipeKeys[index], icons: icons, groups: groups, firstDrawnLine: firstDrawnLine)
                    .transition(.rowLine(change))
            }

            if let title = cap.toggleTitle, let symbol = cap.toggleSymbol {
                agentCapToggle(title: title, symbol: symbol)
                    .rowLineSlide()
                    .transition(.rowLine(change))
            }

            if let progress, let step = progress.sidebarStep {
                HStack(spacing: Spacing.xxs) {
                    Text(step.text).lineLimit(1)
                    Text(progress.count).monospacedDigit().fixedSize()
                }
                .font(.caption)
                .emphasis(.secondary)
                .plumeID(AccessibilityID.taskProgress, label: step.text, value: progress.count)
                .rowLineSlide()
                .transition(.rowLine(change))
            }

            // A folded header's activity shows here until it unfolds.
            if hasActivity {
                TaskActivityRow(tabIDs: activityTabIDs)
                    .rowLineSlide()
                    .transition(.rowLine(change))
            }
        }
        .rowLines(change)
        .agentGroupBars(isEnabled: hasSeveralAgents, style: barStyle(groups))
        .padding(.vertical, Spacing.xxxs)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(
            lines: allLines,
            agentTabIDs: agentTabIDs,
            provider: titleProvider,
            starter: titleMark?.starter,
            isUnread: isUnread,
            progress: progress
        ))
        .plumeID(AccessibilityID.taskRow, label: TitleStore.shared.displayTitle(for: task), value: isSelected ? "selected" : nil, invoke: selectRow)
        .linearIssueWatch(working)
        .stackWatches(directories: directories, fetchesPullRequests: showsPullRequests)
        .task(id: pinned) { LinkedPullRequestStore.shared.retain(pinned, owner: task.id) }
        .onChange(of: directories, initial: true) { _, current in
            watch(Set(current))
            // From a lifecycle event, never `body` — the store writes when the
            // lookup lands, which would invalidate the render that asked.
            for directory in current { CheckoutFactsStore.shared.load(directory) }
        }
        // Turning the setting off releases the pull request watch rather than
        // only hiding the chip, so no further request is made. The git watch
        // stays either way — the row still needs a branch.
        .onChange(of: AppSettings.shared.showsPullRequestStatus) { _, _ in
            watch(Set(directories))
        }
        // The row keeps its own git watch: a task whose chat tab is closed
        // still needs a branch, and the refcount makes the overlap free.
        .onChange(of: gitStates, initial: true) { _, states in
            for (directory, state) in states {
                PullRequestStore.shared.apply(gitState: state, for: directory)
            }
        }
        .onChange(of: hoveredLines.isEmpty) { _, isEmpty in
            if isEmpty {
                pressMonitor.stop()
            } else {
                pressMonitor.start { isPressingGroup = $0 }
            }
        }
        .onChange(of: TaskRowDetails.headerCount(allLines) > AgentRowCap.limit) { _, isOverCap in
            if !isOverCap { showsAllAgents = false }
        }
        .onChange(of: slots, initial: true) { old, new in
            guard old != new else {
                lineChange = RowLineChange(from: old, to: new)
                return
            }
            lineChange = nextLineChange(to: new)
            lineChangeBegan = .now
        }
        // A line that leaves under the pointer reports no exit.
        .onChange(of: lineIDs) { _, ids in
            hoveredLines.formIntersection(ids)
        }
        .onDisappear {
            watch([])
            pressMonitor.stop()
        }
    }

    /// Keyed rather than a bare array so a directory leaving the set cannot
    /// shift another's state onto the wrong key.
    private var gitStates: [String: GitState?] {
        watched.git.reduce(into: [:]) { $0[$1] = GitStateStore.shared.state(for: $1) }
    }

    /// Diffed rather than blindly retaken: both stores are refcounted, so
    /// releasing what left and taking only what arrived is what keeps the
    /// counts balanced.
    private func watch(_ directories: Set<String>) {
        let wantsPullRequests = AppSettings.shared.showsPullRequestStatus
        let change = watched.change(to: directories, watchesPullRequests: wantsPullRequests)
        guard !change.isEmpty else { return }

        for directory in change.gitToRelease { GitStateStore.shared.release(directory) }
        for directory in change.pullRequestsToRelease { PullRequestStore.shared.release(directory) }
        for directory in change.gitToWatch { GitStateStore.shared.watch(directory) }
        for directory in change.pullRequestsToWatch { PullRequestStore.shared.watch(directory) }
        watched.apply(change)
    }

    private var sidebarProgress: CodexTurnProgress? {
        let tabs = task.orderedLiveTabs.filter { $0.kind == .agent && $0.transport == .headless }
        let focused = focusedAgentTabID
        var firstUnfinished: CodexTurnProgress?
        for tab in tabs {
            if let session = AgentSessionManager.shared.existingSession(for: tab.id),
               let progress = session.turnProgress, progress.sidebarStep != nil {
                if tab.id == focused { return progress }
                if firstUnfinished == nil { firstUnfinished = progress }
            }
        }
        return firstUnfinished
    }

    /// A selected terminal keeps the last focused agent's group unfolded.
    private var focusedAgentTabID: UUID? {
        let selected = task.liveTabs.first { $0.id == task.selectedTabID }
        return selected?.kind == .agent ? selected?.id : task.lastFocusedAgentTabID
    }

    private func title(provider: AgentProviderKind?, heldDevices: String?, isRemoteControlled: Bool, isDetachedChild: Bool, isInactive: Bool) -> some View {
        SidebarIconTitle(
            icon: icon(isInactive: isInactive),
            iconMinWidth: SidebarMetrics.taskIconMinWidth,
            spacing: Spacing.xxs
        ) {
            HStack(spacing: Spacing.xxs) {
                if isDetachedChild {
                    detachedChildMarker(label: TitleStore.shared.displayTitle(for: task))
                }
                if let provider {
                    AgentProviderIcon(provider: provider, size: 12)
                        .emphasis(isInactive ? .secondary : .primary)
                        .plumeID(AccessibilityID.taskProviderIcon, label: TitleStore.shared.displayTitle(for: task), value: provider.displayName)
                }
                titleText(isInactive: isInactive)
                if isRemoteControlled {
                    remoteControlIcon()
                }
                if let heldDevices {
                    deviceLeaseIcon(heldDevices, label: TitleStore.shared.displayTitle(for: task))
                }
            }
        }
    }

    /// A nil `font` inherits the line's, as an agent header's icons do.
    private func remoteControlIcon(font: Font? = .caption) -> some View {
        Image(systemName: StatusSymbol.remoteControl.name)
            .font(font)
            .imageScale(.small)
            .foregroundStyle(ChatRole.attention(for: colorScheme))
            .help("Remote Control is on")
    }

    private func detachedChildMarker(label: String) -> some View {
        Image(systemName: "arrow.turn.down.right")
            .imageScale(.small)
            .sidebarEmphasis(.secondary)
            .help("Started by a session that is elsewhere")
            .plumeID(AccessibilityID.taskAgentChildMarker, label: label, value: "detached")
    }

    /// Not a click target of its own: a click on it does what a click on
    /// the line it heads does, selecting the child above a header and the
    /// task above the title.
    private func starterLine(_ starter: TaskRowDetails.Starter, label: String, key: AnyHashable? = nil) -> some View {
        FadeWipeText(starter.text, key: key) {
            Text($0)
                .font(.caption)
                .sidebarEmphasis(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .help(starter.help)
        .plumeID(AccessibilityID.taskAgentStarter, label: label, value: starter.text)
    }

    private func deviceLeaseIcon(_ summary: String, label: String, font: Font? = .caption) -> some View {
        Image(systemName: "iphone")
            .font(font)
            .imageScale(.small)
            .sidebarEmphasis(.secondary)
            .help("Holds \(summary)")
            .plumeID(AccessibilityID.taskDeviceLeaseBadge, label: label, value: summary)
    }

    private func icon(isInactive: Bool) -> AnyView? {
        task.iconName.map { AnyView(SidebarTaskIcon(task: task, name: $0, isInactive: isInactive)) }
    }

    /// Switching agent tabs can rename the task, so the title wipes rather
    /// than swapping.
    @ViewBuilder
    private func titleText(isInactive: Bool) -> some View {
        let isBold = appearance.weight == .bold
        let tint = appearance.titleTint.flatMap(theme.colors.color(for:))?.opacity(Self.tintOpacity(isInactive: isInactive))
        let emphasis: Emphasis = isInactive ? .secondary : .primary
        // The styling branches inside the content, so a tint change never
        // gives the wipe a new identity mid-wipe.
        FadeWipeText(TitleStore.shared.displayTitle(for: task)) { title in
            let text = Text(title)
                .lineLimit(1)
                .truncationMode(.tail)
                .bold(isBold)
            if let tint {
                text.foregroundStyle(tint)
            } else {
                text.emphasis(emphasis)
            }
        }
    }

    @ViewBuilder
    private var descriptionLine: some View {
        if !task.taskDescription.isEmpty {
            Text(task.taskDescription)
                .font(.caption)
                .emphasis(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(task.taskDescription)
                .plumeID(AccessibilityID.taskDescription, label: TitleStore.shared.displayTitle(for: task), value: task.taskDescription)
                .rowLineSlide()
        }
    }

    /// The first project line shares the status badge's lines, so a badge
    /// glyph taller than the title never changes the row's height. A drawn
    /// agent header never does: its own badge sits in the same trailing column.
    private static func badgeLineCount(of lines: [TaskRowDetails.Line]) -> Int {
        let skipped = lines.prefix { !TaskRowDetails.isDrawn($0) }.count
        switch lines.dropFirst(skipped).first {
        case .project: return skipped + 1
        default: return skipped
        }
    }

    /// The trailing column the task's badge and every agent's badge are
    /// centered in. The agent's is drawn smaller, so the task's reads first.
    static let badgeColumnWidth: CGFloat = 16
    private static let lineSpacing: CGFloat = 1
    /// Separates an agent group from what is above it. It sits outside the
    /// group's bar but inside its header's click and hover target.
    private static let agentHeaderGap: CGFloat = Spacing.xxs

    /// What the row's agent groups need to draw and answer clicks, each group
    /// named by its header's line index.
    private struct AgentGroupState {
        /// Empty for every line of a row with one agent tab.
        var nesting: [[Int]]
        var targets: [UUID?]
        var focused: Int?
        var hovered: Int?
        var pressed: Int?
        /// The group that takes the row's selection wash, or nil when the
        /// whole row does.
        var washed: Int?

        func isWashed(_ index: Int) -> Bool {
            guard let washed else { return false }
            return nesting[index].contains(washed)
        }

        /// Whether the pointer raises this line's text to full strength.
        func isEmphasized(_ index: Int) -> Bool {
            guard let hovered else { return false }
            return nesting[index].contains(hovered)
        }

        func look(ofGroup group: Int) -> AgentGroupBar.Look {
            AgentGroupBar.look(ofGroup: group, focused: focused, hovered: hovered, pressed: pressed)
        }
    }

    /// The focused agent's bar takes the task's color, or the accent when the
    /// task has none.
    private func barStyle(_ groups: AgentGroupState) -> AgentGroupBar.Style {
        let headers = Set(groups.nesting.joined())
        var style = AgentGroupBar.Style(
            color: theme.colors.surface(AgentGroupBar.emphasis),
            lineWidth: AgentGroupBar.lineWidth(captionSize: theme.typography.caption.size),
            looks: Dictionary(uniqueKeysWithValues: headers.map { ($0, groups.look(ofGroup: $0)) })
        )
        if let focused = groups.focused {
            style.colors[focused] = SidebarTint.effective(for: task).flatMap(theme.colors.color(for:))
                ?? ChatRole.selection(for: colorScheme)
        }
        return style
    }

    /// A line inside an agent group selects that agent's tab when clicked.
    /// The tap is simultaneous so the row's own tap, drag and double-click
    /// still see the mouse.
    @ViewBuilder
    private func groupedDetailLine(
        _ drawn: DrawnLine,
        look: LinkedLineLook,
        lineIDs: [String],
        owner: String?,
        wipeKey: String,
        icons: ProjectLineIcons?,
        groups: AgentGroupState,
        firstDrawnLine: Int?
    ) -> some View {
        let (line, index) = (drawn.line, drawn.index)
        let member = detailLine(line, at: index, look: look, owner: owner, wipeKey: wipeKey, icons: icons, groups: groups)
            .sidebarStackMember(look.stack, hasChipRow: line.hasChipRow, spacing: Self.lineSpacing) { offset in
                lineIDs.indices.contains(index + offset) ? lineIDs[index + offset] : ""
            }
            .environment(\.raisesSidebarText, groups.isEmphasized(index))
            .animation(AgentGroupBar.fade, value: groups.isEmphasized(index))
            .agentGroupMember(groups.nesting[index])
            .sidebarSelectionWashMember(groups.isWashed(index), group: groups.washed)
        if !groups.nesting[index].isEmpty, let tabID = groups.targets[index] {
            // Reaching half the stack's spacing past each edge leaves no gap
            // between lines where the pointer falls through to the row.
            member
                .padding(.top, Self.headerGap(above: line, at: index, firstDrawnLine: firstDrawnLine))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Self.lineSpacing / 2)
                .contentShape(.rect)
                .onPress {
                    TaskRowClick.claim()
                    selectAgentTab(tabID)
                }
                .plumeHover { hovering in
                    if hovering {
                        hoveredLines.insert(drawn.id)
                    } else {
                        hoveredLines.remove(drawn.id)
                    }
                }
                .padding(.vertical, -Self.lineSpacing / 2)
        } else {
            member
        }
    }

    /// None above the first drawn line, which already sits under the title.
    private static func headerGap(above line: TaskRowDetails.Line, at index: Int, firstDrawnLine: Int?) -> CGFloat {
        guard let firstDrawnLine, index > firstDrawnLine, case .agentHeader = line else { return 0 }
        return agentHeaderGap
    }

    /// What a click on the row itself does, for the control server's `invoke`.
    private func selectRow() {
        onSelect?()
        TaskStore.selectRowClickTab(of: task)
    }

    /// Folding never changes the selected tab, so the toggle claims its click
    /// from the row.
    private func agentCapToggle(title: String, symbol: String) -> some View {
        HStack(spacing: Spacing.xxs) {
            Image(systemName: symbol)
                .imageScale(.small)
                .fontWeight(isHoveringCapToggle ? .bold : .regular)
            Text(title)
        }
        .font(.caption)
        .emphasis(isHoveringCapToggle ? .primary : .secondary)
        .animation(AgentGroupBar.fade, value: isHoveringCapToggle)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        // The row's press picks its tab, so the claim comes with the press.
        .onPress(perform: TaskRowClick.claim)
        .simultaneousGesture(TapGesture().onEnded(toggleAgentCap))
        .plumeHover { isHoveringCapToggle = $0 }
        .onDisappear { isHoveringCapToggle = false }
        .plumeID(
            AccessibilityID.taskAgentCapToggle,
            label: TitleStore.shared.displayTitle(for: task),
            value: AgentRowCap.toggleValue(isExpanded: showsAllAgents, isHovered: isHoveringCapToggle),
            invoke: toggleAgentCap
        )
    }

    private func toggleAgentCap() {
        onSelect?()
        showsAllAgents.toggle()
    }

    /// Selecting the task as well lets the control server's `invoke` stand in
    /// for a click, which the row's own tap also answers.
    private func selectAgentTab(_ tabID: UUID) {
        onSelect?()
        guard let tab = task.liveTabs.first(where: { $0.id == tabID }) else { return }
        TaskStore.selectTab(tab, in: task)
    }

    /// An agent's title dims while it is inactive, as the task's title does,
    /// and the pointer raises it back to full strength.
    static func agentTitleEmphasis(status: TaskStatus, isEmphasized: Bool) -> Emphasis {
        isEmphasized || !isInactive(status: status, tabKinds: [.agent]) ? .primary : .secondary
    }

    private func agentHeaderLine(
        _ header: TaskRowDetails.AgentHeader,
        wipeKey: String,
        isFocused: Bool,
        isHovered: Bool,
        isPressed: Bool,
        isEmphasized: Bool
    ) -> some View {
        let titleEmphasis = Self.agentTitleEmphasis(status: header.status, isEmphasized: isEmphasized)
        let isBold = header.drawsBold(boldsAttention: AppSettings.shared.sidebarBoldsAgentsNeedingAttention)
        return VStack(alignment: .leading, spacing: Self.lineSpacing) {
            if let starter = header.starter {
                starterLine(starter, label: header.label, key: wipeKey)
            }
            agentHeaderTitleLine(header, wipeKey: wipeKey, titleEmphasis: titleEmphasis, isBold: isBold)
                .plumeID(
                    AccessibilityID.taskAgentGroup,
                    label: header.label,
                    value: header.controlValue(isFocused: isFocused, isHovered: isHovered, isPressed: isPressed),
                    invoke: { selectAgentTab(header.tabID) }
                )
        }
    }

    private func agentHeaderTitleLine(_ header: TaskRowDetails.AgentHeader, wipeKey: String, titleEmphasis: Emphasis, isBold: Bool) -> some View {
        HStack(spacing: Spacing.xxs) {
            if header.isDetachedChild {
                detachedChildMarker(label: header.label)
            }
            if let provider = header.provider {
                AgentProviderIcon(provider: provider, size: 12)
                    .emphasis(titleEmphasis)
                    .plumeID(AccessibilityID.taskAgentProviderIcon, label: header.label, value: provider.displayName)
            }
            FadeWipeText(header.title, key: wipeKey) {
                Text($0)
                    .bold(isBold)
                    .emphasis(titleEmphasis)
                    .animation(AgentGroupBar.fade, value: titleEmphasis)
                    // Selecting an unread agent reads it, which drops the bold.
                    .animation(AgentGroupBar.fade, value: isBold)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if header.isRemotelyControlled {
                remoteControlIcon(font: nil)
            }
            if let heldDevices = header.heldDevices {
                deviceLeaseIcon(heldDevices, label: header.label, font: nil)
            }
            let hasBadge = !StatusBadge.isBlank(status: header.status, isUnread: header.isUnread)
            Spacer(minLength: hasBadge ? Spacing.xxs : 0)
            if hasBadge {
                StatusBadge(
                    status: header.status,
                    isUnread: header.isUnread,
                    showsElapsed: false,
                    scalesDotWithFont: true,
                    changeKey: wipeKey
                )
                    .imageScale(.small)
                    .frame(width: Self.badgeColumnWidth)
            }
        }
    }

    @ViewBuilder
    private func detailLine(
        _ line: TaskRowDetails.Line,
        at index: Int,
        look: LinkedLineLook,
        owner: String?,
        wipeKey: String,
        icons: ProjectLineIcons?,
        groups: AgentGroupState
    ) -> some View {
        switch line {
        case .text(let text):
            FadeWipeText(text, key: wipeKey) {
                Text($0)
                    .font(.caption)
                    .sidebarEmphasis(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        case .agentHeader(let header):
            agentHeaderLine(
                header,
                wipeKey: wipeKey,
                isFocused: groups.focused == index,
                isHovered: groups.hovered == index,
                isPressed: groups.pressed == index,
                isEmphasized: groups.isEmphasized(index)
            )
        case .project(let name):
            HStack(spacing: Spacing.xxs) {
                FadeWipeText(name, key: wipeKey) {
                    Text($0)
                        .font(.caption)
                        .sidebarEmphasis(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let icons, index == icons.lineIndex {
                    if icons.isRemoteControlled {
                        remoteControlIcon()
                    }
                    if !icons.heldDevices.isEmpty {
                        deviceLeaseIcon(
                            DeviceLeaseStore.summary(icons.heldDevices),
                            label: TitleStore.shared.displayTitle(for: task)
                        )
                    }
                }
            }
            .plumeID(
                AccessibilityID.taskProjectLine,
                label: TaskRowDetails.controlLabel(line),
                value: TaskRowDetails.controlValue(line, owner: owner)
            )
        case .branch(let branch, let isWorktree, let companion):
            HStack(spacing: Spacing.xxs) {
                if isWorktree {
                    Image(systemName: "tree")
                        .font(.caption)
                        .imageScale(.small)
                        .sidebarEmphasis(.secondary)
                }
                FadeWipeText(branch, key: wipeKey) {
                    Text($0)
                        .font(.caption)
                        .sidebarEmphasis(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let companion {
                    PullRequestChip(state: companion, emphasis: .secondary, forge: ForgeKind.none, symbolWeight: .bold, changeKey: wipeKey)
                }
            }
            .plumeID(
                AccessibilityID.taskBranchLine,
                label: TaskRowDetails.controlLabel(line),
                value: TaskRowDetails.controlValue(line, owner: owner)
            )
        case .linearIssue(let identifier, let state, let requests, _):
            LinearIssueLine(identifier: identifier, state: state, requests: requests, look: look, owner: owner)
        case .linkedPullRequest(let item, let issues, _):
            LinkedPullRequestLine(item: item, issues: issues, look: look, owner: owner)
        case .linkOverflow(let count):
            LinkOverflowLine(count: count, look: look)
        case .pinnedPullRequest(let reference, let detail):
            PinnedPullRequestLine(reference: reference, detail: detail, look: look, owner: owner)
        case .activity(let tabID):
            TaskActivityRow(tabIDs: [tabID])
        case .pullRequest(let directory, let state):
            Group {
                if case .pullRequest(let pullRequest) = state {
                    let summary = PullRequestSummary(
                        pullRequest,
                        ignoredChecks: PullRequestStore.shared.ignoredPendingChecks(for: directory)
                    )
                    PullRequestLine(
                        summary: summary,
                        numberLabel: (PullRequestStore.shared.forge(for: directory) ?? summary.forge).requestNumberLabel(summary.number),
                        titleKey: wipeKey,
                        look: look
                    )
                } else {
                    PullRequestChip(
                        state: state,
                        forge: PullRequestStore.shared.forge(for: directory),
                        checkRollup: { PullRequestStore.shared.checkRollup(for: directory, of: $0) },
                        symbolWeight: .bold,
                        changeKey: wipeKey
                    )
                }
            }
            .plumeID(
                AccessibilityID.taskPRLine,
                label: TaskRowDetails.controlLabel(line, forge: PullRequestStore.shared.forge(for: directory)),
                value: TaskRowDetails.controlValue(line, owner: owner)
            )
        }
    }

    private static func distinct(_ references: [PullRequestReference]) -> [PullRequestReference] {
        var seen: Set<PullRequestReference> = []
        return references.filter { seen.insert($0).inserted }
    }

    /// A tab still waiting on its own delegated work keeps its dot to itself,
    /// but another tab's unread turn still shows over it.
    static func isUnread(_ task: WorkTask, status: TaskStatus) -> Bool {
        let unread = TaskStore.unreadSourceTabIDs(of: task).filter {
            UnreadStore.shared.isUnread(tabID: $0) && !StatusEngine.shared.status(forTab: $0).hidesUnread
        }
        return !unread.isEmpty && !status.wantsAttention
    }

    private func accessibilityLabel(
        lines: [TaskRowDetails.Line],
        agentTabIDs: [UUID],
        provider: AgentProviderKind?,
        starter: TaskRowDetails.Starter?,
        isUnread: Bool,
        progress: CodexTurnProgress?
    ) -> String {
        let progressLabel = if let progress, let step = progress.sidebarStep { "\(step.text), \(progress.count)" } else { nil as String? }
        return ([provider?.displayName, TitleStore.shared.displayTitle(for: task)].compactMap { $0 }
            + (starter.map { [$0.accessibilityText] } ?? [])
            + (task.taskDescription.isEmpty ? [] : [task.taskDescription])
            + (isUnread ? ["unread"] : [])
            + lines.compactMap { TaskRowDetails.accessibilityText($0, forgeForDirectory: PullRequestStore.shared.forge(for:)) }
            + [progressLabel, TaskActivityRow.accessibilityText(tabIDs: agentTabIDs)].compactMap { $0 }).joined(separator: ", ")
    }
}

/// `onSelect` is a new closure on every sidebar render, which alone would
/// re-run every row's body whenever the selection moves. It always selects
/// this row's task, so it takes no part in the comparison.
extension TaskRowView: Equatable {
    static func == (lhs: TaskRowView, rhs: TaskRowView) -> Bool {
        lhs.task === rhs.task
            && lhs.isSelected == rhs.isSelected
            && lhs.showsAgentProviders == rhs.showsAgentProviders
    }
}

/// A task's symbol in the sidebar, in its appearance's tint and weight.
struct SidebarTaskIcon: View {
    let task: WorkTask
    let name: String
    let isInactive: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        let appearance = SidebarTaskAppearance(task: task, settings: .shared)
        let style = appearance.iconTint.flatMap(theme.colors.color(for:))
            .map { AnyShapeStyle($0.opacity(TaskRowView.tintOpacity(isInactive: isInactive))) }
            ?? AnyShapeStyle((isInactive ? Emphasis.secondary : .primary).textHierarchy)
        IconTransition(symbol: name) { name in
            Image(systemName: name)
                .symbolRenderingMode(SidebarIcons.renderingMode(twoTone: AppSettings.shared.sidebarTwoToneIcons))
                .fontWeight(appearance.weight)
                .foregroundStyle(style)
        }
    }
}
