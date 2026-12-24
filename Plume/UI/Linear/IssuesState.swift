import Foundation
import Observation

enum IssueSort: String, CaseIterable {
    case updated = "Updated"
    case priority = "Priority"
    case status = "Status"
    case identifier = "Identifier"

    private static let workflow: [LinearStateType] = [.triage, .backlog, .unstarted, .started, .completed, .canceled, .duplicate]

    func precedes(_ a: LinearBrowserIssue, _ b: LinearBrowserIssue) -> Bool {
        switch self {
        case .priority where a.priority != b.priority:
            return (a.priority == 0 ? 0 : 5 - a.priority) < (b.priority == 0 ? 0 : 5 - b.priority)
        case .status:
            let lhs = Self.workflow.firstIndex(of: a.issue.stateType) ?? Self.workflow.count
            let rhs = Self.workflow.firstIndex(of: b.issue.stateType) ?? Self.workflow.count
            if lhs != rhs { return lhs < rhs }
            if a.issue.stateName != b.issue.stateName { return a.issue.stateName < b.issue.stateName }
        case .updated where a.updatedAt != b.updatedAt:
            return a.updatedAt < b.updatedAt
        default: break
        }
        return a.issue.identifier.localizedStandardCompare(b.issue.identifier) == .orderedAscending
    }
}

@MainActor
@Observable
final class IssuesState {
    /// Pages one visit or one Load More reads, at 100 issues each.
    static let pagesPerLoad = 3

    private let store: LinearStore
    private let drafts: DraftStore
    private(set) var account: LinearAccount?
    private(set) var filter = LinearBrowserFilter.currentCycle
    private(set) var listError: String?
    private(set) var loading = false
    var sort = IssueSort.updated {
        didSet { descending = sort == .updated || sort == .priority }
    }
    var descending = true

    private struct ListKey: Hashable {
        let account: LinearAccount
        let filter: LinearBrowserFilter
    }

    private struct DetailKey: Hashable {
        let account: LinearAccount
        let id: String
    }

    private struct IssueList {
        /// Where the unread pages start. They hold only issues last updated before `before`.
        struct Rest {
            let cursor: String
            let before: Date
        }

        var rows: [LinearBrowserIssue] = []
        var rest: Rest?
    }

    private var workflows: [LinearAccount: [String: [LinearWorkflowState]]] = [:]
    private var inferredViewerIDs: [LinearAccount: String] = [:]
    private var lists: [ListKey: IssueList] = [:]
    private var details: [DetailKey: IssueDetailState] = [:]
    @ObservationIgnored private(set) var request: Task<Void, Never>?
    private var loadingMore = false
    @ObservationIgnored private var seenKeyRevisions: [String: Int]

    init(store: LinearStore = .shared, drafts: DraftStore = .shared) {
        self.store = store
        self.drafts = drafts
        seenKeyRevisions = store.keyRevisions
    }

    var accounts: [LinearAccount] { store.browserAccounts }
    var keyRevisions: [String: Int] { store.keyRevisions }

    private var list: IssueList? {
        account.flatMap { lists[ListKey(account: $0, filter: filter)] }
    }

    var hasMore: Bool { list?.rest != nil }
    var loadMoreError: String? { loadingMore ? listError : nil }

    var loadingFirstPage: Bool {
        guard account != nil else { return !accounts.isEmpty }
        return loading && list == nil
    }

    var rows: [LinearBrowserIssue] {
        guard let rows = list?.rows else { return [] }
        let sort = sort
        let descending = descending
        return rows.sorted { descending ? sort.precedes($1, $0) : sort.precedes($0, $1) }
    }

    var listValue: String {
        guard account != nil else { return accounts.isEmpty ? "no accounts" : "loading" }
        if loading { return "loading" }
        if listError != nil { return "failed" }
        return "\(filter.title) · \(list?.rows.count ?? 0)\(hasMore ? "+" : "")"
    }

    /// A new key for the same Linear user leaves `accounts` as it was, but what the old key failed to load may load now.
    func reloadAfterKeyChange() {
        let revisions = keyRevisions
        let changed = accounts.filter { revisions[$0.orgID] != seenKeyRevisions[$0.orgID] }
        seenKeyRevisions = revisions
        for (key, session) in details where changed.contains(key.account) { session.reloadAfterKeyChange() }
        if let account, changed.contains(account) { reload() }
    }

    func discardDisconnectedAccounts(_ accounts: [LinearAccount]) {
        drafts.keepIssueDrafts(of: accounts)
        workflows = workflows.filter { accounts.contains($0.key) }
        inferredViewerIDs = inferredViewerIDs.filter { accounts.contains($0.key) }
        lists = lists.filter { accounts.contains($0.key.account) }
        for (key, session) in details where !accounts.contains(key.account) {
            session.disconnect()
            details[key] = nil
        }
        if let account, !accounts.contains(account) {
            request?.cancel()
            self.account = nil
            loading = false
            listError = nil
        }
    }

    func keepOpen(_ targets: [IssueTabTarget]) {
        details = details.filter { key, session in
            session.saving || targets.contains { $0.orgID == key.account.id && $0.issueID == key.id }
        }
    }

    func configure(_ accounts: [LinearAccount]) {
        discardDisconnectedAccounts(accounts)
        if account == nil { account = accounts.first }
        if !loading { reload() }
    }

    func choose(_ account: LinearAccount) {
        guard accounts.contains(account), self.account != account else { return }
        self.account = account
        reload()
    }

    func choose(_ filter: LinearBrowserFilter) {
        guard self.filter != filter else { return }
        self.filter = filter
        reload()
    }

    func reload() { load(after: nil) }

    func loadMore() {
        guard !loading, let rest = list?.rest else { return }
        load(after: rest.cursor)
    }

    private func load(after start: String?) {
        guard let account else { return }
        let key = ListKey(account: account, filter: filter)
        let showsEachPage = start != nil || lists[key] == nil
        request?.cancel()
        loading = true
        loadingMore = start != nil
        listError = nil
        request = Task {
            do {
                var pages: [LinearBrowserPage] = []
                var cursor = start
                for _ in 0..<Self.pagesPerLoad {
                    let page = try await store.browserIssues(orgID: account.id, filter: key.filter, cursor: cursor)
                    guard !Task.isCancelled, accounts.contains(account) else { return }
                    if account.viewerID == nil, key.filter == .assignedToMe, let viewerID = page.issues.first?.assigneeID {
                        inferredViewerIDs[account] = viewerID
                    }
                    if showsEachPage {
                        append(page, to: &lists[key, default: IssueList()], for: key)
                    } else {
                        pages.append(page)
                    }
                    for row in page.issues {
                        details[DetailKey(account: account, id: row.id)]?.accept(row)
                    }
                    cursor = page.nextCursor
                    if cursor == nil { break }
                }
                if !showsEachPage {
                    // Built only now, so it has what open issues read meanwhile.
                    var list = IssueList()
                    for page in pages { append(page, to: &list, for: key) }
                    lists[key] = list
                }
            } catch {
                guard !Task.isCancelled else { return }
                listError = error.issuesMessage
            }
            loading = false
        }
    }

    /// Prefers an open issue's own row when its read is newer than the page.
    private func append(_ page: LinearBrowserPage, to list: inout IssueList, for key: ListKey) {
        var held = Set(list.rows.map(\.id))
        for row in page.issues where held.insert(row.id).inserted {
            if let opened = session(for: key.account, issueID: row.id)?.detail?.row, opened.updatedAt > row.updatedAt {
                if belongs(opened, to: key) { list.rows.append(opened) }
            } else {
                list.rows.append(row)
            }
        }
        list.rest = page.nextCursor.map {
            IssueList.Rest(cursor: $0, before: page.issues.last?.updatedAt ?? list.rest?.before ?? .distantFuture)
        }
    }

    private func belongs(_ row: LinearBrowserIssue, to key: ListKey) -> Bool {
        switch key.filter {
        case .assignedToMe: row.assigneeID != nil && row.assigneeID == key.account.viewerID ?? inferredViewerIDs[key.account]
        case .currentCycle: row.inCurrentCycle
        }
    }

    func session(for account: LinearAccount, issueID: String) -> IssueDetailState? {
        details[DetailKey(account: account, id: issueID)]
    }

    func issue(for row: LinearBrowserIssue, in account: LinearAccount) -> LinearIssue {
        var issue = row.issue
        guard issue.stateType == .started, let position = issue.statePosition else { return issue }
        let teamID = row.snapshot.teamID
        let states = workflows[account]?[teamID] ?? store.browserStates(orgID: account.orgID, teamID: teamID)
        let positions = states.filter { $0.type == .started }.compactMap(\.position)
        issue.startedProgress = LinearStartedProgress(position: position, among: positions)
        return issue
    }

    func tabTarget(for row: LinearBrowserIssue, in account: LinearAccount) -> IssueTabTarget {
        var target = IssueTabTarget(orgID: account.orgID, issueID: row.id, identifier: row.issue.identifier)
        let issue = issue(for: row, in: account)
        target.lastStatus = IssueTabTarget.Status(issue, updatedAt: row.updatedAt)
        return target
    }

    func tabStatus(for target: IssueTabTarget) -> IssueTabTarget.Status? {
        guard let account = accounts.first(where: { $0.orgID == target.orgID }) else { return nil }
        let detail = session(for: account, issueID: target.issueID)?.detail
        let live = detail.map { detail in
            IssueTabTarget.Status(issue(for: detail.row, in: account), updatedAt: detail.row.updatedAt)
        }
        return [live, store.tabIssueStatus(for: target), target.lastStatus].compactMap { $0 }
            .max { $0.updatedAt < $1.updatedAt }
    }

    func loadTabIssueCache(for target: IssueTabTarget) async {
        await store.loadTabIssueCache(orgID: target.orgID)
    }

    @discardableResult
    func open(_ account: LinearAccount, issueID: String) -> IssueDetailState {
        let key = DetailKey(account: account, id: issueID)
        if let existing = details[key] {
            existing.reload()
            return existing
        }
        let session = IssueDetailState(store: store, drafts: drafts, account: account, issueID: issueID) { [weak self] row, saved in
            self?.reconcile(row, saved: saved, in: account)
        }
        details[key] = session
        session.reload()
        return session
    }

    private func reconcile(_ row: LinearBrowserIssue, saved: Bool, in account: LinearAccount) {
        if let detail = session(for: account, issueID: row.id)?.detail, detail.row.snapshot.teamID == row.snapshot.teamID {
            workflows[account, default: [:]][row.snapshot.teamID] = detail.states
        }
        var membershipChanged = false
        for (key, list) in lists where key.account == account {
            let index = list.rows.firstIndex { $0.id == row.id }
            if let index, list.rows[index].updatedAt > row.updatedAt { continue }
            if !belongs(row, to: key) {
                guard let index else { continue }
                lists[key]?.rows.remove(at: index)
                if key.filter == filter { membershipChanged = true }
            } else if let index {
                if list.rows[index] != row { lists[key]?.rows[index] = row }
            } else {
                lists[key]?.rows.append(row)
                let isOnUnreadPage = list.rest.map { row.updatedAt <= $0.before } ?? false
                if key.filter == filter, !isOnUnreadPage { membershipChanged = true }
            }
        }
        // An in-flight list may have captured membership before a reassignment.
        // Load More only adds rows, so nothing it reads can undo this change.
        if loading, !loadingMore, self.account == account, saved || membershipChanged { reload() }
    }
}

private extension Error {
    /// `LinearStore` throws a bare `CancellationError` when the key changes under a request.
    var issuesMessage: String {
        self is CancellationError ? "The Linear API key changed. Try again." : localizedDescription
    }
}

@MainActor
@Observable
final class IssueDetailState {
    private enum FetchPhase {
        case initial, background, refresh
    }

    private let store: LinearStore
    private let drafts: DraftStore
    let account: LinearAccount
    private let issueID: String
    /// The issue's latest row, and whether a save from here returned it.
    private let reconcile: (LinearBrowserIssue, Bool) -> Void
    private(set) var detail: LinearBrowserDetail?
    private(set) var detailError: String?
    private(set) var saveError: String?
    private var fetchPhase: FetchPhase?
    private var pendingListUpdate: Date?
    private(set) var saving = false
    /// The comment `saveError` is about, if a post failed.
    @ObservationIgnored private var failedCommentID: String?
    @ObservationIgnored private(set) var request: Task<Void, Never>?

    init(
        store: LinearStore, drafts: DraftStore, account: LinearAccount, issueID: String,
        reconcile: @escaping (LinearBrowserIssue, Bool) -> Void
    ) {
        self.store = store
        self.drafts = drafts
        self.account = account
        self.issueID = issueID
        self.reconcile = reconcile
    }

    var isFixture: Bool { store.isBrowserFixture }
    var loading: Bool { fetchPhase == .initial }
    var refreshing: Bool { fetchPhase == .refresh }
    private var connected: Bool { store.browserAccounts.contains(account) }

    private var savedDraft: IssueDraft {
        get { drafts.issueDraft(for: .init(orgID: account.orgID, viewerID: account.viewerID, issueID: issueID)) }
        set { drafts.setIssueDraft(newValue) }
    }

    var draft: String {
        get { savedDraft.text }
        set {
            // A field losing its account may still write its text back.
            guard connected else { return }
            savedDraft.text = newValue
        }
    }

    func disconnect() {
        request?.cancel()
        fetchPhase = nil
        pendingListUpdate = nil
        detail = nil
    }

    func reloadAfterKeyChange() {
        guard !saving, connected else { return }
        saveError = nil
        startFetch(detail == nil ? .initial : .background)
    }

    func accept(_ row: LinearBrowserIssue) {
        guard connected else { return }
        guard let current = detail?.row else {
            if loading { startFetch(.initial) }
            return
        }
        if let pendingListUpdate, row.updatedAt <= pendingListUpdate {
            if row.updatedAt == pendingListUpdate { reload() }
            return
        }
        guard row.updatedAt > current.updatedAt else { return }
        pendingListUpdate = row.updatedAt
        if current.snapshot.teamID == row.snapshot.teamID { detail?.row = row }
        if !saving { startFetch(fetchPhase ?? .background) }
    }

    func reload() {
        guard !saving, fetchPhase == nil, connected else { return }
        startFetch(detail == nil ? .initial : .background)
    }

    func refresh() {
        guard detail != nil, !saving, !refreshing, connected else { return }
        if fetchPhase == .background {
            fetchPhase = .refresh
        } else {
            startFetch(.refresh)
        }
    }

    private func startFetch(_ phase: FetchPhase) {
        request?.cancel()
        fetchPhase = phase
        detailError = nil
        request = Task { await fetch() }
    }

    private func fetch() async {
        defer { if !Task.isCancelled { fetchPhase = nil } }
        do {
            let result = try await store.browserDetail(orgID: account.id, issueID: issueID)
            guard !Task.isCancelled, connected else { return }
            if let current = detail?.row, current.updatedAt > result.row.updatedAt { return }
            if let pendingListUpdate, pendingListUpdate > result.row.updatedAt { return }
            pendingListUpdate = nil
            detailError = nil
            detail = result
            reconcile(result.row, false)
            if let attempt = savedDraft.attempt, result.comments.contains(where: { $0.id == attempt.id }) {
                finishPost(attempt)
                if failedCommentID == attempt.id { saveError = nil }
            }
        } catch {
            guard !Task.isCancelled else { return }
            let message = error.issuesMessage
            if message != saveError { detailError = message }
        }
    }

    func update(_ change: LinearBrowserChange) {
        save {
            let row = try await self.store.browserUpdate(orgID: self.account.id, issueID: self.issueID, change: change)
            guard !Task.isCancelled, self.connected else { return }
            if let pendingListUpdate = self.pendingListUpdate, pendingListUpdate > row.updatedAt { return }
            self.detail?.row = row
            self.reconcile(row, true)
        }
    }

    func post() {
        let body = draft
        let words = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        let earlier = savedDraft.attempt.flatMap {
            $0.body.trimmingCharacters(in: .whitespacesAndNewlines) == words ? $0.id : nil
        }
        let attempt = IssueDraft.Attempt(id: earlier ?? UUID().uuidString.lowercased(), body: body)
        save(commentID: attempt.id) {
            self.savedDraft.attempt = attempt
            let comment = try await self.store.browserComment(
                orgID: self.account.id, issueID: self.issueID, id: attempt.id, body: body
            )
            guard !Task.isCancelled, self.connected else { return }
            if self.detail?.comments.contains(where: { $0.id == comment.id }) == false {
                self.detail?.comments.append(comment)
            }
            self.finishPost(attempt)
        }
    }

    private func finishPost(_ attempt: IssueDraft.Attempt) {
        var draft = savedDraft
        if draft.text == attempt.body { draft.text = "" }
        if draft.attempt == attempt { draft.attempt = nil }
        savedDraft = draft
    }

    private func save(commentID: String? = nil, _ action: @escaping () async throws -> Void) {
        guard detail != nil, !saving, connected else { return }
        failedCommentID = commentID
        request?.cancel()
        fetchPhase = nil
        saving = true
        saveError = nil
        request = Task {
            guard !Task.isCancelled, connected else { return }
            do {
                try await action()
            } catch {
                if !Task.isCancelled { saveError = error.issuesMessage }
            }
            guard !Task.isCancelled else { return }
            saving = false
            // A failed write may still have landed.
            fetchPhase = .background
            await fetch()
        }
    }
}
