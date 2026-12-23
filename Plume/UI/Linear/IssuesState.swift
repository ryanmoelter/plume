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
    private let store: LinearStore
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

    private var workflows: [LinearAccount: [String: [LinearWorkflowState]]] = [:]
    private var inferredViewerIDs: [LinearAccount: String] = [:]
    private var lists: [ListKey: [LinearBrowserIssue]] = [:]
    private var details: [DetailKey: IssueDetailState] = [:]
    @ObservationIgnored private(set) var request: Task<Void, Never>?

    init(store: LinearStore = .shared) {
        self.store = store
    }

    var accounts: [LinearAccount] { store.browserAccounts }

    var loadingFirstPage: Bool {
        guard let account else { return !accounts.isEmpty }
        return loading && lists[ListKey(account: account, filter: filter)] == nil
    }

    var rows: [LinearBrowserIssue] {
        guard let account, let rows = lists[ListKey(account: account, filter: filter)] else { return [] }
        let sort = sort
        let descending = descending
        return rows.sorted { descending ? sort.precedes($1, $0) : sort.precedes($0, $1) }
    }

    var listValue: String {
        guard let account else { return accounts.isEmpty ? "no accounts" : "loading" }
        if loading { return "loading" }
        if listError != nil { return "failed" }
        return "\(filter.title) · \(lists[ListKey(account: account, filter: filter)]?.count ?? 0)"
    }

    func discardDisconnectedAccounts(_ accounts: [LinearAccount]) {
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
        details = details.filter { key, _ in
            targets.contains { $0.orgID == key.account.id && $0.issueID == key.id }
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

    func reload() {
        guard let account else { return }
        let key = ListKey(account: account, filter: filter)
        request?.cancel()
        loading = true
        listError = nil
        request = Task {
            do {
                let results = try await store.browserIssues(orgID: account.id, filter: key.filter)
                guard !Task.isCancelled, accounts.contains(account) else { return }
                if account.viewerID == nil, key.filter == .assignedToMe, let viewerID = results.first?.assigneeID {
                    inferredViewerIDs[account] = viewerID
                }
                lists[key] = results
                for row in results {
                    details[DetailKey(account: account, id: row.id)]?.accept(row)
                }
            } catch {
                guard !Task.isCancelled else { return }
                listError = error.localizedDescription
            }
            loading = false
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
        let session = IssueDetailState(store: store, account: account, issueID: issueID) { [weak self] row in
            self?.reconcile(row, in: account)
        }
        details[key] = session
        session.reload()
        return session
    }

    private func reconcile(_ row: LinearBrowserIssue, in account: LinearAccount) {
        if let detail = session(for: account, issueID: row.id)?.detail, detail.row.snapshot.teamID == row.snapshot.teamID {
            workflows[account, default: [:]][row.snapshot.teamID] = detail.states
        }
        let viewerID = account.viewerID ?? inferredViewerIDs[account]
        for (key, rows) in lists where key.account == account {
            let index = rows.firstIndex { $0.id == row.id }
            if let index, rows[index].updatedAt > row.updatedAt { continue }
            let belongs = switch key.filter {
            case .assignedToMe: row.assigneeID != nil && row.assigneeID == viewerID
            case .currentCycle: row.inCurrentCycle
            }
            if !belongs {
                if let index { lists[key]?.remove(at: index) }
            } else if let index {
                if rows[index] != row { lists[key]?[index] = row }
            } else {
                lists[key]?.append(row)
            }
        }
        // An in-flight list may have captured membership before a reassignment.
        if loading, self.account == account { reload() }
    }
}

@MainActor
@Observable
final class IssueDetailState {
    private enum FetchPhase {
        case initial, background, refresh
    }

    private let store: LinearStore
    let account: LinearAccount
    private let issueID: String
    private let reconcile: (LinearBrowserIssue) -> Void
    private(set) var detail: LinearBrowserDetail?
    private(set) var detailError: String?
    private(set) var saveError: String?
    private var fetchPhase: FetchPhase?
    private var pendingListUpdate: Date?
    private(set) var saving = false
    var draft = ""
    @ObservationIgnored private(set) var request: Task<Void, Never>?

    init(store: LinearStore, account: LinearAccount, issueID: String, reconcile: @escaping (LinearBrowserIssue) -> Void) {
        self.store = store
        self.account = account
        self.issueID = issueID
        self.reconcile = reconcile
    }

    var isFixture: Bool { store.isBrowserFixture }
    var loading: Bool { fetchPhase == .initial }
    var refreshing: Bool { fetchPhase == .refresh }
    private var connected: Bool { store.browserAccounts.contains(account) }

    func disconnect() {
        request?.cancel()
        fetchPhase = nil
        pendingListUpdate = nil
        detail = nil
        draft = ""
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
            reconcile(result.row)
        } catch {
            guard !Task.isCancelled else { return }
            detailError = error.localizedDescription
        }
    }

    func update(_ change: LinearBrowserChange) {
        save {
            let row = try await self.store.browserUpdate(orgID: self.account.id, issueID: self.issueID, change: change)
            guard !Task.isCancelled, self.connected else { return }
            if let pendingListUpdate = self.pendingListUpdate, pendingListUpdate > row.updatedAt { return }
            self.detail?.row = row
            self.reconcile(row)
        }
    }

    func post() {
        let body = draft
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        save {
            let comment = try await self.store.browserComment(orgID: self.account.id, issueID: self.issueID, body: body)
            guard !Task.isCancelled, self.connected else { return }
            self.detail?.comments.append(comment)
            if self.draft == body { self.draft = "" }
        }
    }

    private func save(_ action: @escaping () async throws -> Void) {
        guard detail != nil, !saving, connected else { return }
        request?.cancel()
        fetchPhase = nil
        saving = true
        saveError = nil
        request = Task {
            guard !Task.isCancelled, connected else { return }
            do {
                try await action()
            } catch {
                if !Task.isCancelled { saveError = error.localizedDescription }
            }
            guard !Task.isCancelled else { return }
            saving = false
            if saveError == nil || pendingListUpdate != nil {
                fetchPhase = .background
                await fetch()
            }
        }
    }
}
