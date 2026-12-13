import Foundation
import Observation

@MainActor
@Observable
final class IssuesState {
    private let store: LinearStore
    private(set) var account: LinearAccount?
    private(set) var filter = LinearBrowserFilter.currentCycle
    private(set) var rows: [LinearBrowserIssue] = []
    private(set) var selectedID: String?
    private(set) var detail: LinearBrowserDetail?
    private(set) var listError: String?
    private(set) var detailError: String?
    private(set) var saveError: String?
    private(set) var loading = false
    private(set) var saving = false
    var showDetail = false

    private struct DraftKey: Hashable {
        let account: LinearAccount
        let issue: String
    }

    private var drafts: [DraftKey: String] = [:]
    @ObservationIgnored private(set) var request: Task<Void, Never>?

    init(store: LinearStore = .shared) {
        self.store = store
    }

    var accounts: [LinearAccount] { store.browserAccounts }
    var isFixture: Bool { store.isBrowserFixture }
    var listValue: String {
        if loading { return "loading" }
        if listError != nil { return "failed" }
        return "\(filter.title) · \(rows.count)"
    }

    private var key: DraftKey? {
        guard let account, accounts.contains(account), let selectedID else { return nil }
        return DraftKey(account: account, issue: selectedID)
    }

    var draft: String {
        get { key.flatMap { drafts[$0] } ?? "" }
        set {
            guard let key else { return }
            drafts[key] = newValue.isEmpty ? nil : newValue
        }
    }

    func discardDisconnectedAccounts(_ accounts: [LinearAccount]) {
        drafts = drafts.filter { key, _ in accounts.contains(key.account) }
        if let account, !accounts.contains(account) {
            self.account = nil
            reset()
        }
    }

    func configure(_ accounts: [LinearAccount]) {
        discardDisconnectedAccounts(accounts)
        if account == nil { account = accounts.first }
        if !saving && !loading { reload() }
    }

    func choose(_ account: LinearAccount) {
        guard !saving, accounts.contains(account), self.account != account else { return }
        self.account = account
        reset()
    }

    func choose(_ filter: LinearBrowserFilter) {
        guard !saving, self.filter != filter else { return }
        self.filter = filter
        reset()
    }

    private func reset() {
        request?.cancel()
        loading = false
        saving = false
        rows = []
        selectedID = nil
        showDetail = false
        detail = nil
        listError = nil
        detailError = nil
        saveError = nil
        reload()
    }

    func reload() {
        guard let account, !saving else { return }
        request?.cancel()
        loading = true
        listError = nil
        request = Task {
            guard !Task.isCancelled, accounts.contains(account) else { return }
            do {
                let results = try await store.browserIssues(orgID: account.id, filter: filter)
                guard !Task.isCancelled else { return }
                rows = results
                loading = false
                selectedID = results.first { $0.id == selectedID }?.id ?? results.first?.id
                if selectedID == nil { showDetail = false }
                await fetchDetail()
            } catch {
                guard !Task.isCancelled else { return }
                loading = false
                listError = error.localizedDescription
                if selectedID != nil && detail == nil { await fetchDetail() }
            }
        }
    }

    func select(_ id: String) {
        guard !saving, rows.contains(where: { $0.id == id }) else { return }
        showDetail = true
        guard selectedID != id else { return }
        selectedID = id
        retryDetail()
    }

    func retryDetail() {
        request?.cancel()
        loading = false
        detail = nil
        detailError = nil
        saveError = nil
        request = Task { await fetchDetail() }
    }

    private func fetchDetail() async {
        guard !Task.isCancelled else { return }
        detail = nil
        detailError = nil
        saveError = nil
        do {
            while let key {
                let result = try await store.browserDetail(orgID: key.account.id, issueID: key.issue)
                guard !Task.isCancelled, self.key == key else { return }
                if reconcile(result.row) {
                    detail = result
                    return
                }
            }
        } catch {
            if !Task.isCancelled { detailError = error.localizedDescription }
        }
    }

    /// Returns false when a reassignment moved the selected issue out of the list.
    private func reconcile(_ row: LinearBrowserIssue) -> Bool {
        guard let index = rows.firstIndex(where: { $0.id == selectedID }) else {
            selectedID = nil
            showDetail = false
            return false
        }
        // For legacy accounts, the server-filtered list identifies the viewer.
        let viewerID = account?.viewerID ?? rows[index].assigneeID
        if filter == .assignedToMe, row.assigneeID == nil || row.assigneeID != viewerID {
            rows.remove(at: index)
            selectedID = rows.first?.id
            if selectedID == nil { showDetail = false }
            return false
        }
        rows[index] = row
        return true
    }

    func update(_ change: LinearBrowserChange) {
        save { key in
            let row = try await self.store.browserUpdate(orgID: key.account.id, issueID: key.issue, change: change)
            guard !Task.isCancelled, self.key == key else { return }
            if self.reconcile(row) {
                self.detail?.row = row
            } else {
                await self.fetchDetail()
            }
        }
    }

    func post() {
        let body = draft
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        save { key in
            let comment = try await self.store.browserComment(orgID: key.account.id, issueID: key.issue, body: body)
            guard !Task.isCancelled else { return }
            self.detail?.comments.append(comment)
            if self.drafts[key] == body { self.drafts[key] = nil }
        }
    }

    private func save(_ action: @escaping (DraftKey) async throws -> Void) {
        guard let key, detail != nil, !saving, !loading else { return }
        saving = true
        saveError = nil
        request = Task {
            guard !Task.isCancelled, self.key == key else { return }
            do {
                try await action(key)
            } catch {
                if !Task.isCancelled { saveError = error.localizedDescription }
            }
            if !Task.isCancelled { saving = false }
        }
    }
}
