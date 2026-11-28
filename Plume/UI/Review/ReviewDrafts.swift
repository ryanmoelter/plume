import Foundation
import Observation

/// The drafts of one review key: saved comments and the text each open
/// editor holds. `ReviewStore` keeps one per key for the session and hands
/// it to every model under that key, so a model that replaces another reads
/// the same drafts instead of a copy from disk. Disk only carries them
/// across a relaunch.
@MainActor
@Observable
final class ReviewDrafts {
    let key: String
    private(set) var comments: [ReviewComment] = []
    /// The drafts open in an editor, and the text each editor holds.
    private(set) var editingTexts: [UUID: String] = [:]
    /// The batch waiting in the agent's queue, while it waits.
    private(set) var queuedBatch: ReviewModel.SentBatch?

    @ObservationIgnored private let store: ReviewDraftStore?
    @ObservationIgnored private(set) var isLoaded = false
    @ObservationIgnored private var loadWaiters: [CheckedContinuation<Void, Never>] = []

    init(key: String, store: ReviewDraftStore?) {
        self.key = key
        self.store = store
        load()
    }

    /// Returns once the drafts on disk have landed.
    func loaded() async {
        guard !isLoaded else { return }
        await withCheckedContinuation { loadWaiters.append($0) }
    }

    func add(_ comment: ReviewComment) {
        comments.append(comment)
        editingTexts[comment.id] = ""
        persist()
    }

    func updateBody(_ id: UUID, body: String) {
        guard let index = comments.firstIndex(where: { $0.id == id }) else { return }
        comments[index].body = body
        if editingTexts[id] != nil { editingTexts[id] = body }
        persist()
    }

    func beginEditing(_ id: UUID) {
        guard let comment = comments.first(where: { $0.id == id }) else { return }
        editingTexts[id] = comment.body
    }

    func setEditingText(_ text: String, for id: UUID) {
        guard editingTexts[id] != nil, editingTexts[id] != text else { return }
        editingTexts[id] = text
    }

    func endEditing(_ id: UUID) {
        editingTexts[id] = nil
    }

    func delete(_ id: UUID) {
        comments.removeAll { $0.id == id }
        editingTexts[id] = nil
        persist()
    }

    func markQueued(_ batch: ReviewModel.SentBatch?) {
        queuedBatch = batch
    }

    func clear() {
        comments = []
        editingTexts = [:]
        queuedBatch = nil
        persist()
    }

    func remove(_ ids: Set<UUID>) {
        comments.removeAll { ids.contains($0.id) }
        for id in ids { editingTexts[id] = nil }
        persist()
    }

    /// Takes each draft's place from `placed`, by id, keeping the body as it
    /// reads now, since the reader may have edited it meanwhile.
    func applyPlacement(_ placed: [ReviewComment]) {
        let byID = Dictionary(placed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var changed = false
        for index in comments.indices {
            guard let place = byID[comments[index].id] else { continue }
            var comment = comments[index]
            comment.path = place.path
            comment.lines = place.lines
            comment.headOid = place.headOid
            comment.baseOid = place.baseOid
            comment.isStale = place.isStale
            comment.staleReason = place.staleReason
            if comment != comments[index] {
                comments[index] = comment
                changed = true
            }
        }
        if changed { persist() }
    }

    /// Drafts written before the load lands stay, after the loaded ones.
    private func load() {
        guard let store else {
            finishLoading()
            return
        }
        let key = key
        Task {
            let loaded = await store.load(key: key)
            let known = Set(comments.map(\.id))
            comments = loaded.filter { !known.contains($0.id) } + comments
            finishLoading()
            persist()
        }
    }

    private func finishLoading() {
        isLoaded = true
        let waiters = loadWaiters
        loadWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// A draft with no saved body lives only in its editor, so a restart
    /// never brings back an empty card.
    private func persist() {
        guard let store, isLoaded else { return }
        store.save(comments.filter { !$0.body.isEmpty }, key: key)
    }
}
