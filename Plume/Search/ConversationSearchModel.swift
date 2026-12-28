import Foundation
import Observation
import os
import SwiftData

/// The index behind every window's search, and the refreshes that keep it
/// current. `docs/search.md` is the reference.
///
/// One instance serves the app. Each window's `ConversationSearchModel`
/// holds its own query and results and searches through this one.
@MainActor
@Observable
final class ConversationSearchService {
    static let shared = ConversationSearchService(index: ConversationSearchIndex(url: AppPaths.searchIndexFile))

    struct Progress: Equatable {
        var done: Int
        var total: Int
    }

    /// Set while a refresh reads transcripts the index has never held.
    private(set) var indexing: Progress?

    @ObservationIgnored let index: ConversationSearchIndex
    /// The tabs to search, read from SwiftData when a search or refresh starts.
    @ObservationIgnored private(set) var snapshot: () -> [ConversationSearchTab] = { [] }
    @ObservationIgnored private var models: [WeakModel] = []
    @ObservationIgnored private(set) var refreshJob: Task<Void, Never>?
    @ObservationIgnored private var fullRefreshRequested = false
    @ObservationIgnored private var changedLiveTabs = Set<UUID>()
    @ObservationIgnored private var observedCodexRevisions: [UUID: UInt64] = [:]
    @ObservationIgnored private var observedAntigravityRevisions: [UUID: UInt64] = [:]
    @ObservationIgnored private var watchesCodex = false
    @ObservationIgnored private var watchesAntigravity = false
    @ObservationIgnored private var isInstalled = false
    @ObservationIgnored private var lastRepair: ContinuousClock.Instant?
    /// A search that met the damage shows no messages, even if the rows
    /// survived and the refresh finds nothing to do.
    @ObservationIgnored private var searchesNeedRepair = false
    @ObservationIgnored private var repairJob: Task<Void, Never>?
    @ObservationIgnored private let repairInterval: Duration
    @ObservationIgnored private let codexStore: CodexItemStore
    @ObservationIgnored private let antigravityStore: AntigravityItemStore
    @ObservationIgnored private let codexHistory: @Sendable (UUID, String) async -> CodexHistoryCache.Snapshot?
    @ObservationIgnored private let antigravityHistory: @Sendable (UUID, String) async -> AntigravityHistoryCache.Snapshot?
    @ObservationIgnored private let launchRefreshDelay: Duration
    @ObservationIgnored private let liveChangeDebounce: Duration
    @ObservationIgnored private let liveRefreshDelay: Duration

    /// Long enough to stay out of launch's way.
    static let launchRefreshDelay = Duration.seconds(3)
    static let focusRefreshDelay = Duration.milliseconds(300)

    init(
        index: ConversationSearchIndex,
        codexStore: CodexItemStore = .shared,
        antigravityStore: AntigravityItemStore = .shared,
        codexHistory: @escaping @Sendable (UUID, String) async -> CodexHistoryCache.Snapshot? = CodexRootHistory.read,
        antigravityHistory: @escaping @Sendable (UUID, String) async -> AntigravityHistoryCache.Snapshot? = AntigravityRootHistory.read,
        launchRefreshDelay: Duration = ConversationSearchService.launchRefreshDelay,
        liveChangeDebounce: Duration = .milliseconds(300),
        liveRefreshDelay: Duration = .seconds(1),
        repairInterval: Duration = .seconds(30)
    ) {
        self.repairInterval = repairInterval
        self.index = index
        self.codexStore = codexStore
        self.antigravityStore = antigravityStore
        self.codexHistory = codexHistory
        self.antigravityHistory = antigravityHistory
        self.launchRefreshDelay = launchRefreshDelay
        self.liveChangeDebounce = liveChangeDebounce
        self.liveRefreshDelay = liveRefreshDelay
    }

    /// Sets where the tabs come from and starts the first refresh. Later
    /// calls do nothing.
    func install(tabs: @escaping () -> [ConversationSearchTab]) {
        guard !isInstalled else { return }
        isInstalled = true
        snapshot = tabs
        scheduleRefresh(after: launchRefreshDelay)
        Task { [index] in
            await index.setOnDamage { [weak self] in
                Task { @MainActor in self?.indexWasDamaged() }
            }
        }
    }

    /// Refills the index. A disk that keeps failing gets one try per
    /// interval, so it can't keep a refresh running forever.
    func indexWasDamaged() {
        guard repairJob == nil else { return }
        let next = lastRepair.map { $0 + repairInterval }
        repairJob = Task { [weak self] in
            if let next { try? await Task.sleep(until: next) }
            guard let self else { return }
            repairJob = nil
            lastRepair = .now
            searchesNeedRepair = true
            scheduleRefresh(after: Self.focusRefreshDelay)
        }
    }

    func register(_ model: ConversationSearchModel) {
        models.removeAll { $0.model == nil || $0.model === model }
        models.append(WeakModel(model: model))
    }

    /// Re-runs every window's search, for a change to the index or to the tabs.
    func searchesAreStale() {
        for model in models.compactMap(\.model) { model.searchAgain() }
    }

    /// For Esc in a composer: whether a window took the keyboard back to its
    /// search field because Return opened this tab from it.
    func returnToSearch(fromTab tabID: UUID) -> Bool {
        for model in models.compactMap(\.model) where model.returnToSearch(fromTab: tabID) {
            return true
        }
        return false
    }

    /// Typing in or sending from the composer keeps its Esc for the composer.
    func composerDidEdit(tabID: UUID) {
        for model in models.compactMap(\.model) { model.composerDidEdit(tabID: tabID) }
    }

    private struct WeakModel {
        weak var model: ConversationSearchModel?
    }

    /// Coalesces with a refresh already waiting or running: one that is
    /// running finishes, then refreshes once more.
    func scheduleRefresh(after delay: Duration) {
        fullRefreshRequested = true
        startRefresh(after: delay)
    }

    func watchLiveStoresWhileSearching() {
        watchCodexWhileSearching()
        watchAntigravityWhileSearching()
    }

    func watchCodexWhileSearching() {
        guard !watchesCodex else { return }
        watchesCodex = true
        let debounce = liveChangeDebounce
        let previous = withObservationTracking {
            codexStore.contentRevisions
        } onChange: { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(for: debounce)
                self?.codexDidChange()
            }
        }
        observedCodexRevisions = previous
    }

    func watchAntigravityWhileSearching() {
        guard !watchesAntigravity else { return }
        watchesAntigravity = true
        let debounce = liveChangeDebounce
        let previous = withObservationTracking {
            antigravityStore.contentRevisions
        } onChange: { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(for: debounce)
                self?.antigravityDidChange()
            }
        }
        observedAntigravityRevisions = previous
    }

    private func codexDidChange() {
        watchesCodex = false
        guard models.contains(where: { $0.model?.isActive == true }) else { return }
        let previous = observedCodexRevisions
        watchCodexWhileSearching()
        let current = observedCodexRevisions
        changedLiveTabs.formUnion(Set(previous.keys).union(current.keys).filter { previous[$0] != current[$0] })
        if !changedLiveTabs.isEmpty { startRefresh(after: liveRefreshDelay) }
    }

    private func antigravityDidChange() {
        watchesAntigravity = false
        guard models.contains(where: { $0.model?.isActive == true }) else { return }
        let previous = observedAntigravityRevisions
        watchAntigravityWhileSearching()
        let current = observedAntigravityRevisions
        changedLiveTabs.formUnion(Set(previous.keys).union(current.keys).filter { previous[$0] != current[$0] })
        if !changedLiveTabs.isEmpty { startRefresh(after: liveRefreshDelay) }
    }

    private func startRefresh(after delay: Duration) {
        guard refreshJob == nil else { return }
        refreshJob = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            let changed = changedLiveTabs
            let full = fullRefreshRequested
            changedLiveTabs.removeAll()
            fullRefreshRequested = false
            let repairsSearches = searchesNeedRepair
            searchesNeedRepair = false
            await refresh(only: full ? nil : changed)
            if repairsSearches { searchesAreStale() }
            refreshJob = nil
            if fullRefreshRequested || !changedLiveTabs.isEmpty {
                startRefresh(after: Self.focusRefreshDelay)
            }
        }
    }

    /// Live tabs first; archived tabs after them, at a lower priority. Each
    /// pass re-runs the searches showing, so their results arrive as it lands.
    func refresh(only changed: Set<UUID>? = nil) async {
        let all = snapshot().filter(\.indexesMessages)
        let tabs = changed.map { ids in
            all.filter { ($0.isHeadlessCodex || $0.isHeadlessAntigravity) && ids.contains($0.tabID) }
        } ?? all
        let index = index
        let codexHistory = codexHistory
        let antigravityHistory = antigravityHistory
        let known = await index.indexedTabIDs()
        if changed == nil {
            let retained = Set(all.map(\.tabID))
            if !known.isSubset(of: retained) {
                await index.prune(keeping: retained)
                searchesAreStale()
            }
        }
        let isFirstBuild = tabs.contains {
            !known.contains($0.tabID) && ($0.transcriptPath != nil || $0.isHeadlessCodex || $0.isHeadlessAntigravity)
        }
        let live = tabs.filter { !$0.isArchived }
        let archived = tabs.filter(\.isArchived)
        if isFirstBuild { indexing = Progress(done: 0, total: tabs.count) }
        for (pass, priority, offset) in [(live, TaskPriority.utility, 0), (archived, .background, live.count)] {
            let began = ContinuousClock.now
            let stats = await Task.detached(priority: priority) {
                await ConversationSearchIndexer.refresh(
                    pass,
                    in: index,
                    codexHistory: codexHistory,
                    antigravityHistory: antigravityHistory,
                    progress: { done in
                        guard isFirstBuild else { return }
                        await MainActor.run { [weak self] in
                            self?.indexing = Progress(done: offset + done, total: tabs.count)
                        }
                    }
                )
            }.value
            let elapsed = ContinuousClock.now - began
            Log.search.info("""
                Search index refresh: \(pass.first?.isArchived == true ? "archived" : "live", privacy: .public) \
                checked \(stats.checked) read \(stats.indexed) removed \(stats.removed) \
                messages \(stats.messages) in \(elapsed.formatted(.units(allowed: [.milliseconds])), privacy: .public)
                """)
            if stats.indexed > 0 || stats.removed > 0 { searchesAreStale() }
        }
        indexing = nil
    }
}

/// How a search hit is shown.
nonisolated enum ConversationSearchOpening {
    /// For the arrow keys: the hit's task and tab come up, and the keyboard
    /// stays in the search field.
    case preview
    /// For Return or a click: the keyboard goes to the tab's composer.
    case open
}

/// The chats' find bars, as the search sees them: a preview opens one, and
/// the search closes it again once the preview no longer matches.
struct ConversationSearchFindBars {
    var isOpen: (UUID) -> Bool
    /// Closes the tab's bar if it still shows this query, leaving the
    /// keyboard where it is.
    var close: (UUID, String) -> Void

    static let chat = ConversationSearchFindBars(
        isOpen: { ChatFindModel.forTab($0).isOpen },
        close: { tabID, query in
            let find = ChatFindModel.forTab(tabID)
            guard find.isOpen, find.query == query else { return }
            find.close(focusingComposer: false)
        }
    )
}

/// Where a window was, so clearing a search can put it back after previews
/// moved it.
struct ConversationSearchOrigin: Equatable {
    var selection: SidebarSelection?
    var tabID: UUID?
}

/// One window's search across conversations, behind its sidebar's field.
///
/// The main actor only snapshots the tabs from SwiftData and publishes
/// results. Reading transcripts and every SQLite call run off it, in
/// `ConversationSearchIndex`.
@MainActor
@Observable
final class ConversationSearchModel {
    private(set) var query = ""
    /// Nil until a search for `query` publishes.
    private(set) var results: ConversationSearchResults?
    private(set) var selectedRowID: String?
    /// Bumped to put the keyboard in the field.
    private(set) var focusRequest = 0
    /// The tab Return last opened, whose composer sends Esc back to the field.
    private(set) var returnTabID: UUID?

    /// Whether the field keeps the keyboard when a preview switches tasks
    /// under it, rather than a pane claiming it.
    @ObservationIgnored private(set) var holdsFieldFocus = false
    @ObservationIgnored private(set) var previewJob: Task<Void, Never>?
    @ObservationIgnored private var handledFocusRequest = 0
    @ObservationIgnored private let service: ConversationSearchService
    @ObservationIgnored private let previewDelay: Duration
    @ObservationIgnored private var opener: (ConversationSearchHit, String, ConversationSearchOpening) -> Void = { _, _, _ in }
    @ObservationIgnored private var findBars = ConversationSearchFindBars.chat
    @ObservationIgnored private var currentOrigin: () -> ConversationSearchOrigin? = { nil }
    @ObservationIgnored private var restore: (ConversationSearchOrigin) -> Void = { _ in }
    /// Where the window was before the first preview, until a hit is opened
    /// or the user moves elsewhere.
    @ObservationIgnored private(set) var origin: ConversationSearchOrigin?
    @ObservationIgnored private var previewedTabID: UUID?
    /// The find bars a preview opened, by tab, with the query each shows.
    /// A bar the user had open already is theirs, and stays out.
    @ObservationIgnored private(set) var previewFindBars: [UUID: String] = [:]
    @ObservationIgnored private var searchJob: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    static let searchDelay = Duration.milliseconds(150)
    /// Holding an arrow key switches tasks only once it lets go.
    static let previewDelay = Duration.milliseconds(120)

    init(service: ConversationSearchService = .shared, previewDelay: Duration = ConversationSearchModel.previewDelay) {
        self.service = service
        self.previewDelay = previewDelay
    }

    /// Shorter queries match nothing, so the sidebar stays as it is.
    var isActive: Bool { query.count >= ConversationSearchDatabase.minimumQueryLength }

    var indexing: ConversationSearchService.Progress? { service.indexing }

    var wantsFieldFocus: Bool { handledFocusRequest < focusRequest }

    /// Only for the query's own results: until they publish, the previous
    /// query's emptiness says nothing about this one.
    var showsNoResults: Bool {
        guard let results, isActive else { return false }
        return results.isEmpty && results.query == query
    }

    var selectedRow: ConversationSearchRow? {
        results?.rows.first { $0.id == selectedRowID }
    }

    /// Hooks the model to its window's navigation. Later calls replace it.
    func install(
        open: @escaping (ConversationSearchHit, String, ConversationSearchOpening) -> Void,
        findBars: ConversationSearchFindBars = .chat,
        origin: @escaping () -> ConversationSearchOrigin? = { nil },
        restore: @escaping (ConversationSearchOrigin) -> Void = { _ in }
    ) {
        opener = open
        self.findBars = findBars
        currentOrigin = origin
        self.restore = restore
        service.register(self)
    }

    // MARK: - Field

    func requestFocus() {
        focusRequest += 1
    }

    func fieldDidTakeFocus() {
        handledFocusRequest = focusRequest
        service.scheduleRefresh(after: ConversationSearchService.focusRefreshDelay)
    }

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        searchJob?.cancel()
        cancelPreview()
        closePreviewFindBars()
        generation += 1
        guard isActive else {
            results = nil
            selectedRowID = nil
            if newQuery.isEmpty { leaveSearch() }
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

    /// Puts back what previews moved away from, unless a hit was opened.
    private func leaveSearch() {
        returnTabID = nil
        previewedTabID = nil
        guard let origin else { return }
        self.origin = nil
        restore(origin)
    }

    /// Previews the newly selected hit once the arrows pause.
    func moveSelection(by offset: Int) {
        guard let rows = results?.rows, !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selectedRowID }
        let next = current.map { min(max($0 + offset, 0), rows.count - 1) } ?? (offset >= 0 ? 0 : rows.count - 1)
        guard next != current else { return }
        selectedRowID = rows[next].id
        schedulePreview(of: rows[next])
    }

    /// Return: opens the hit, and Esc in its composer comes back here.
    func openSelected() {
        guard let row = selectedRow else { return }
        open(row, returnsOnEscape: true)
    }

    func open(_ row: ConversationSearchRow, returnsOnEscape: Bool = false) {
        cancelPreview()
        selectedRowID = row.id
        guard var results, let hit = results.hit(for: row) else { return }
        let wasArchived = results.group(hit.taskID)?.isArchived == true
        returnTabID = returnsOnEscape ? hit.tabID : nil
        origin = nil
        previewedTabID = nil
        releasePreviewFindBar(for: hit)
        // The live query may be newer than the rows shown.
        opener(hit, results.query, .open)
        if wasArchived {
            results.unarchive(hit.taskID)
            self.results = results
            service.searchesAreStale()
        }
    }

    /// An archived hit is left for Return, since opening it unarchives its task.
    private func schedulePreview(of row: ConversationSearchRow) {
        cancelPreview()
        guard let results, let hit = results.hit(for: row),
              results.group(hit.taskID)?.isArchived != true
        else { return }
        holdsFieldFocus = true
        let delay = previewDelay
        previewJob = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, selectedRowID == row.id else { return }
            let tabID = hit.tabID
            if hit.messageID == nil { releasePreviewFindBar(for: hit) }
            let wasOpen = findBars.isOpen(tabID)
            if origin == nil { origin = currentOrigin() }
            previewedTabID = tabID
            opener(hit, results.query, .preview)
            if hit.messageID != nil, findBars.isOpen(tabID), !wasOpen || previewFindBars[tabID] != nil {
                previewFindBars[tabID] = results.query
            }
        }
    }

    /// A message hit keeps the bar a preview opened, as the user's now. A
    /// title match lands on no message, so the bar closes.
    private func releasePreviewFindBar(for hit: ConversationSearchHit) {
        guard let query = previewFindBars.removeValue(forKey: hit.tabID) else { return }
        if hit.messageID == nil { findBars.close(hit.tabID, query) }
    }

    private func closePreviewFindBars() {
        let bars = previewFindBars
        previewFindBars = [:]
        for (tabID, query) in bars { findBars.close(tabID, query) }
    }

    private func cancelPreview() {
        previewJob?.cancel()
        previewJob = nil
        holdsFieldFocus = false
    }

    // MARK: - Esc from the composer

    func returnToSearch(fromTab tabID: UUID) -> Bool {
        guard isActive, returnTabID == tabID else { return false }
        returnTabID = nil
        requestFocus()
        return true
    }

    /// Typing is the user acting where they are, so clearing the search
    /// leaves them there.
    func composerDidEdit(tabID: UUID) {
        if returnTabID == tabID { returnTabID = nil }
        origin = nil
        previewedTabID = nil
    }

    /// For Esc, a nil tab, such as Home, is not a different tab. For the
    /// origin, anything but the previewed tab is the user moving elsewhere.
    func focusedTabDidChange(to tabID: UUID?) {
        if tabID != previewedTabID { origin = nil }
        guard let tabID, tabID != returnTabID else { return }
        returnTabID = nil
    }

    // MARK: - Searching

    func searchAgain() {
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
        service.watchLiveStoresWhileSearching()
        let found = await service.index.search(query, tabs: service.snapshot())
        guard searched == generation, query == self.query else { return }
        publish(found)
    }

    private func publish(_ found: ConversationSearchResults) {
        let rows = found.rows
        if !rows.contains(where: { $0.id == selectedRowID }) { selectedRowID = rows.first?.id }
        if found.isEmpty { closePreviewFindBars() }
        results = found
    }
}

extension ConversationSearchTab {
    /// Every tab in `tasks`, for their titles, live tasks before archived
    /// ones and the most recently opened task first. Only supported agent tabs
    /// with a conversation index their messages.
    static func snapshot(of tasks: [WorkTask]) -> [ConversationSearchTab] {
        let ordered = tasks.filter { !$0.isSurface }.sorted { lhs, rhs in
            if lhs.isArchived != rhs.isArchived { return !lhs.isArchived }
            return (lhs.lastOpenedAt ?? .distantPast) > (rhs.lastOpenedAt ?? .distantPast)
        }
        return ordered.flatMap { task -> [ConversationSearchTab] in
            let tabs = task.orderedLiveTabs
            let indexedCount = tabs.count(where: indexesMessages)
            let taskTitle = TitleStore.shared.displayTitle(for: task)
            return tabs.map { tab in
                ConversationSearchTab(
                    tabID: tab.id,
                    taskID: task.id,
                    taskTitle: taskTitle,
                    tabTitle: TitleStore.shared.displayTitle(forTab: tab) ?? tab.displayTitle,
                    isArchived: task.isArchived,
                    namesTab: indexedCount > 1,
                    showsChat: tab.kind == .agent && tab.transport == .headless,
                    indexesMessages: indexesMessages(tab),
                    isHeadlessCodex: tab.kind == .agent && tab.provider == .codex && tab.transport == .headless,
                    isHeadlessAntigravity: tab.kind == .agent && tab.provider == .antigravity && tab.transport == .headless,
                    transcriptPath: tab.sessionJSONLPath.flatMap { $0.isEmpty ? nil : $0 },
                    sessionID: tab.agentSessionID.flatMap { $0.isEmpty ? nil : $0 },
                    workingDirectory: tab.workingDirectoryPath
                )
            }
        }
    }

    private static func indexesMessages(_ tab: TaskTab) -> Bool {
        guard tab.kind == .agent else { return false }
        switch tab.provider {
        case .claudeCode: return tab.sessionJSONLPath?.isEmpty == false || tab.agentSessionID?.isEmpty == false
        case .codex: return tab.transport == .headless && tab.agentSessionID?.isEmpty == false
        case .antigravity: return tab.transport == .headless && tab.agentSessionID?.isEmpty == false
        }
    }

    static func snapshot(in context: ModelContext) -> [ConversationSearchTab] {
        snapshot(of: (try? context.fetch(FetchDescriptor<WorkTask>())) ?? [])
    }
}
