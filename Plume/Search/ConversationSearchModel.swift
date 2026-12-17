import Foundation
import Observation
import os
import SwiftData

/// Search across every Claude tab's conversation, behind the sidebar's
/// search field. `docs/search.md` is the reference.
///
/// The main actor only snapshots the tabs from SwiftData and publishes
/// results. Reading transcripts and every SQLite call run off it, in
/// `ConversationSearchIndex`. One instance serves the app, so the field's
/// query and the index outlive any view.
@MainActor
@Observable
final class ConversationSearchModel {
    static let shared = ConversationSearchModel(index: ConversationSearchIndex(url: AppPaths.searchIndexFile))

    struct Progress: Equatable {
        var done: Int
        var total: Int
    }

    private(set) var query = ""
    /// Nil until a search for `query` publishes.
    private(set) var results: ConversationSearchResults?
    private(set) var selectedRowID: String?
    /// Set while a refresh reads transcripts the index has never held.
    private(set) var indexing: Progress?
    /// Bumped to put the keyboard in the field.
    private(set) var focusRequest = 0

    @ObservationIgnored private var handledFocusRequest = 0
    @ObservationIgnored private let index: ConversationSearchIndex
    /// The tabs to search, read from SwiftData when a search or refresh starts.
    @ObservationIgnored private var snapshot: () -> [ConversationSearchTab] = { [] }
    @ObservationIgnored private var opener: (ConversationSearchHit, String) -> Void = { _, _ in }
    @ObservationIgnored private var searchJob: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var refreshJob: Task<Void, Never>?
    @ObservationIgnored private var refreshRequested = false
    @ObservationIgnored private var isInstalled = false

    static let searchDelay = Duration.milliseconds(150)
    /// Long enough to stay out of launch's way.
    static let launchRefreshDelay = Duration.seconds(3)
    static let focusRefreshDelay = Duration.milliseconds(300)

    init(index: ConversationSearchIndex) {
        self.index = index
    }

    var isActive: Bool { !query.isEmpty }

    var isQueryTooShort: Bool {
        isActive && query.count < ConversationSearchDatabase.minimumQueryLength
    }

    var wantsFieldFocus: Bool { handledFocusRequest < focusRequest }

    var selectedRow: ConversationSearchRow? {
        results?.rows.first { $0.id == selectedRowID }
    }

    /// Hooks the model to the window's tabs and navigation, and starts the
    /// first refresh. Later calls only replace the hooks.
    func install(
        tabs: @escaping () -> [ConversationSearchTab],
        open: @escaping (ConversationSearchHit, String) -> Void
    ) {
        snapshot = tabs
        opener = open
        guard !isInstalled else { return }
        isInstalled = true
        scheduleRefresh(after: Self.launchRefreshDelay)
    }

    // MARK: - Field

    func requestFocus() {
        focusRequest += 1
    }

    func fieldDidTakeFocus() {
        handledFocusRequest = focusRequest
        scheduleRefresh(after: Self.focusRefreshDelay)
    }

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        searchJob?.cancel()
        generation += 1
        guard !newQuery.isEmpty else {
            results = nil
            selectedRowID = nil
            return
        }
        searchJob = Task { [weak self] in
            try? await Task.sleep(for: Self.searchDelay)
            guard !Task.isCancelled else { return }
            await self?.search()
        }
    }

    func clear() {
        setQuery("")
    }

    func moveSelection(by offset: Int) {
        guard let rows = results?.rows, !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selectedRowID }
        let next = current.map { min(max($0 + offset, 0), rows.count - 1) } ?? (offset >= 0 ? 0 : rows.count - 1)
        selectedRowID = rows[next].id
    }

    func openSelected() {
        guard let row = selectedRow else { return }
        open(row)
    }

    func open(_ row: ConversationSearchRow) {
        selectedRowID = row.id
        guard let results, let hit = results.hit(for: row) else { return }
        let wasArchived = results.group(hit.taskID)?.isArchived == true
        // The live query may be newer than the rows shown.
        opener(hit, results.query)
        // The task moved out of the archive.
        if wasArchived { searchAgain() }
    }

    // MARK: - Searching

    private func searchAgain() {
        guard isActive else { return }
        searchJob?.cancel()
        searchJob = Task { [weak self] in await self?.search() }
    }

    private func search() async {
        generation += 1
        let searched = generation
        let query = query
        guard query.count >= ConversationSearchDatabase.minimumQueryLength else {
            publish(ConversationSearchResults(query: query))
            return
        }
        let tabs = Dictionary(snapshot().map { ($0.tabID, $0) }, uniquingKeysWith: { first, _ in first })
        let found = await index.search(query, tabs: tabs)
        guard searched == generation, query == self.query else { return }
        publish(found)
    }

    private func publish(_ found: ConversationSearchResults) {
        let rows = found.rows
        if !rows.contains(where: { $0.id == selectedRowID }) { selectedRowID = rows.first?.id }
        results = found
    }

    // MARK: - Indexing

    /// Coalesces with a refresh already waiting or running: one that is
    /// running finishes, then refreshes once more.
    func scheduleRefresh(after delay: Duration) {
        guard refreshJob == nil else {
            refreshRequested = true
            return
        }
        refreshJob = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.refresh()
            guard let self else { return }
            refreshJob = nil
            if refreshRequested {
                refreshRequested = false
                scheduleRefresh(after: Self.focusRefreshDelay)
            }
        }
    }

    /// Live tabs first; archived tabs after them, at a lower priority. Each
    /// pass re-runs the search showing, so its results arrive as it lands.
    func refresh() async {
        let tabs = snapshot()
        let index = index
        await index.prune(keeping: Set(tabs.map(\.tabID)))
        let known = await index.indexedTabIDs()
        let isFirstBuild = tabs.contains { !known.contains($0.tabID) && $0.transcriptPath != nil }
        let live = tabs.filter { !$0.isArchived }
        let archived = tabs.filter(\.isArchived)
        if isFirstBuild { indexing = Progress(done: 0, total: tabs.count) }
        for (pass, priority, offset) in [(live, TaskPriority.utility, 0), (archived, .background, live.count)] {
            let began = ContinuousClock.now
            let stats = await Task.detached(priority: priority) {
                await ConversationSearchIndexer.refresh(pass, in: index) { done in
                    guard isFirstBuild else { return }
                    await MainActor.run { [weak self] in
                        self?.indexing = Progress(done: offset + done, total: tabs.count)
                    }
                }
            }.value
            let elapsed = ContinuousClock.now - began
            Log.search.info("""
                Search index refresh: \(pass.first?.isArchived == true ? "archived" : "live", privacy: .public) \
                checked \(stats.checked) read \(stats.indexed) removed \(stats.removed) \
                messages \(stats.messages) in \(elapsed.formatted(.units(allowed: [.milliseconds])), privacy: .public)
                """)
            if stats.indexed > 0 || stats.removed > 0 { searchAgain() }
        }
        indexing = nil
    }
}

extension ConversationSearchTab {
    /// Every Claude agent tab in `tasks` that has a conversation, live tasks
    /// before archived ones and the most recently opened task first.
    static func snapshot(of tasks: [WorkTask]) -> [ConversationSearchTab] {
        let ordered = tasks.filter { !$0.isSurface }.sorted { lhs, rhs in
            if lhs.isArchived != rhs.isArchived { return !lhs.isArchived }
            return (lhs.lastOpenedAt ?? .distantPast) > (rhs.lastOpenedAt ?? .distantPast)
        }
        return ordered.flatMap { task -> [ConversationSearchTab] in
            let tabs = task.orderedLiveTabs.filter { tab in
                tab.kind == .agent && tab.provider == .claudeCode
                    && (tab.sessionJSONLPath?.isEmpty == false || tab.agentSessionID?.isEmpty == false)
            }
            let taskTitle = TitleStore.shared.displayTitle(for: task)
            return tabs.map { tab in
                ConversationSearchTab(
                    tabID: tab.id,
                    taskID: task.id,
                    taskTitle: taskTitle,
                    tabTitle: TitleStore.shared.displayTitle(forTab: tab) ?? tab.displayTitle,
                    isArchived: task.isArchived,
                    namesTab: tabs.count > 1,
                    showsChat: tab.transport == .headless,
                    transcriptPath: tab.sessionJSONLPath.flatMap { $0.isEmpty ? nil : $0 },
                    sessionID: tab.agentSessionID.flatMap { $0.isEmpty ? nil : $0 },
                    workingDirectory: tab.workingDirectoryPath
                )
            }
        }
    }

    static func snapshot(in context: ModelContext) -> [ConversationSearchTab] {
        snapshot(of: (try? context.fetch(FetchDescriptor<WorkTask>())) ?? [])
    }
}
