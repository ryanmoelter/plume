import Foundation
import SwiftData

@Model
final class WorkTask {
    var id: UUID = UUID()
    var title: String = ""
    /// One line the sidebar shows under the title. Empty hides it.
    var taskDescription: String = ""
    /// A `SidebarTint` raw value. Nil inherits the group's color.
    var tintRaw: String? = nil
    /// An SF Symbol name. Unlike the color, never inherited from the group.
    var iconName: String? = nil
    var orderIndex: Int = 0
    var createdAt: Date = Date()
    /// Stamped when the task is selected and again when it is left, so Home
    /// can list the most recently used first. Nil for a task never opened.
    var lastOpenedAt: Date? = nil

    /// nil means the task lives in the "Ungrouped" section.
    var group: TaskGroup?

    /// An older build's task workspace, read only by `TabWorkspaceMigration`,
    /// which clears them: each tab owns its workspace now.
    var workspaceKindRaw: String = WorkspaceKind.unset.rawValue
    var workingDirectoryPath: String?
    var repoPath: String?
    var branchName: String?
    /// `ownedWorktrees`, encoded.
    var ownedWorktreesData: Data = Data()
    /// Nil launches `claude` without `--permission-mode`, leaving the CLI's
    /// own default in charge rather than asserting one.
    var permissionModeRaw: String?

    /// Snapshot so the sidebar can show badges before any agent process is live.
    var lastStatusRaw: String = TaskStatus.notStarted.rawValue
    var isArchived: Bool = false
    /// Nil for a task archived before this field existed, or one never
    /// archived at all; the archive list treats nil as oldest.
    var archivedAt: Date? = nil

    /// Read only by `TaskIntegrationsMigration`, which moves it onto a tab,
    /// and, for a task with no agent tab, as that task's links.
    var integrationsData: Data?

    /// The record this task was imported from, namespaced by source app
    /// (`cmux:<uuid>`), so a second import skips it. Nil for a task Plume
    /// created itself.
    ///
    /// An imported task shares its directory with the app it came from, which
    /// still believes it owns it — so anything that deletes a worktree has to
    /// account for that.
    var importedStableID: String?

    @Relationship(deleteRule: .cascade, inverse: \TaskTab.task)
    var tabs: [TaskTab] = []
    var selectedTabID: UUID?
    /// Which agent tab's title stands in for the task in the sidebar, so
    /// dipping into a terminal tab doesn't relabel the row.
    var lastFocusedAgentTabID: UUID?
    /// The last summary of this task's chat titles (`TaskTitleSummarizer`)
    /// and the sorted titles it was made from, so a relaunch shows it without
    /// waiting on the model.
    var summarizedTitle: String? = nil
    var summarizedChatTitles: [String] = []
    /// Each pane's selected tab, left to right, as comma-separated UUIDs.
    /// `selectedTabID` is the focused pane's and wins over its entry here.
    /// Only `TaskStore` writes it.
    var paneSelectedTabIDsRaw: String = ""
    /// The leading pane's share of the detail width.
    var splitFraction: Double = 0.5
    /// A `TaskSurfaceKind` raw value for a task that backs one of Plume's own
    /// sidebar entries rather than standing for work. Every task list leaves
    /// such a task out. Nil for an ordinary task.
    var surfaceKindRaw: String? = nil

    init(title: String, orderIndex: Int, group: TaskGroup? = nil) {
        self.id = UUID()
        self.title = title
        self.orderIndex = orderIndex
        self.createdAt = Date()
        self.group = group
    }

    var tint: SidebarTint? {
        get { tintRaw.flatMap(SidebarTint.init(rawValue:)) }
        set { tintRaw = newValue?.rawValue }
    }

    var permissionMode: PermissionMode? {
        get { permissionModeRaw.flatMap(PermissionMode.init(rawValue:)) }
        set { permissionModeRaw = newValue?.rawValue }
    }

    var surfaceKind: TaskSurfaceKind? {
        get { surfaceKindRaw.flatMap(TaskSurfaceKind.init(rawValue:)) }
        set { surfaceKindRaw = newValue?.rawValue }
    }

    var isSurface: Bool { surfaceKindRaw != nil }

    var isIssuesSurface: Bool { surfaceKind == .issues }

    var isReviewsSurface: Bool { surfaceKind == .reviews }

    /// The tasks the sidebar lists: not archived, and no surface.
    nonisolated static let listedPredicate = #Predicate<WorkTask> { !$0.isArchived && $0.surfaceKindRaw == nil }

    var lastStatus: TaskStatus {
        get { TaskStatus(migratingRawValue: lastStatusRaw) }
        set { lastStatusRaw = newValue.rawValue }
    }

    /// The worktrees Plume created for this task's tabs, oldest first.
    var ownedWorktrees: [OwnedWorktree] {
        get { (try? JSONDecoder().decode([OwnedWorktree].self, from: ownedWorktreesData)) ?? [] }
        set { ownedWorktreesData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }

    func recordOwnedWorktree(_ worktree: OwnedWorktree) {
        guard !ownedWorktrees.contains(where: { $0.path == worktree.path }) else { return }
        ownedWorktrees.append(worktree)
    }

    /// Every tab, pane by pane, each pane in strip order.
    var orderedTabs: [TaskTab] {
        Self.inPaneOrder(tabs)
    }

    /// `tabs` without any tab that is deleted or outside a context. Deleting
    /// a task leaves its cascade-deleted tabs listed in `tabs`, and reading a
    /// property of one can trap, so the sidebar reads this instead.
    var liveTabs: [TaskTab] {
        tabs.filter(\.isLive)
    }

    var orderedLiveTabs: [TaskTab] {
        Self.inPaneOrder(liveTabs)
    }

    /// Each repository the tabs are in, once, in tab order.
    var tabRepositories: [String] {
        var repositories: [String] = []
        for repository in orderedLiveTabs.compactMap(\.repoPath) where !repositories.contains(repository) {
            repositories.append(repository)
        }
        return repositories
    }

    private static func inPaneOrder(_ tabs: [TaskTab]) -> [TaskTab] {
        tabs.sorted { ($0.paneIndex, $0.orderIndex) < ($1.paneIndex, $1.orderIndex) }
    }

    /// `TaskStore` keeps `TaskTab.paneIndex` dense, so the highest one
    /// counts the panes.
    var paneCount: Int {
        (tabs.map(\.paneIndex).max() ?? 0) + 1
    }

    var isSplit: Bool { paneCount > 1 }

    var focusedPane: Int {
        tabs.first { $0.id == selectedTabID }?.paneIndex ?? 0
    }

    /// In strip order.
    func tabs(inPane pane: Int) -> [TaskTab] {
        tabs.filter { $0.paneIndex == pane }.sorted { $0.orderIndex < $1.orderIndex }
    }

    /// Every pane's tabs, left to right. Each read regroups, so a view body
    /// reads it once and passes it down.
    var panes: [[TaskTab]] {
        let ordered = orderedTabs
        return (0..<paneCount).map { pane in ordered.filter { $0.paneIndex == pane } }
    }

    var paneSelectedTabIDs: [UUID?] {
        get {
            guard !paneSelectedTabIDsRaw.isEmpty else { return [] }
            return paneSelectedTabIDsRaw.split(separator: ",", omittingEmptySubsequences: false)
                .map { UUID(uuidString: String($0)) }
        }
        set { paneSelectedTabIDsRaw = newValue.map { $0?.uuidString ?? "" }.joined(separator: ",") }
    }

    /// The tab each pane shows, left to right. Unsplit, that is the focused
    /// tab alone, or nothing when none is selected.
    var paneTabIDs: [UUID] {
        paneTabIDs(in: panes)
    }

    /// `paneTabIDs` for `panes` already read from this task.
    func paneTabIDs(in panes: [[TaskTab]]) -> [UUID] {
        guard panes.count > 1 else { return selectedTabID.map { [$0] } ?? [] }
        return Self.paneTabIDs(in: panes.map { $0.map(\.id) }, selected: selectedTabID, remembered: paneSelectedTabIDs)
    }

    /// `paneTabIDs` for a given selection, with `panes` as tab IDs.
    static func paneTabIDs(in panes: [[UUID]], selected selectedTabID: UUID?, remembered: [UUID?]) -> [UUID] {
        guard panes.count > 1 else { return selectedTabID.map { [$0] } ?? [] }
        return panes.enumerated().compactMap { index, ids in
            if let selectedTabID, ids.contains(selectedTabID) { return selectedTabID }
            if remembered.indices.contains(index), let id = remembered[index], ids.contains(id) { return id }
            return ids.first
        }
    }

    /// Never had an agent session — not merely idle right now.
    /// `TaskStatus.notStarted` also covers a task that ran and lost its
    /// process to relaunch, so it can't tell "never started" from "was
    /// running, now nothing to show." An `agentSessionID` is the durable
    /// record of a session ever having run; its absence on every agent tab is
    /// what "never started" actually means.
    var hasNeverStarted: Bool {
        !liveTabs.contains(where: \.hasAgentSession)
    }
}

/// Which sidebar entry a surface task backs.
nonisolated enum TaskSurfaceKind: String {
    case reviews
    case issues
}
