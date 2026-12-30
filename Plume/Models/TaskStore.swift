import Combine
import Foundation
import Observation
import SwiftData
import SwiftUI // Array.move(fromOffsets:toOffset:)

/// Create/reorder/delete operations over the task tree.
///
/// Ordering is stored as a dense `orderIndex` per section, rewritten on every
/// move so drag-reorder and cross-group moves share one code path.
enum TaskStore {
    nonisolated static let defaultGroupName = "New group"

    // MARK: - Create

    enum Placement {
        case top
        /// For seeding several tasks that should read in creation order.
        case bottom
    }

    /// `defaultsToRecentFolder` seeds the workspace from the last folder used,
    /// so a new task is ready to run in the place you were already working.
    /// Off by default: it reads `UserDefaults` and shells out to `git`, which
    /// callers that just want a bare task shouldn't pay for.
    ///
    /// `inheritingFrom` seeds it instead from the workspace of another task's
    /// `TabDirectoryStore.workspaceSource(in:)` — ⌥⌘N's selected-task case —
    /// and wins over `defaultsToRecentFolder` when both are given. A worktree
    /// is inherited as a plain directory: the new task gets the same folder,
    /// not a worktree of its own.
    @discardableResult
    static func createTask(
        in context: ModelContext,
        title: String = "",
        group: TaskGroup? = nil,
        siblings: [WorkTask],
        defaultsToRecentFolder: Bool = false,
        recentFolders: UserDefaults = .standard,
        inheritingFrom: WorkTask? = nil,
        firstTab kind: TabKind = .agent,
        placement: Placement = .top
    ) -> WorkTask {
        let task = WorkTask(title: title, orderIndex: 0, group: group)
        let tab = TaskTab(kind: kind, orderIndex: 0, task: task)
        if kind == .agent { applyDefaultLaunchSettings(to: tab) }
        let directories = TabDirectoryStore.shared
        if let source = inheritingFrom.flatMap({ directories.workspaceSource(in: $0) }),
           case let inherited = directories.currentWorkspace(of: source),
           let folder = inherited.directory {
            tab.workspace = .directory(folder, repoPath: inherited.repoPath, branchName: inherited.branchName)
        } else if defaultsToRecentFolder, let folder = RecentFolders.mostRecent(in: recentFolders) {
            tab.workspace = .directory(folder)
            // Filled in once `git` answers: creating a task must not wait on
            // a subprocess, and nothing reads `repoPath` before then.
            Task { tab.repoPath = await GitService.shared.repositoryRoot(containing: folder) }
        }
        context.insert(task)
        context.insert(tab)
        task.tabs = [tab]
        selectTab(tab, in: task)
        place(task, among: siblings, at: placement, in: context)
        return task
    }

    /// Orders a just-inserted task within its section. `siblings` holds at
    /// least the section's unarchived tasks; other sections' are ignored.
    /// Archived tasks shift too, so unarchiving one returns it to its place.
    static func place(
        _ task: WorkTask,
        among siblings: [WorkTask],
        at placement: Placement = .top,
        in context: ModelContext
    ) {
        let archived = (try? context.fetch(
            FetchDescriptor<WorkTask>(predicate: #Predicate { $0.isArchived })
        )) ?? []
        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(task)]
        let section = listed(siblings + archived)
            .filter { $0.group?.id == task.group?.id && seen.insert(ObjectIdentifier($0)).inserted }
            .sorted { $0.orderIndex < $1.orderIndex }
        switch placement {
        case .top: reindex([task] + section)
        case .bottom: task.orderIndex = nextIndex(after: section)
        }
    }

    static func applyDefaultLaunchSettings(to tab: TaskTab, from settings: AppSettings = .shared) {
        tab.provider = settings.defaultProvider
        tab.transport = tab.provider.resolvedTransport(preferring: settings.defaultAgentTransport)
        if tab.provider == .codex {
            tab.codexCollaborationMode = settings.defaultCodexCollaborationMode
        }
    }

    /// Placed from what the store holds now, for a caller whose own lists may
    /// be stale by the time it creates the task.
    static func createTask(in context: ModelContext, groupID: UUID?) -> WorkTask {
        let groups = (try? context.fetch(FetchDescriptor<TaskGroup>())) ?? []
        let group = groups.first { $0.id == groupID }
        let liveTasks = listed(((try? context.fetch(FetchDescriptor<WorkTask>())) ?? []).filter { !$0.isArchived })
        let siblings = liveTasks.filter { $0.group?.id == group?.id }
        return createTask(in: context, group: group, siblings: siblings)
    }

    /// An ungrouped task whose only tab is a terminal, for a command the user should watch run.
    @discardableResult
    static func createTerminalTask(
        in context: ModelContext,
        title: String,
        directory: String,
        siblings: [WorkTask]
    ) -> (task: WorkTask, tab: TaskTab) {
        let task = createTask(in: context, title: title, siblings: siblings, firstTab: .terminal)
        let tab = task.tabs[0]
        tab.workspace = .directory(directory)
        return (task, tab)
    }

    @discardableResult
    static func createGroup(
        in context: ModelContext,
        name: String = defaultGroupName,
        existing: [TaskGroup]
    ) -> TaskGroup {
        let group = TaskGroup(name: name, orderIndex: nextIndex(after: existing))
        context.insert(group)
        return group
    }

    /// Lands in `pane`, or the focused pane when nil, at the end of its strip,
    /// in the workspace of the tab the user is on.
    @discardableResult
    static func addTab(
        to task: WorkTask,
        kind: TabKind,
        provider: AgentProviderKind? = nil,
        pane: Int? = nil,
        selecting: Bool = true,
        in context: ModelContext
    ) -> TaskTab {
        let paneIndex = min(max(pane ?? task.focusedPane, 0), task.paneCount - 1)
        let tab = TaskTab(kind: kind, orderIndex: nextIndex(after: task.tabs(inPane: paneIndex)), task: task)
        tab.paneIndex = paneIndex
        let directories = TabDirectoryStore.shared
        if let source = directories.workspaceSource(in: task, excluding: tab.id) {
            tab.workspace = directories.currentWorkspace(of: source)
        } else if let newest = task.ownedWorktrees.last {
            tab.workspace = TabWorkspace(
                kind: .worktree, directory: newest.path, repoPath: newest.repoPath, branchName: newest.branch
            )
        }
        if kind == .agent {
            let provider = provider ?? AppSettings.shared.defaultProvider
            tab.provider = provider
            tab.transport = provider.resolvedTransport(
                preferring: AppSettings.shared.defaultAgentTransport
            )
            if provider == .codex {
                tab.codexCollaborationMode = AppSettings.shared.defaultCodexCollaborationMode
            }
        }
        context.insert(tab)
        task.tabs.append(tab)
        if kind == .agent { TaskIntegrationsMigration.migrate(task) }
        if selecting { selectTab(tab, in: task) }
        return tab
    }

    /// A headless agent tab for a session `parent`'s agent started, placed
    /// at the end of the parent's run in its pane, so it starts attached, and
    /// left unselected, so the user stays where they are.
    static func addChildTab(
        to task: WorkTask, parent: TaskTab, provider: AgentProviderKind = .claudeCode, in context: ModelContext
    ) -> TaskTab {
        // `hasHadChildSession` defaults to false for a parent that already had
        // children before this property existed, so its first post-migration
        // child falls back to checking for those to avoid re-collapsing an
        // already-expanded group.
        let hadExistingChildren = task.tabs.contains { $0.parentTabID == parent.id }
        let tab = addTab(
            to: task, kind: .agent, provider: provider, pane: parent.paneIndex, selecting: false, in: context
        )
        tab.transport = .headless
        tab.parentTabID = parent.id
        tab.childSessionDepth = parent.effectiveChildSessionDepth + 1
        if !parent.hasHadChildSession {
            if !hadExistingChildren {
                parent.childrenCollapsed = true
            }
            parent.hasHadChildSession = true
        }
        ChildSessionIndex.shared.record(child: tab, parent: parent)
        var pane = task.tabs(inPane: tab.paneIndex).filter { $0.id != tab.id }
        let index = childInsertionIndex(parentID: parent.id, in: pane.map { ($0.id, $0.parentTabID) })
        pane.insert(tab, at: min(index, pane.count))
        reindex(pane)
        return tab
    }

    /// Just past the parent's run, or at the end when the parent is not
    /// among `tabs`.
    static func childInsertionIndex(parentID: UUID, in tabs: [(id: UUID, parentID: UUID?)]) -> Int {
        let entries = tabs.map { TabStripGrouping.Entry(id: $0.id, parentID: $0.parentID) }
        return TabStripGrouping(entries).endOfRun(of: parentID) ?? tabs.count
    }

    /// `tabs` with each child moved right after its parent, and how deep it
    /// nests. A tab whose parent is not among `tabs` stays top-level.
    static func nestedByParent<T>(
        _ tabs: [T],
        id: (T) -> UUID,
        parentID: (T) -> UUID?
    ) -> [(item: T, depth: Int)] {
        let ids = Set(tabs.map(id))
        var childrenByParent: [UUID: [T]] = [:]
        var roots: [T] = []
        for tab in tabs {
            if let parent = parentID(tab), parent != id(tab), ids.contains(parent) {
                childrenByParent[parent, default: []].append(tab)
            } else {
                roots.append(tab)
            }
        }
        var result: [(item: T, depth: Int)] = []
        var visited: Set<UUID> = []
        func visit(_ tab: T, depth: Int) {
            guard visited.insert(id(tab)).inserted else { return }
            result.append((tab, depth))
            for child in childrenByParent[id(tab)] ?? [] { visit(child, depth: depth + 1) }
        }
        for root in roots { visit(root, depth: 0) }
        // A parent cycle has no root to reach it from.
        for tab in tabs where !visited.contains(id(tab)) { visit(tab, depth: 0) }
        return result
    }

    /// The task's live agent tabs in strip order, each child session that is
    /// attached to its parent's run right after its parent. A detached child
    /// stays top-level where the strip puts it.
    static func nestedAgentTabs(of task: WorkTask) -> [(item: TaskTab, depth: Int)] {
        let agents = task.orderedLiveTabs.filter { $0.kind == .agent }
        let attached = Set(agents.filter(isAttachedToParent).map(\.id))
        return nestedByParent(agents, id: \.id, parentID: { attached.contains($0.id) ? $0.parentTabID : nil })
    }

    /// The agent tab a task's sidebar row stands for, when it has exactly one
    /// with no parent in the task. A child whose parent is in another task
    /// counts as top-level here.
    static func soleTopLevelAgentTab(of task: WorkTask) -> TaskTab? {
        soleTopLevelAgentTab(in: nestedAgentTabs(of: task))
    }

    static func soleTopLevelAgentTab(in nested: [(item: TaskTab, depth: Int)]) -> TaskTab? {
        let topLevel = nested.filter { $0.depth == 0 }
        return topLevel.count == 1 ? topLevel[0].item : nil
    }

    /// The tab a click on the task's own sidebar row selects, if it changes
    /// one. With one top-level chat and its children, the row is that chat,
    /// so it wins over a child. A selected terminal or device tab stays, as
    /// it does in any other task.
    static func rowClickTab(of task: WorkTask) -> TaskTab? {
        let nested = nestedAgentTabs(of: task)
        guard nested.count > 1, let parent = soleTopLevelAgentTab(in: nested), task.selectedTabID != parent.id else {
            return nil
        }
        let selected = task.liveTabs.first { $0.id == task.selectedTabID }
        guard selected == nil || selected?.kind == .agent else { return nil }
        return parent
    }

    static func selectRowClickTab(of task: WorkTask) {
        if let tab = rowClickTab(of: task) { selectTab(tab, in: task) }
    }

    // MARK: - Pinned sidebar destinations

    @discardableResult
    static func reviewsSurface(in context: ModelContext) -> WorkTask {
        surface(.reviews, in: context)
    }

    @discardableResult
    static func issuesSurface(in context: ModelContext) -> WorkTask {
        surface(.issues, in: context)
    }

    private static func surface(_ kind: TaskSurfaceKind, in context: ModelContext) -> WorkTask {
        let queueKind: TabKind = kind == .reviews ? .reviewQueue : .issueQueue
        let task = existingSurface(kind, in: context) ?? {
            let task = WorkTask(title: kind == .reviews ? "Reviews" : "Issues", orderIndex: 0)
            task.surfaceKind = kind
            context.insert(task)
            return task
        }()
        if task.isArchived {
            task.isArchived = false
            task.archivedAt = nil
        }
        if !task.liveTabs.contains(where: { $0.kind == queueKind }) {
            let queue = TaskTab(kind: queueKind, orderIndex: 0, task: task)
            context.insert(queue)
            let strip = task.tabs(inPane: 0).filter { $0.id != queue.id }
            task.tabs.append(queue)
            reindex([queue] + strip)
            if !task.liveTabs.contains(where: { $0.id == task.selectedTabID && $0.id != queue.id }) {
                selectTab(queue, in: task)
            }
        }
        return task
    }

    /// The pull request whose review the second pane shows, if any.
    static func reviewBesideQueue(in surface: WorkTask) -> PullRequestReference? {
        let panes = surface.panes
        let shown = surface.paneTabIDs(in: panes)
        guard panes.count > 1, shown.count > 1,
              let tab = panes[1].first(where: { $0.id == shown[1] }), tab.kind == .review,
              case .pullRequest(let reference) = tab.reviewTarget
        else { return nil }
        return reference
    }

    /// Shows `target` in the surface's second pane, beside the pinned queue:
    /// its existing tab if the surface has one, else a new tab. A split this
    /// creates takes every review out of the queue's pane and starts the
    /// queue at its narrowest.
    @discardableResult
    static func openReviewBesideQueue(_ target: ReviewTarget, in surface: WorkTask, context: ModelContext) -> TaskTab {
        let tab = surface.orderedLiveTabs.first { $0.kind == .review && $0.reviewTarget == target } ?? {
            let tab = addTab(to: surface, kind: .review, pane: surface.paneCount - 1, selecting: false, in: context)
            tab.reviewTarget = target
            return tab
        }()
        showBesideQueue(tab, in: surface)
        return tab
    }

    @discardableResult
    static func openIssueTab(for target: IssueTabTarget, in task: WorkTask, context: ModelContext) -> TaskTab {
        let matches: (TaskTab) -> Bool = { $0.kind == .issue && $0.issueTarget == target }
        let existing = task.isIssuesSurface
            ? existingTab(in: context, matching: matches)
            : task.orderedLiveTabs.first(where: matches)
        let tab = existing ?? addTab(to: task, kind: .issue, selecting: false, in: context)
        if tab.issueTarget?.identifier != target.identifier {
            var updated = target
            if let prior = tab.issueTarget?.lastStatus, prior.updatedAt > (updated.lastStatus?.updatedAt ?? .distantPast) {
                updated.identifier = prior.identifier ?? updated.identifier
                updated.lastStatus = prior
            }
            tab.issueTarget = updated
        } else if let status = target.lastStatus {
            rememberIssueTabStatus(status, in: tab)
        }
        if let owner = tab.task, owner.isIssuesSurface {
            showBesideQueue(tab, in: owner)
        } else if let owner = tab.task {
            selectTab(tab, in: owner)
        }
        return tab
    }

    static func rememberIssueTabStatus(_ status: IssueTabTarget.Status, in tab: TaskTab) {
        guard var target = tab.issueTarget else { return }
        let identifier = status.identifier ?? target.identifier
        if let prior = target.lastStatus {
            if prior.updatedAt > status.updatedAt { return }
            if identifier == target.identifier && prior.matchesAppearance(of: status) { return }
        }
        target.identifier = identifier
        target.lastStatus = status
        tab.issueTarget = target
    }

    /// The surface's own tab first, then the oldest task's, so the same
    /// click always lands on the same tab.
    static func existingTab(in context: ModelContext, matching: @escaping (TaskTab) -> Bool) -> TaskTab? {
        let tasks = ((try? context.fetch(FetchDescriptor<WorkTask>())) ?? [])
            .filter { $0.isLive && !$0.isArchived }
            .sorted { lhs, rhs in
                if lhs.isSurface != rhs.isSurface { return lhs.isSurface }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        return tasks.lazy
            .compactMap { $0.orderedLiveTabs.first(where: matching) }
            .first
    }

    private static func showBesideQueue(_ tab: TaskTab, in surface: WorkTask) {
        var panes = paneStates(of: surface)
        if panes.count < 2 {
            let details = panes[0].tabs.filter { !$0.isPinned }
            take(details.map(\.id), from: &panes[0])
            panes.append(PaneState(tabs: details, shown: tab.id))
            setSplitFraction(splitFractionRange.lowerBound, in: surface)
        } else if let source = panes.firstIndex(where: { $0.tabs.contains { $0.id == tab.id } }), source != panes.count - 1 {
            panes[panes.count - 1].tabs += take([tab.id], from: &panes[source])
        }
        panes[panes.count - 1].shown = tab.id
        commit(panes, to: surface, focusing: tab.id)
        selectTab(tab, in: surface)
    }

    static func existingReviewsSurface(in context: ModelContext) -> WorkTask? {
        existingSurface(.reviews, in: context)
    }

    static func existingSurface(_ kind: TaskSurfaceKind, in context: ModelContext) -> WorkTask? {
        let raw = kind.rawValue
        let descriptor = FetchDescriptor<WorkTask>(predicate: #Predicate { $0.surfaceKindRaw == raw })
        return ((try? context.fetch(descriptor)) ?? []).first { $0.isLive }
    }

    static func canAddTab(_ kind: TabKind, to task: WorkTask) -> Bool {
        !task.isSurface || (task.isReviewsSurface && kind == .review) || (task.isIssuesSurface && kind == .issue)
    }

    /// The tasks a list of work shows: every one but a surface.
    static func listed(_ tasks: [WorkTask]) -> [WorkTask] {
        tasks.filter { !$0.isSurface }
    }

    // MARK: - Selection

    /// The tab `selectTab` is selecting while its writes land. Observation
    /// reports a write before it lands, without the new value, so an observer
    /// reads the destination here.
    private(set) static var selectionInProgress: (task: ObjectIdentifier, tabID: UUID)?

    /// The one place selection changes, so `lastFocusedAgentTabID` and each
    /// pane's selected tab cannot drift out of step with it. Selecting a tab
    /// focuses its pane.
    static func selectTab(_ tab: TaskTab, in task: WorkTask) {
        if let pane = maximizedPane(in: task), pane != tab.paneIndex {
            maximizedPanes.byTask[task.id] = nil
        }
        let outer = selectionInProgress
        selectionInProgress = (ObjectIdentifier(task), tab.id)
        defer { selectionInProgress = outer }
        task.selectedTabID = tab.id
        if tab.kind == .agent {
            task.lastFocusedAgentTabID = tab.id
        }
        let remembered: [UUID?] = task.isSplit ? task.paneTabIDs : []
        if task.paneSelectedTabIDs != remembered {
            task.paneSelectedTabIDs = remembered
        }
    }

    /// ⌘1–9: counts the chips the focused pane's strip shows.
    static func selectTab(atIndex index: Int, in task: WorkTask) {
        let tabs = visibleTabs(inPane: task.focusedPane, of: task)
        guard tabs.indices.contains(index) else { return }
        selectTab(tabs[index], in: task)
    }

    /// Next and Previous Tab, wrapping within the focused pane's strip.
    static func cycleTab(by offset: Int, in task: WorkTask) {
        let tabs = visibleTabs(inPane: task.focusedPane, of: task)
        guard let current = tabs.firstIndex(where: { $0.id == task.selectedTabID }) else { return }
        let next = ((current + offset) % tabs.count + tabs.count) % tabs.count
        selectTab(tabs[next], in: task)
    }

    // MARK: - Child session groups

    static func grouping(of tabs: [TaskTab], shown: UUID? = nil) -> TabStripGrouping {
        TabStripGrouping(stripEntries(tabs), shown: shown)
    }

    /// The grouping `tabs` would have with `parentID`'s children collapsed
    /// or expanded, without changing the tab.
    static func grouping(of tabs: [TaskTab], shown: UUID? = nil, settingChildrenCollapsed collapsed: Bool, of parentID: UUID) -> TabStripGrouping {
        let entries = stripEntries(tabs).map { entry in
            var entry = entry
            if entry.id == parentID { entry.childrenCollapsed = collapsed }
            return entry
        }
        return TabStripGrouping(entries, shown: shown)
    }

    private static func stripEntries(_ tabs: [TaskTab]) -> [TabStripGrouping.Entry] {
        tabs.map { TabStripGrouping.Entry(id: $0.id, parentID: $0.parentTabID, childrenCollapsed: $0.childrenCollapsed) }
    }

    /// `tab` and the children attached to it, in strip order.
    static func subtree(of tab: TaskTab, in tabs: [TaskTab]) -> [TaskTab] {
        guard let block = grouping(of: tabs).block(of: tab.id) else { return [tab] }
        return Array(tabs[block])
    }

    static func visibleTabs(inPane pane: Int, of task: WorkTask) -> [TaskTab] {
        let panes = task.panes
        guard panes.indices.contains(pane) else { return [] }
        let tabs = panes[pane]
        let shownIDs = task.paneTabIDs(in: panes)
        let shown = shownIDs.indices.contains(pane) ? shownIDs[pane] : nil
        let hidden = grouping(of: tabs, shown: shown).hidden
        return tabs.filter { !hidden.contains($0.id) }
    }

    static func setChildrenCollapsed(_ collapsed: Bool, of tab: TaskTab) {
        guard tab.childrenCollapsed != collapsed else { return }
        tab.childrenCollapsed = collapsed
    }

    // MARK: - Split

    struct PaneSelection: Equatable {
        let taskID: UUID
        var shown: [UUID]
    }

    struct SplitChange {
        let selection: PaneSelection
        let retainedPane: Int?
    }

    static let splitWillChange = PassthroughSubject<SplitChange, Never>()

    enum SplitSide: Equatable {
        case left
        case right
    }

    @Observable fileprivate final class MaximizedPanes {
        var byTask: [UUID: Int] = [:]
    }

    private static let maximizedPanes = MaximizedPanes()

    static func maximizedPane(in task: WorkTask) -> Int? {
        maximizedPanes.byTask[task.id]
    }

    static func toggleMaximizePane(_ pane: Int, in task: WorkTask) {
        guard task.isSplit, let tab = shownTab(inPane: pane, of: task), tab.paneIndex == pane else { return }
        if maximizedPane(in: task) == pane {
            maximizedPanes.byTask[task.id] = nil
        } else {
            selectTab(tab, in: task)
            maximizedPanes.byTask[task.id] = pane
        }
    }

    /// Whether `tab` can move out into a new pane: only while unsplit, and
    /// never with every tab of the strip, which would leave it empty.
    static func canOpenInSplit(_ tab: TaskTab, in task: WorkTask) -> Bool {
        guard !tab.isPinned, !task.isSplit, task.tabs.contains(where: { $0.id == tab.id }) else { return false }
        let strip = task.tabs(inPane: tab.paneIndex)
        return subtree(of: tab, in: strip).count < strip.count
    }

    /// A new left pane would push the pinned tab out of pane 0.
    static func opensOnlyRight(_ task: WorkTask) -> Bool {
        !task.isSplit && task.tabs.contains(where: \.isPinned)
    }

    /// Whether `openInSplit(_:side:in:)` would do anything.
    static func canOpenInSplit(_ tab: TaskTab, side: SplitSide, in task: WorkTask) -> Bool {
        if task.isSplit { return true }
        return canOpenInSplit(tab, in: task) && !(side == .left && opensOnlyRight(task))
    }

    /// Moves `tab` and its attached children out of its strip into a new pane on `side`,
    /// and focuses it. Already split, `tab` moves onto the end of the pane on
    /// `side` instead, unless it is already there, where it only takes focus.
    static func openInSplit(_ tab: TaskTab, side requestedSide: SplitSide, in task: WorkTask) {
        if task.isSplit {
            let pane = requestedSide == .left ? 0 : task.paneCount - 1
            if tab.paneIndex == pane {
                selectTab(tab, in: task)
            } else {
                moveTab(tab, toPane: pane, in: task)
            }
            return
        }
        let side = opensOnlyRight(task) ? .right : requestedSide
        guard canOpenInSplit(tab, in: task) else { return }
        var panes = paneStates(of: task)
        guard let source = panes.firstIndex(where: { $0.tabs.contains { $0.id == tab.id } }) else { return }
        let moved = take(subtree(of: tab, in: panes[source].tabs).map(\.id), from: &panes[source])
        let pane = PaneState(tabs: moved, shown: tab.id)
        if side == .left { panes.insert(pane, at: 0) } else { panes.append(pane) }
        commit(panes, to: task, focusing: tab.id, retaining: side == .right ? 0 : 1)
        selectTab(tab, in: task)
    }

    /// ⌘\ while unsplit: the focused tab moves into a new right pane.
    static func splitRight(in task: WorkTask) {
        guard let tab = focusedTab(of: task) else { return }
        openInSplit(tab, side: .right, in: task)
    }

    static func canSplitRight(in task: WorkTask) -> Bool {
        focusedTab(of: task).map { canOpenInSplit($0, in: task) } ?? false
    }

    private static func focusedTab(of task: WorkTask) -> TaskTab? {
        task.tabs.first { $0.id == task.selectedTabID }
    }

    /// The tab `pane` shows, or the selected tab when `pane` is nil.
    static func shownTab(inPane pane: Int?, of task: WorkTask) -> TaskTab? {
        guard let pane else { return focusedTab(of: task) }
        let panes = task.panes
        guard panes.indices.contains(pane) else { return focusedTab(of: task) }
        let ids = task.paneTabIDs(in: panes)
        return panes[pane].first { ids.contains($0.id) }
    }

    enum DeviceTabPlacement: Equatable {
        case newPane
        case pane(Int)
    }

    /// Where a device tab a claim opens goes: never in the claiming tab's
    /// pane. A claiming tab no longer in the task leaves the focused pane to
    /// stand in for it.
    static func deviceTabPlacement(launchingPane: Int?, focusedPane: Int, paneCount: Int) -> DeviceTabPlacement {
        guard paneCount > 1 else { return .newPane }
        let occupied = launchingPane ?? focusedPane
        return .pane(occupied == 0 ? paneCount - 1 : 0)
    }

    /// A new device or VM tab, shown in the pane `deviceTabPlacement` picks,
    /// with focus left where it was: the claiming agent is usually mid-turn.
    @discardableResult
    static func addDeviceTab(
        to task: WorkTask,
        kind: TabKind = .device,
        besideTab launchingTabID: UUID,
        in context: ModelContext
    ) -> TaskTab {
        let previous = focusedTab(of: task)
        let tab = addTabInOtherPane(to: task, kind: kind, besideTab: launchingTabID, in: context)
        if let previous { selectTab(previous, in: task) }
        return tab
    }

    /// A new tab in the pane `deviceTabPlacement` picks, selected.
    private static func addTabInOtherPane(
        to task: WorkTask, kind: TabKind, besideTab launchingTabID: UUID?, in context: ModelContext
    ) -> TaskTab {
        let placement = deviceTabPlacement(
            launchingPane: launchingTabID.flatMap { id in task.tabs.first { $0.id == id }?.paneIndex },
            focusedPane: task.focusedPane,
            paneCount: task.paneCount
        )
        switch placement {
        case .newPane:
            // Selecting it first would make the pane it leaves forget its tab.
            let tab = addTab(to: task, kind: kind, selecting: false, in: context)
            openInSplit(tab, side: .right, in: task)
            return tab
        case .pane(let pane):
            return addTab(to: task, kind: kind, pane: pane, in: context)
        }
    }

    /// The task's web tab already showing `url`, loading it again if the tab
    /// has since followed a link away, or a new one in the pane beside
    /// `besideTab` (the focused pane when nil), splitting the task when it
    /// has one pane. `focusing` selects the tab and focuses its pane; a
    /// user's click focuses, while an agent's request leaves focus where it was.
    @discardableResult
    static func openWebTab(
        url: URL, besideTab: UUID? = nil, focusing: Bool = true, in task: WorkTask, context: ModelContext
    ) -> TaskTab {
        if let existing = webTab(showing: url, in: task) {
            if let page = WebTabStore.shared.existingPage(for: existing.id),
               page.needsReload || WebAddress.reopens(url, showing: page.url) {
                page.load(url)
            }
            if focusing { selectTab(existing, in: task) }
            return existing
        }
        let previous = focusedTab(of: task)
        let tab = addTabInOtherPane(to: task, kind: .web, besideTab: besideTab, in: context)
        WebTabStore.shared.request(url, for: tab)
        if !focusing, let previous { selectTab(previous, in: task) }
        return tab
    }

    /// Matches the URL a web tab was opened with as well as the one it saved,
    /// since the page may have moved on from it, after signing in, say.
    static func webTab(showing url: URL, in task: WorkTask) -> TaskTab? {
        let tabs = task.orderedLiveTabs.filter { $0.kind == .web }
        // A tab still on the page wins over one that has moved on from it.
        let onPage = tabs.first { tab in
            WebTabStore.shared.existingPage(for: tab.id)?.displayedURL.map { WebAddress.showsSamePage($0, url) } ?? false
        }
        return onPage ?? tabs.first { tab in
            let page = WebTabStore.shared.existingPage(for: tab.id)
            let requested = WebTabStore.shared.requestedURL(for: tab.id)
            // The saved URL may lack its query, so it counts only alone.
            var known = [requested, page?.openedURL].compactMap { $0 }
            if known.isEmpty, page?.displayedURL == nil { known = [tab.webURL.flatMap(URL.init(string:))].compactMap { $0 } }
            return known.contains { WebAddress.showsSamePage($0, url) }
        }
    }

    /// Selects the task's review tab for `target`, or adds one right after
    /// the selected tab, in its pane, and selects that.
    @discardableResult
    static func openReviewTab(for target: ReviewTarget, in task: WorkTask, context: ModelContext) -> TaskTab {
        if let existing = task.orderedLiveTabs.first(where: { $0.kind == .review && $0.reviewTarget == target }) {
            selectTab(existing, in: task)
            return existing
        }
        let previous = focusedTab(of: task)
        let tab = addTab(to: task, kind: .review, pane: previous?.paneIndex, selecting: false, in: context)
        tab.reviewTarget = target
        if let previous {
            var pane = task.tabs(inPane: tab.paneIndex).filter { $0.id != tab.id }
            let index = pane.firstIndex { $0.id == previous.id }.map { $0 + 1 } ?? pane.count
            pane.insert(tab, at: index)
            reindex(pane)
        }
        selectTab(tab, in: task)
        return tab
    }

    /// The task's file tab for `path`, wherever it is, or a new one in
    /// `pane` (the selected tab's pane when nil), just past the child-session
    /// group of the tab that pane shows. A new tab given `besideTab` goes in
    /// the pane beside it instead, as a web tab does. Selects it unless
    /// `selecting` is false.
    @discardableResult
    static func openFileTab(
        path: String, in task: WorkTask, pane: Int? = nil, besideTab: UUID? = nil, selecting: Bool = true,
        context: ModelContext
    ) -> TaskTab {
        let path = (path as NSString).standardizingPath
        if let existing = fileTab(path: path, in: task) {
            if selecting { selectTab(existing, in: task) }
            return existing
        }
        if let besideTab {
            let previous = focusedTab(of: task)
            let tab = addTabInOtherPane(to: task, kind: .file, besideTab: besideTab, in: context)
            tab.markdownPath = path
            if !selecting, let previous { selectTab(previous, in: task) }
            return tab
        }
        let previous = shownTab(inPane: pane, of: task)
        let tab = addTab(to: task, kind: .file, pane: pane ?? previous?.paneIndex, selecting: false, in: context)
        tab.markdownPath = path
        if let previous {
            var pane = task.tabs(inPane: tab.paneIndex).filter { $0.id != tab.id }
            let grouping = TabStripGrouping(pane.map { TabStripGrouping.Entry(id: $0.id, parentID: $0.parentTabID) })
            let index = pane.firstIndex { $0.id == previous.id }
                .map { grouping.landingGap(forChildOf: nil, near: $0 + 1) } ?? pane.count
            pane.insert(tab, at: index)
            reindex(pane)
        }
        if selecting { selectTab(tab, in: task) }
        return tab
    }

    /// `openFileTab` for a link clicked in `besideTab`. Opens nothing when
    /// that tab isn't in `task`: the user switched tasks while the disk was
    /// being checked.
    @discardableResult
    static func openLinkedFileTab(
        path: String, in task: WorkTask, besideTab: UUID?, context: ModelContext
    ) -> TaskTab? {
        if let besideTab, !task.orderedLiveTabs.contains(where: { $0.id == besideTab }) { return nil }
        return openFileTab(path: path, in: task, besideTab: besideTab, context: context)
    }

    /// Compares resolved paths, so a file reached through a symlink finds
    /// the tab already open on it.
    static func fileTab(path: String, in task: WorkTask) -> TaskTab? {
        let path = resolvedPath(path)
        return task.orderedLiveTabs.first {
            $0.kind == .file && $0.markdownPath.map(resolvedPath) == path
        }
    }

    private static func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// Turns a device tab, or a VM tab, into a VM tab showing `slot`. The tab keeps its place, and
    /// any VM lease it owns stays its own.
    static func showVM(slot: Int, in tab: TaskTab) {
        if tab.kind == .device { DeviceSessionManager.shared.closeSession(for: tab.id) }
        forgetDevice(of: tab)
        tab.kind = .vm
        tab.vmSlot = slot
    }

    /// Turns a VM tab back into a device tab with no device, which shows the device picker.
    static func showDevicePicker(in tab: TaskTab) {
        forgetDevice(of: tab)
        tab.kind = .device
        tab.vmSlot = 0
    }

    private static func forgetDevice(of tab: TaskTab) {
        guard tab.deviceTarget != nil else { return }
        tab.setDevice(nil, displayName: nil)
    }

    /// Read from the store rather than from open windows, so a lease outlives a closed window.
    static func isLiveVMTab(_ id: UUID, in context: ModelContext) -> Bool {
        let tabs = (try? context.fetch(FetchDescriptor<TaskTab>(predicate: #Predicate { $0.id == id }))) ?? []
        guard let tab = tabs.first, let task = tab.task else { return false }
        return tab.kind == .vm && !task.isArchived
    }

    /// Moves `tab` and its attached children into `pane`'s strip at the gap `position`
    /// (counted in the strip as drawn, `tab` included), or onto its end,
    /// wherever `TabStripMove` lets it land. A tab arriving from another pane
    /// takes focus, and a pane left empty closes; a reorder within one strip
    /// leaves focus alone.
    static func moveTab(_ tab: TaskTab, toPane pane: Int, at position: Int? = nil, in task: WorkTask) {
        guard let (panes, isReorder) = rearranged(task, moving: tab, toPane: pane, at: position) else { return }
        commit(panes, to: task, focusing: isReorder ? task.selectedTabID : tab.id, retaining: pane)
        if !isReorder { selectTab(tab, in: task) }
    }

    /// `task`'s panes as `moveTab(_:toPane:at:in:)` would leave them, before
    /// an emptied pane closes, or nil when it would do nothing.
    static func panes(of task: WorkTask, moving tab: TaskTab, toPane pane: Int, at position: Int?) -> [[TaskTab]]? {
        rearranged(task, moving: tab, toPane: pane, at: position)?.panes.map(\.tabs)
    }

    private static func rearranged(
        _ task: WorkTask, moving tab: TaskTab, toPane pane: Int, at position: Int?
    ) -> (panes: [PaneState], isReorder: Bool)? {
        var panes = paneStates(of: task)
        guard panes.indices.contains(pane),
              let source = panes.firstIndex(where: { $0.tabs.contains { $0.id == tab.id } }),
              let move = plannedMove(
                of: tab, from: panes[source].tabs, to: source == pane ? nil : panes[pane].tabs, at: position
              )
        else { return nil }
        let shownBefore = panes[pane].shown
        let moved = take(move.ids, from: &panes[source])
        panes[pane].tabs.insert(contentsOf: moved, at: min(move.gap, panes[pane].tabs.count))
        panes[pane].shown = source == pane ? shownBefore : tab.id
        return (panes, source == pane)
    }

    /// Where dropping `tab` at `position` would put it in `pane`'s strip,
    /// counted as `position` is, or nil when it cannot move there.
    static func landingIndex(of tab: TaskTab, toPane pane: Int, at position: Int?, in task: WorkTask) -> Int? {
        let panes = task.panes
        guard panes.indices.contains(pane),
              let source = panes.firstIndex(where: { $0.contains { $0.id == tab.id } }),
              let move = plannedMove(of: tab, from: panes[source], to: source == pane ? nil : panes[pane], at: position)
        else { return nil }
        guard source == pane, let first = panes[pane].firstIndex(where: { $0.id == tab.id }) else { return move.gap }
        return move.gap <= first ? move.gap : move.gap + move.ids.count
    }

    /// A reorder when `destination` is nil. Never moves a pinned tab, and
    /// never lands anything before one.
    private static func plannedMove(
        of tab: TaskTab,
        from source: [TaskTab],
        to destination: [TaskTab]?,
        at position: Int?
    ) -> TabStripMove? {
        guard !tab.isPinned else { return nil }
        let move = destination.map {
            TabStripMove.transfer(tab.id, from: stripEntries(source), to: stripEntries($0), toward: position)
        } ?? TabStripMove.reorder(tab.id, in: stripEntries(source), toward: position)
        guard let move else { return nil }
        let rest = destination ?? source.filter { !move.ids.contains($0.id) }
        return keepingPinnedFirst(move, in: rest)
    }

    private static func keepingPinnedFirst(_ move: TabStripMove, in rest: [TaskTab]) -> TabStripMove {
        guard move.gap == 0, rest.first?.isPinned == true else { return move }
        return TabStripMove(ids: move.ids, gap: 1)
    }

    /// Every pane's tabs join the leftmost strip, in pane order. The focused
    /// tab keeps focus.
    static func closeSplit(in task: WorkTask) {
        let panes = task.panes
        guard panes.count > 1 else { return }
        let merged = PaneState(tabs: panes.flatMap { $0 }, shown: task.selectedTabID)
        commit([merged], to: task, focusing: task.selectedTabID)
    }

    static func focusOtherPane(in task: WorkTask) {
        let shown = task.paneTabIDs
        guard shown.count > 1 else { return }
        let next = shown[(task.focusedPane + 1) % shown.count]
        guard let tab = task.tabs.first(where: { $0.id == next }) else { return }
        selectTab(tab, in: task)
    }

    /// Kept clear of the edges so a pane can never be dragged out of reach;
    /// the view enforces the real minimum width, which depends on the window.
    static let splitFractionRange: ClosedRange<Double> = 0.1...0.9

    static func setSplitFraction(_ fraction: Double, in task: WorkTask) {
        let clamped = min(max(fraction, splitFractionRange.lowerBound), splitFractionRange.upperBound)
        if task.splitFraction != clamped { task.splitFraction = clamped }
    }

    /// One pane while a split is being rearranged: its strip, and the tab it
    /// shows.
    private struct PaneState {
        var tabs: [TaskTab]
        var shown: UUID?
    }

    private static func paneStates(of task: WorkTask) -> [PaneState] {
        let panes = task.panes
        let shown = task.paneTabIDs(in: panes)
        return panes.enumerated().map { index, tabs in
            PaneState(tabs: tabs, shown: shown.indices.contains(index) ? shown[index] : tabs.first?.id)
        }
    }

    /// Takes `ids` out of `pane`, in strip order. The pane falls back to
    /// showing its first tab if it was showing one of them. An emptied pane
    /// stays in its list until `commit`, so pane numbers hold in between.
    @discardableResult
    private static func take(_ ids: [UUID], from pane: inout PaneState) -> [TaskTab] {
        let taken = Set(ids)
        let moved = pane.tabs.filter { taken.contains($0.id) }
        pane.tabs.removeAll { taken.contains($0.id) }
        if let shown = pane.shown, taken.contains(shown) { pane.shown = pane.tabs.first?.id }
        return moved
    }

    /// Writes `panes` back: drops empty ones, numbers the rest densely, and
    /// sets `focus` as the selected tab. A tab on its way out can still be
    /// listed in `task.tabs` until the caller finishes detaching it.
    private static func commit(_ panes: [PaneState], to task: WorkTask, focusing focus: UUID?, retaining pane: Int? = nil) {
        let kept = panes.filter { !$0.tabs.isEmpty }
        if kept.count != task.paneCount, !kept.isEmpty {
            let selection = PaneSelection(taskID: task.id, shown: kept.compactMap(\.shown))
            splitWillChange.send(SplitChange(selection: selection, retainedPane: pane))
        }
        if let pane = maximizedPane(in: task),
           kept.count < 2 || !kept.indices.contains(pane) || !kept[pane].tabs.contains(where: { $0.id == focus }) {
            maximizedPanes.byTask[task.id] = nil
        }
        for (paneIndex, pane) in kept.enumerated() {
            for (orderIndex, tab) in pane.tabs.enumerated() {
                if tab.paneIndex != paneIndex { tab.paneIndex = paneIndex }
                if tab.orderIndex != orderIndex { tab.orderIndex = orderIndex }
            }
        }
        let remembered: [UUID?] = kept.count > 1 ? kept.map(\.shown) : []
        if task.paneSelectedTabIDs != remembered { task.paneSelectedTabIDs = remembered }
        if task.selectedTabID != focus { task.selectedTabID = focus }
    }

    /// Takes `tabs` out of `task`'s panes, as closing a tab or moving tabs to
    /// another task does. Returns the tab to focus in their place: the next
    /// one the focused pane shows, or, when that pane closes, the one the pane
    /// now in its place shows. Nil when no tab is left.
    @discardableResult
    private static func detach(_ tabs: [TaskTab], from task: WorkTask) -> UUID? {
        var panes = paneStates(of: task)
        let ids = tabs.map(\.id)
        let focusPane = panes.firstIndex { $0.tabs.contains { $0.id == task.selectedTabID } }
        for pane in panes.indices { take(ids, from: &panes[pane]) }
        var focus = task.selectedTabID
        if let current = focus, ids.contains(current) {
            if let focusPane, !panes[focusPane].tabs.isEmpty {
                focus = panes[focusPane].shown
            } else {
                let kept = panes.filter { !$0.tabs.isEmpty }
                focus = kept.isEmpty ? nil : kept[min(focusPane ?? 0, kept.count - 1)].shown
            }
        }
        commit(panes, to: task, focusing: focus)
        return focus
    }

    // MARK: - Archive

    /// An archived task is out of sight, so leaving its agents running would
    /// burn a process and a remote-control bridge the user can no longer see
    /// or reach. Teardown matches `delete`.
    static func archive(_ task: WorkTask) {
        guard !task.isSurface else { return }
        task.isArchived = true
        task.archivedAt = Date()
        forgetTabs(of: task)
    }

    /// The processes are gone, so the tabs come back dormant and re-launch on
    /// demand. Re-registering is what stops the sidebar reading the status the
    /// task carried when it was archived.
    static func unarchive(_ task: WorkTask) {
        task.isArchived = false
        task.archivedAt = nil
        UnreadPersistence().restoreTerminalMarks(task.tabs)
        for tab in task.tabs where tab.kind == .agent {
            StatusEngine.shared.restore(tabID: tab.id, taskID: task.id, lastStatus: tab.lastStatus)
            // Seeded before any watch below, so a fallback read racing in
            // ahead of a real transcript write finds the source already
            // recorded rather than being free to overwrite a higher-ranked
            // title this tab was given before archiving.
            if let source = tab.restorableTitleSource {
                TitleStore.shared.seedSource(source, forTab: tab.id)
            }
            if tab.transport == .terminal {
                AgentEventMonitor.shared.watch(taskID: task.id, tabID: tab.id)
            }
            if let path = tab.sessionJSONLPath, !path.isEmpty {
                AgentTitleMonitor.shared.watch(tabID: tab.id, transcriptPath: path)
                TranscriptStore.shared.watch(tabID: tab.id, transcriptPath: path)
            }
        }
    }

    // MARK: - Start fresh

    /// Discards Plume's link to a tab's conversation, so a later relaunch or
    /// resume starts clean, its Remote Control following the new-session
    /// setting. A live headless session keeps talking to the old conversation
    /// regardless (tracked separately), so while one exists this leaves the
    /// transcript path, title and watches alone.
    static func startFresh(_ tab: TaskTab) {
        PendingFirstMessageStore.shared.forget(tabID: tab.id)
        tab.remoteControlIntent = nil
        tab.remoteControlName = nil
        (AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession)?
            .onRemoteControlIntentChanged = nil
        guard AgentSessionManager.shared.existingSession(for: tab.id) == nil else {
            tab.agentSessionID = nil
            if tab.provider == .antigravity { AntigravityItemStore.shared.stopSaving(tabID: tab.id) }
            return
        }
        tab.agentSessionID = nil
        tab.sessionJSONLPath = nil
        AgentTitleMonitor.shared.stopWatching(tabID: tab.id)
        TranscriptStore.shared.stopWatching(tabID: tab.id)
        AntigravityItemStore.shared.forget(tabID: tab.id)
        AntigravitySubagentStore.shared.forget(tabID: tab.id)
        AntigravityCatalogStore.shared.forget(tabID: tab.id)
        AntigravityBackgroundTaskTracker.shared.forget(tabID: tab.id)
        TitleStore.shared.beginNewConversation(forTab: tab.id)
    }

    /// What the user wrote into `tab` that the agent never answered, in the
    /// order written, the composer's own draft last.
    static func unsentContent(
        of tab: TaskTab, drafts: DraftStore = .shared
    ) -> (text: String, images: [ChatImage], isCommand: Bool) {
        let session = AgentSessionManager.shared.existingSession(for: tab.id)
        let written = ((session as? HeadlessSession)?.unansweredMessages
            ?? AntigravityItemStore.shared.unansweredMessages(forTab: tab.id))
            + ((session as? HeadlessSession)?.queuedUserMessages
                ?? AgentLauncher.queue(of: session).compactMap(\.parts.userBlocks))
        let first = PendingFirstMessageStore.shared.message(forTab: tab.id)?.text ?? ""
        return unsentContent([[.text(first)]] + written, ofTab: tab.id, drafts: drafts)
    }

    private static func unsentContent(
        _ written: [[UserContentBlock]], ofTab tabID: UUID, drafts: DraftStore
    ) -> (text: String, images: [ChatImage], isCommand: Bool) {
        let messages = written.map(\.plainText)
        var sent = UnsentText.joined(messages.map(asTyped))
        var draft = drafts.draft(forTab: tabID)
        let images = (written.flatMap(\.images) + drafts.attachments(forTab: tabID))
            .reduce(into: [ChatImage]()) { if !$0.contains($1) { $0.append($1) } }
        if draft.isEmpty, images.isEmpty, let command = loneCommand(messages) {
            return (command, images, true)
        }
        if !sent.isEmpty {
            // A leading `!` would turn the restored prose into a shell command.
            if sent.hasPrefix("!") { sent = "\\" + sent }
            if drafts.isCommandMode(forTab: tabID), !draft.isEmpty { draft = "!" + draft }
        }
        return (UnsentText.joined([sent, draft]), images, false)
    }

    private static var shellTranscript: Regex<(Substring, Substring)> {
        /<bash-input>((?s:.)*?)<\/bash-input>\n<bash-stdout>(?s:.)*?<\/bash-exit>/
    }

    /// A sent shell command with its output, back as the `!ls` the user typed.
    private static func asTyped(_ message: String) -> String {
        message.replacing(shellTranscript) { "!\($0.1)" }
    }

    /// The command, when the only message is a shell command that ran. Text
    /// that merely starts with `!` was sent as prose.
    private static func loneCommand(_ messages: [String]) -> String? {
        let distinct = Set(messages.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }).subtracting([""])
        guard distinct.count == 1, let match = distinct.first?.wholeMatch(of: shellTranscript) else { return nil }
        return String(match.1)
    }

    /// Whether `startNewChat` would delete the only copy Plume has of an
    /// Antigravity chat's history.
    static func newChatDeletesHistory(of tab: TaskTab) -> Bool {
        tab.provider == .antigravity
            && AntigravityItemStore.shared.holdsHistoryBeyondUnansweredMessages(forTab: tab.id)
    }

    /// Starts over a chat that can't be reopened. The dead session is closed
    /// first, and what the agent never answered goes back into the composer.
    static func startNewChat(
        _ tab: TaskTab, drafts: DraftStore = .shared,
        startingOver: (TaskTab) -> Void = { ChildSessionCoordinator.shared.chatStartingOver($0) }
    ) {
        let unsent = unsentContent(of: tab, drafts: drafts)
        startingOver(tab)
        AgentSessionManager.shared.closeSession(for: tab.id)
        UntrustedDirectoryStore.shared.clear(tabID: tab.id)
        InheritedForkHistory.shared.forget(tabID: tab.id)
        startFresh(tab)
        if let task = tab.task {
            StatusEngine.shared.setStatus(.notStarted, taskID: task.id, tabID: tab.id)
        }
        restore(unsent, toTab: tab.id, drafts: drafts)
    }

    /// Puts messages ahead of the composer's own draft, for the user to send
    /// or change.
    static func returnToComposer(_ written: [[UserContentBlock]], of tab: TaskTab, drafts: DraftStore = .shared) {
        returnToComposer(written, ofTab: tab.id, drafts: drafts)
    }

    static func returnToComposer(_ written: [[UserContentBlock]], ofTab tabID: UUID, drafts: DraftStore) {
        restore(unsentContent(written, ofTab: tabID, drafts: drafts), toTab: tabID, drafts: drafts)
    }

    private static func restore(
        _ unsent: (text: String, images: [ChatImage], isCommand: Bool), toTab tabID: UUID, drafts: DraftStore
    ) {
        // A shell command on its own stays one.
        if unsent.isCommand {
            drafts.setCommandMode(true, forTab: tabID)
        } else if unsent.text != drafts.draft(forTab: tabID).trimmingCharacters(in: .whitespacesAndNewlines) {
            drafts.setCommandMode(false, forTab: tabID)
        }
        drafts.setDraft(unsent.text, forTab: tabID)
        drafts.clearAttachments(forTab: tabID)
        drafts.attach(unsent.images, toTab: tabID)
    }

    // MARK: - Delete

    /// The cascade delete removes the tabs, but their terminals are held
    /// outside SwiftData and have to be closed explicitly.
    static func delete(_ task: WorkTask, in context: ModelContext) {
        let unshared = foldersOnlyUsed(
            by: task,
            among: (try? context.fetch(FetchDescriptor<WorkTask>())) ?? [],
            directories: .shared
        )
        forgetTabs(of: task, capturingHistory: false)
        for tab in task.tabs {
            ChildSessionIndex.shared.forget(tab)
            terminalHistory.deleteHistory(tabID: tab.id)
        }
        // The row that took these watches is going away with the task, and a
        // deleted row is not guaranteed to run its own teardown. Another
        // task's row still reads a folder it shares.
        for directory in unshared {
            GitStateStore.shared.forget(directory: directory)
            PullRequestStore.shared.forget(directory: directory)
        }
        LinkedPullRequestStore.shared.release(owner: task.id)
        LinearStore.shared.forgetLinks(ownerID: task.id)
        context.delete(task)
    }

    static func foldersOnlyUsed(
        by task: WorkTask,
        among tasks: [WorkTask],
        directories: TabDirectoryStore
    ) -> Set<String> {
        let othersInUse = tasks
            .filter { $0.id != task.id && !$0.isArchived }
            .flatMap(\.liveTabs)
            .compactMap(directories.directory(for:))
        return Set(task.liveTabs.compactMap(directories.directory(for:))).subtracting(othersInUse)
    }

    // MARK: - Worktree removal (shared by delete and archive)

    /// Removing the worktrees is best-effort: if git refuses one, the task
    /// stays so the user can resolve it rather than losing track of the
    /// directory. Its tabs are closed by then either way — they have to go
    /// before git touches the directories, and there is no reopening them if
    /// it declines.
    ///
    /// `finish` runs after every worktree is removed (or when there are none),
    /// and is where the caller actually deletes or archives the task. Each
    /// worktree removed leaves `ownedWorktrees`, even when git keeps its
    /// branch, so the task never offers it again.
    ///
    /// Returns the removal, or nil when there was nothing to remove.
    @discardableResult
    static func removeWorktreesThenFinish(
        _ worktrees: [WorktreeRemovalTarget],
        of task: WorkTask,
        deleteBranch: Bool,
        in context: ModelContext,
        onError: @escaping (any Error) -> Void,
        finish: @escaping () -> Void
    ) -> Task<Void, Never>? {
        guard !worktrees.isEmpty else {
            finish()
            return nil
        }
        forgetTabs(of: task)
        return Task {
            for worktree in worktrees {
                let removed = OwnedWorktree(path: worktree.path, repoPath: worktree.repository, branch: nil)
                do {
                    try await GitService.shared.removeWorktree(
                        repository: worktree.repository,
                        path: worktree.path,
                        branch: worktree.branch,
                        deleteBranch: deleteBranch
                    )
                } catch {
                    // The task stays, so its tabs keep the marks the teardown
                    // above cleared from memory.
                    UnreadPersistence().restoreTerminalMarks(task.tabs)
                    if error is WorkspaceProvisioner.BranchDeletionError {
                        task.ownedWorktrees.removeAll { removed.contains($0.path) }
                    }
                    onError(error)
                    return
                }
                task.ownedWorktrees.removeAll { removed.contains($0.path) }
            }
            finish()
        }
    }

    /// Forgets every tab of a task that closes as a whole. A child whose
    /// parent is in another task closes as `closeTab` closes it; a parent
    /// closing with it drops its notes anyway.
    private static func forgetTabs(of task: WorkTask, capturingHistory: Bool = true) {
        maximizedPanes.byTask[task.id] = nil
        for tab in task.tabs {
            if let parent = openParent(of: tab), parent.task?.id != task.id {
                ChildSessionCoordinator.shared.childClosing(tab)
            }
            forgetTab(tab, capturingHistory: capturingHistory)
        }
    }

    /// A test swaps in a store that writes, since the shared one doesn't in the test host.
    static var terminalHistory = TerminalHistoryStore.shared

    /// Everything a tab leaves outside SwiftData: its live sessions and every
    /// in-memory store keyed by tab id. Closing one tab, archiving its task and
    /// deleting its task all go through here, so none can drift into forgetting
    /// less than the others.
    ///
    /// A terminal's output is captured first, since archiving keeps it and a
    /// failed worktree removal keeps the task. A caller that deletes the tab
    /// for good passes false and deletes the history itself.
    static func forgetTab(_ tab: TaskTab, capturingHistory: Bool = true) {
        let tabID = tab.id
        if capturingHistory {
            terminalHistory.captureBeforeClosing(SurfaceManager.shared.existingSession(for: tabID))
        }
        if let taskID = tab.task?.id ?? StatusEngine.shared.taskID(forTab: tabID) {
            StatusEngine.shared.forget(tabID: tabID, taskID: taskID)
        }
        AgentEventMonitor.shared.stopWatching(tabID: tabID)
        AgentTitleMonitor.shared.stopWatching(tabID: tabID)
        SurfaceManager.shared.closeSession(for: tabID)
        AgentSessionManager.shared.closeSession(for: tabID)
        DeviceSessionManager.shared.closeSession(for: tabID)
        DeviceLeaseCoordinator.shared.tabForgotten(tabID)
        VMManager.shared.tabForgotten(tabID)
        QuotaWatchCoordinator.shared.unwatch(tab)
        ChildSessionCoordinator.shared.tabForgotten(tabID)
        TitleStore.shared.forget(tabID: tabID)
        TabDirectoryStore.shared.forget(tabID: tabID)
        FolderRowsCache.shared.forget(tabID: tabID)
        DraftStore.shared.forget(tabID: tabID)
        PlanPresentationStore.shared.forget(tabID: tabID)
        CommandModeRuns.shared.forget(tabID: tabID)
        BellStore.shared.forget(tabID: tabID)
        UnreadStore.shared.forget(tabID: tabID)
        if tab.unreadMessageID != nil { tab.unreadMessageID = nil }
        SubagentCompletionTracker.shared.forget(tabID: tabID)
        SubagentStatusOverrides.shared.forget(tabID: tabID)
        InheritedForkHistory.shared.forget(tabID: tabID)
        PendingFirstMessageStore.shared.forget(tabID: tabID)
        TranscriptStore.shared.stopWatching(tabID: tabID)
        ChatPieceCache.forget(tabID: tabID)
        ChatTurnExpansion.forget(tabID: tabID)
        ChangeDirectoryCommand.forget(tabID: tabID)
        ChatActivityPacing.forget(tabID: tabID)
        ChatTurnSummaries.forget(tabID: tabID)
        ChatFindModel.forget(tabID: tabID)
        ChatPanelHeights.forget(tabID: tabID)
        HomePreviewCache.shared.forget(tabID: tabID)
        MentionResolver.shared.forgetTab(tabID)
        ReferenceChipStore.shared.forget(owner: tabID)
        CodexSubagentStore.shared.forget(tabID: tabID)
        CodexItemStore.shared.forget(tabID: tabID)
        CodexCatalogStore.shared.forget(tabID: tabID)
        AntigravityItemStore.shared.forget(tabID: tabID, removeCachedHistory: !capturingHistory)
        AntigravitySubagentStore.shared.forget(tabID: tabID)
        AntigravityCatalogStore.shared.forget(tabID: tabID)
        AntigravityBackgroundTaskTracker.shared.forget(tabID: tabID)
        UntrustedDirectoryStore.shared.clear(tabID: tabID)
        LinearMentionTracker.shared.forget(tabID: tabID)
        LinkedPullRequestStore.shared.release(owner: tabID)
        LinearStore.shared.forgetLinks(ownerID: tabID)
        MarkdownDocumentStore.shared.forget(tabID: tabID)
        WebTabStore.shared.forget(tabID: tabID)
        FileMediaStore.shared.forget(tabID: tabID)
    }

    /// Deleting a group would cascade to its tasks, so move them to the end of Ungrouped first.
    static func deleteGroup(_ group: TaskGroup, in context: ModelContext, keepingTasks: Bool = true) {
        if keepingTasks {
            let ungrouped = listed((try? context.fetch(FetchDescriptor<WorkTask>())) ?? []).filter { $0.group == nil }
            let moving = group.tasks.sorted { $0.orderIndex < $1.orderIndex }
            for task in moving {
                task.group = nil
            }
            group.tasks = []
            reindex(ungrouped.sorted { $0.orderIndex < $1.orderIndex } + moving)
        } else {
            for task in group.tasks { maximizedPanes.byTask[task.id] = nil }
        }
        context.delete(group)
    }

    /// A pinned tab refuses, and stays.
    static func closeTab(_ tab: TaskTab, in context: ModelContext) {
        guard !tab.isPinned else { return }
        ChildSessionCoordinator.shared.childClosing(tab)
        // Let the window capture a closing pane before its surface goes away.
        let wasFocused = tab.task?.selectedTabID == tab.id
        let focus = tab.task.flatMap { detach([tab], from: $0) }
        forgetTab(tab, capturingHistory: false)
        terminalHistory.deleteHistory(tabID: tab.id)
        ChildSessionIndex.shared.forget(tab)
        guard let task = tab.task else {
            context.delete(tab)
            return
        }
        let remaining = task.orderedTabs.filter { $0.id != tab.id }
        if task.lastFocusedAgentTabID == tab.id {
            task.lastFocusedAgentTabID = remaining.first { $0.kind == .agent }?.id
        }
        if wasFocused, let next = remaining.first(where: { $0.id == focus }), next.kind == .agent {
            task.lastFocusedAgentTabID = next.id
        }
        // A deleted tab stays in `tabs` until the context processes the
        // delete, and would hold its pane open until then.
        task.tabs.removeAll { $0.id == tab.id }
        context.delete(tab)
    }

    // MARK: - Linear links

    /// The agent tabs whose parent is not an agent tab of the same task. A
    /// child whose parent closed or moved to another task counts. A detached
    /// child whose parent is still in the task does not, though the sidebar
    /// draws it at depth 0. A parent cycle falls back to the tabs
    /// `nestedByParent` puts at depth 0.
    static func topLevelAgentTabs(of task: WorkTask) -> [TaskTab] {
        let agents = task.orderedLiveTabs.filter { $0.kind == .agent }
        let ids = Set(agents.map(\.id))
        let topLevel = agents.filter { tab in
            guard let parent = tab.parentTabID, parent != tab.id else { return true }
            return !ids.contains(parent)
        }
        guard topLevel.isEmpty, let first = agents.first else { return topLevel }
        let roots = nestedByParent(agents, id: \.id, parentID: \.parentTabID).filter { $0.depth == 0 }.map(\.item)
        return roots.isEmpty ? [first] : roots
    }

    /// The tab a task-level link or pin lands on: the first top-level agent tab.
    static func primaryAgentTab(of task: WorkTask) -> TaskTab? {
        topLevelAgentTabs(of: task).first
    }

    static func linearLinks(for tab: TaskTab) -> LinearTaskLinks {
        TaskIntegrations.decode(tab.integrationsData).linear ?? LinearTaskLinks()
    }

    /// Returns false for input that is not an identifier or issue URL.
    @discardableResult
    static func linkLinearIssue(_ identifier: String, to tab: TaskTab) -> Bool {
        guard let id = LinearIdentifier.normalize(identifier) else { return false }
        updateLinearLinks(of: tab) { $0.link(LinearIssueRef(identifier: id)) }
        return true
    }

    static func promoteLinearIssue(_ identifier: String, in tab: TaskTab) {
        updateLinearLinks(of: tab) { $0.promote(LinearIssueRef(identifier: identifier)) }
    }

    static func unlinkLinearIssue(_ identifier: String, from tab: TaskTab) {
        updateLinearLinks(of: tab) { $0.unlink(identifier) }
    }

    /// Links on the task itself, for a task with no agent tab.
    @discardableResult
    static func linkLegacyLinearIssue(_ identifier: String, to task: WorkTask) -> Bool {
        guard let id = LinearIdentifier.normalize(identifier) else { return false }
        updateLegacyIntegrations(of: task) { integrations in
            var links = integrations.linear ?? LinearTaskLinks()
            links.link(LinearIssueRef(identifier: id))
            integrations.linear = links
        }
        return true
    }

    /// Unlinks the issue on every agent tab where it is working, child
    /// sessions included, and writes nothing to any other tab. When no tab
    /// has it working, the unlink lands on the primary agent tab so one sent
    /// before evidence loads still sticks. A task with no agent tab records
    /// the unlink in `WorkTask.integrationsData`.
    static func unlinkLinearIssue(_ identifier: String, from task: WorkTask, linear: LinearStore = .shared) {
        let id = identifier.uppercased()
        let agents = task.orderedLiveTabs.filter { $0.kind == .agent }
        guard !agents.isEmpty else {
            updateLegacyIntegrations(of: task) { integrations in
                var links = integrations.linear ?? LinearTaskLinks()
                links.unlink(id)
                integrations.linear = links
            }
            return
        }
        let working = agents.filter { linear.isWorking(id, on: $0, in: task) }
        if working.isEmpty {
            if let primary = primaryAgentTab(of: task) { unlinkLinearIssue(id, from: primary) }
            return
        }
        for tab in working { unlinkLinearIssue(id, from: tab) }
    }

    /// Returns whether a task owns the tab.
    @discardableResult
    static func recordAgentStartedLinearIssues(
        _ identifiers: Set<String>,
        inTab tabID: UUID,
        among tasks: [WorkTask]
    ) -> Bool {
        guard let tab = tasks.lazy.flatMap(\.liveTabs).first(where: { $0.id == tabID }) else { return false }
        updateLinearLinks(of: tab) { links in
            for identifier in identifiers.sorted() {
                links.recordAgentStarted(LinearIssueRef(identifier: identifier))
            }
        }
        return true
    }

    /// Writes only a changed value, so an idempotent call costs no save.
    private static func updateLinearLinks(of tab: TaskTab, _ change: (inout LinearTaskLinks) -> Void) {
        var integrations = TaskIntegrations.decode(tab.integrationsData)
        let before = integrations.linear ?? LinearTaskLinks()
        var links = before
        change(&links)
        guard links != before else { return }
        integrations.linear = links.isEmpty ? nil : links
        tab.integrationsData = integrations.isEmpty ? nil : integrations.encoded()
    }

    // MARK: - Pinned pull requests

    static func pinnedPullRequests(of tab: TaskTab) -> [PullRequestReference] {
        LinkedPullRequestStore.shared.pinned(of: tab)
    }

    /// The pins left in `WorkTask.integrationsData` for a task with no agent
    /// tab to take them.
    static func legacyPinnedPullRequests(of task: WorkTask) -> [PullRequestReference] {
        TaskIntegrations.decode(task.integrationsData).pullRequests?.pinned ?? []
    }

    static func unpinLegacyPullRequest(_ reference: PullRequestReference, from task: WorkTask) {
        updateLegacyIntegrations(of: task) { integrations in
            var links = integrations.pullRequests ?? PullRequestTaskLinks()
            links.unpin(reference)
            integrations.pullRequests = links
        }
    }

    private static func updateLegacyIntegrations(of task: WorkTask, _ change: (inout TaskIntegrations) -> Void) {
        let before = TaskIntegrations.decode(task.integrationsData)
        var integrations = before
        change(&integrations)
        if integrations.linear?.isEmpty == true { integrations.linear = nil }
        if integrations.pullRequests?.isEmpty == true { integrations.pullRequests = nil }
        guard integrations != before else { return }
        task.integrationsData = integrations.isEmpty ? nil : integrations.encoded()
    }

    /// Returns false for input that is not a pull request URL or `owner/repo#123`.
    @discardableResult
    static func pinPullRequest(_ input: String, to tab: TaskTab) -> Bool {
        guard let reference = PullRequestReference.parse(input) else { return false }
        pinPullRequest(reference, to: tab)
        return true
    }

    static func pinPullRequest(_ reference: PullRequestReference, to tab: TaskTab) {
        updatePullRequestLinks(of: tab) { $0.pin(reference) }
    }

    static func unpinPullRequest(_ reference: PullRequestReference, from tab: TaskTab) {
        updatePullRequestLinks(of: tab) { $0.unpin(reference) }
    }

    private static func updatePullRequestLinks(of tab: TaskTab, _ change: (inout PullRequestTaskLinks) -> Void) {
        var integrations = TaskIntegrations.decode(tab.integrationsData)
        let before = integrations.pullRequests ?? PullRequestTaskLinks()
        var links = before
        change(&links)
        guard links != before else { return }
        integrations.pullRequests = links.isEmpty ? nil : links
        tab.integrationsData = integrations.isEmpty ? nil : integrations.encoded()
    }

    // MARK: - Reorder

    /// The order the sidebar shows `groups` and `tasks` in, with the groups
    /// in `opened` open and the one in `folded` closed, whatever their own
    /// state.
    static func sidebarOrder(
        of tasks: [WorkTask],
        in groups: [TaskGroup],
        opened: Set<UUID> = [],
        folded: UUID? = nil
    ) -> SidebarOrder {
        let byGroup = Dictionary(grouping: tasks.sorted { $0.orderIndex < $1.orderIndex }) { $0.group?.id }
        let sections = groups.sorted { $0.orderIndex < $1.orderIndex }.map { group in
            SidebarOrder.Section(
                group: group.id,
                tasks: (byGroup[group.id] ?? []).map(\.id),
                isOpen: folded != group.id && (group.isExpanded || opened.contains(group.id))
            )
        }
        return SidebarOrder(sections: sections + [SidebarOrder.Section(group: nil, tasks: (byGroup[nil] ?? []).map(\.id))])
    }

    /// Puts `tasks` and `groups` in `order`, moving a task whose section
    /// changed into its new group.
    static func arrange(_ tasks: [WorkTask], in groups: [TaskGroup], as order: SidebarOrder) {
        let tasksByID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        let groupsByID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        for section in order.sections {
            let group = section.group.flatMap { groupsByID[$0] }
            let members = section.tasks.compactMap { tasksByID[$0] }
            for task in members where task.group?.id != group?.id { task.group = group }
            reindex(members)
        }
        reindex(order.sections.compactMap { $0.group.flatMap { groupsByID[$0] } })
    }

    static func move(_ task: WorkTask, to group: TaskGroup?, siblings: [WorkTask]) {
        task.group = group
        task.orderIndex = nextIndex(after: siblings.filter { $0.id != task.id })
    }

    // MARK: - Cross-task tab moves

    /// Whether Move to New Task would leave `tab`'s task with a tab of its own.
    static func canMoveToNewTask(_ tab: TaskTab) -> Bool {
        guard let task = tab.task, !tab.isPinned else { return false }
        return subtree(of: tab, in: task.tabs(inPane: tab.paneIndex)).count < task.liveTabs.count
    }

    /// Moves `tab` and its attached children into `destination`'s `pane`
    /// strip at gap `position`, or onto its end, and returns whether it did.
    /// Only the SwiftData relationship and ordering change — each tab's `id`
    /// is untouched, so `SurfaceManager` and `AgentSessionManager` (both keyed
    /// by tab id) keep serving the same running process across the move.
    ///
    /// A moved tab keeps whatever `workingDirectoryPath` it already reported: a
    /// running process cannot be redirected to `destination`'s folder.
    @discardableResult
    static func moveTab(
        _ tab: TaskTab,
        to destination: WorkTask,
        pane: Int = 0,
        at position: Int? = nil,
        selectAfterMove: Bool = true
    ) -> Bool {
        guard let source = tab.task, source.id != destination.id,
              canMove(tab, into: destination)
        else { return false }
        let strip = source.tabs(inPane: tab.paneIndex)
        let paneIndex = min(max(pane, 0), destination.paneCount - 1)
        let target = destination.tabs(inPane: paneIndex)
        guard let move = TabStripMove.transfer(
            tab.id, from: stripEntries(strip), to: stripEntries(target), toward: position
        ) else { return false }
        let movingIDs = Set(move.ids)
        let moving = strip.filter { movingIDs.contains($0.id) }

        if let lastAgent = source.lastFocusedAgentTabID, movingIDs.contains(lastAgent) {
            source.lastFocusedAgentTabID = source.orderedTabs.first { $0.kind == .agent && !movingIDs.contains($0.id) }?.id
        }
        detach(moving, from: source)

        for moved in moving {
            moved.task = destination
            CodexTerminalMonitor.shared.reparent(tabID: moved.id, taskID: destination.id)
            CommandModeRuns.shared.reparent(tabID: moved.id, taskID: destination.id)
            AgentSessionManager.shared.reparent(tabID: moved.id, taskID: destination.id)
            StatusEngine.shared.reparent(tabID: moved.id, taskID: destination.id)
            for child in PlumeSubagentStore.shared.children(of: moved.id) {
                AgentSessionManager.shared.reparent(tabID: child.id, taskID: destination.id)
                StatusEngine.shared.reparent(tabID: child.id, taskID: destination.id)
            }
            moved.paneIndex = paneIndex
        }
        var ordered = target
        ordered.insert(contentsOf: moving, at: min(move.gap, ordered.count))
        reindex(ordered)
        if moving.contains(where: { $0.kind == .agent }) { TaskIntegrationsMigration.migrate(destination) }
        if selectAfterMove {
            selectTab(tab, in: destination)
        }
        return true
    }

    /// A pinned tab never leaves its task, and a surface takes no tab
    /// from elsewhere.
    static func canMove(_ tab: TaskTab, into destination: WorkTask) -> Bool {
        !tab.isPinned && !destination.isSurface
    }

    /// Moves `tab` and its attached children into a new task of their own.
    /// Shares `moveTab`'s guarantee that the surfaces keyed by the tabs' ids
    /// are never touched.
    @discardableResult
    static func splitTabIntoNewTask(
        _ tab: TaskTab,
        in context: ModelContext,
        group: TaskGroup? = nil,
        siblings: [WorkTask]
    ) -> WorkTask? {
        guard tab.task != nil else { return nil }
        let newTask = WorkTask(title: tab.displayTitle, orderIndex: 0, group: group)
        context.insert(newTask)
        guard moveTab(tab, to: newTask) else {
            context.delete(newTask)
            return nil
        }
        place(newTask, among: siblings, in: context)
        return newTask
    }

    // MARK: - Child sessions across tasks

    /// The tab with `id` while it is open: not closed, and in a task that is
    /// not archived. Searches every task in `context`.
    static func openTab(_ id: UUID, in context: ModelContext?) -> TaskTab? {
        guard let context else { return nil }
        let tabs = (try? context.fetch(FetchDescriptor<TaskTab>(predicate: #Predicate { $0.id == id }))) ?? []
        return tabs.first { $0.isLive && $0.task?.isArchived == false }
    }

    /// The open tab that started `tab`, in any task.
    static func openParent(of tab: TaskTab) -> TaskTab? {
        guard let parentID = tab.parentTabID, parentID != tab.id else { return nil }
        if let task = tab.task, !task.isArchived, let parent = task.liveTabs.first(where: { $0.id == parentID }) {
            return parent
        }
        return ChildSessionIndex.shared.parent(parentID).flatMap { isOpen($0) ? $0 : nil }
    }

    /// The open tabs `parent` started, in any task: its own task's first, in
    /// pane order, then other tasks' in task order.
    static func openChildren(of parent: TaskTab) -> [TaskTab] {
        ChildSessionIndex.shared.children(of: parent.id)
            .filter { isOpen($0) && $0.id != parent.id && $0.parentTabID == parent.id }
            .sorted { left, right in
                let leftKey = (left.task?.id == parent.task?.id ? 0 : 1, left.task?.orderIndex ?? 0, left.paneIndex, left.orderIndex)
                let rightKey = (right.task?.id == parent.task?.id ? 0 : 1, right.task?.orderIndex ?? 0, right.paneIndex, right.orderIndex)
                return leftKey < rightKey
            }
    }

    private static func isOpen(_ tab: TaskTab) -> Bool {
        tab.isLive && tab.task?.isArchived == false
    }

    /// The tabs whose unread mark a task's sidebar row shows. A child whose
    /// parent is in the task keeps its mark on its own header.
    static func unreadSourceTabIDs(of task: WorkTask) -> [UUID] {
        let live = task.liveTabs
        let ids = Set(live.map(\.id))
        return live.filter { tab in tab.parentTabID.map { !ids.contains($0) } ?? true }.map(\.id)
    }

    /// Whether `tab` sits in its parent's run, in the same task and pane.
    static func isAttachedToParent(_ tab: TaskTab) -> Bool {
        guard let parentID = tab.parentTabID, let task = tab.task,
              let parent = task.liveTabs.first(where: { $0.id == parentID }),
              parent.paneIndex == tab.paneIndex
        else { return false }
        return grouping(of: task.tabs(inPane: tab.paneIndex)).isAttached(tab.id, to: parentID)
    }

    /// A child whose parent is open but which sits outside the parent's run:
    /// in another task or pane, or past an unrelated tab.
    static func isDetachedChild(_ tab: TaskTab) -> Bool {
        openParent(of: tab) != nil && !isAttachedToParent(tab)
    }

    static func canMoveNextToParent(_ tab: TaskTab) -> Bool {
        isDetachedChild(tab)
    }

    /// Moves a detached child, with the children attached to it, to the end
    /// of its parent's run, in the parent's task and pane. Selection follows
    /// the move it makes: a reorder leaves it alone, a pane or task change
    /// selects the child.
    static func moveNextToParent(_ tab: TaskTab) {
        guard let parent = openParent(of: tab), let destination = parent.task, !isAttachedToParent(tab) else { return }
        let strip = destination.tabs(inPane: parent.paneIndex)
        guard let end = grouping(of: strip).endOfRun(of: parent.id) else { return }
        if tab.task?.id == destination.id {
            moveTab(tab, toPane: parent.paneIndex, at: end, in: destination)
        } else {
            moveTab(tab, to: destination, pane: parent.paneIndex, at: end)
        }
    }

    // MARK: - Ordering helpers

    private static func nextIndex(after items: [some Ordered]) -> Int {
        (items.map(\.orderIndex).max() ?? -1) + 1
    }

    private static func reindex(_ items: [some Ordered]) {
        for (index, item) in items.enumerated() where item.orderIndex != index {
            item.orderIndex = index
        }
    }
}

protocol Ordered: AnyObject {
    var orderIndex: Int { get set }
}

extension TaskGroup: Ordered {}
extension WorkTask: Ordered {}
extension TaskTab: Ordered {}
