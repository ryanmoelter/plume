import Foundation
import Observation

/// A pull request's Files view state: which clone it reads, the head it
/// shows, and the review model for that head. One per pull request, kept
/// for the app's lifetime, so it outlives the view on a task switch.
///
/// The model is keyed by the pull request alone, so a new head swaps the
/// model's source and keeps the key's drafts. Before the swap, each draft
/// written against an older head moves onto the new head's diff or turns
/// stale (`PullRequestDraftReanchoring`).
@MainActor
@Observable
final class PullRequestFilesSession {
    enum Phase: Equatable {
        case idle
        case loading
        /// No configured folder holds a clone of the repository.
        case noClone
        case failed(String)
        case loaded

        var plumeValue: String {
            switch self {
            case .idle, .loading: "loading"
            case .noClone: "no-clone"
            case .failed: "failed"
            case .loaded: "loaded"
            }
        }
    }

    let reference: PullRequestReference
    private(set) var phase: Phase = .idle
    private(set) var model: ReviewModel?
    /// The head the model shows; a newer one on the detail waits for Reload.
    private(set) var shownHeadOid: String?
    var hidesResolved = false
    /// Briefly set after a jump to a thread.
    private(set) var highlightedThreadID: String?
    /// Why the last Reload kept the older head on screen.
    private(set) var placementError: String?

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let store: ReviewStore
    @ObservationIgnored private let prepare: @Sendable (Request) async throws -> ReviewSource?
    @ObservationIgnored private let readDiff: @Sendable (ReviewSource, Set<String>) async throws -> [PullRequestDraftReanchoring.File]
    @ObservationIgnored private let readChanges: @Sendable (String, [ChangeRequest]) async -> [PullRequestDraftReanchoring.CommitChange]
    @ObservationIgnored private var highlightClear: Task<Void, Never>?
    /// Where each thread sits in the diff of `shownHeadOid`.
    @ObservationIgnored private var threadSnapshot: [String: ReviewInlineThread] = [:]

    nonisolated struct Request: Sendable {
        let reference: PullRequestReference
        let candidates: [String]
        let baseRefName: String
        let baseOid: String
        let headOid: String
    }

    var modelKey: String { Self.modelKey(for: reference) }

    nonisolated static func modelKey(for reference: PullRequestReference) -> String {
        "pr:\(reference.owner)/\(reference.repo)#\(reference.number)"
    }

    init(
        reference: PullRequestReference,
        store: ReviewStore = .shared,
        prepare: @escaping @Sendable (Request) async throws -> ReviewSource? = PullRequestFilesSession.prepareFromClone,
        readDiff: @escaping @Sendable (ReviewSource, Set<String>) async throws -> [PullRequestDraftReanchoring.File]
            = PullRequestFilesSession.readDiff,
        readChanges: @escaping @Sendable (String, [ChangeRequest]) async -> [PullRequestDraftReanchoring.CommitChange]
            = { await PullRequestFilesSession.readChanges(in: $0, $1) }
    ) {
        self.reference = reference
        self.store = store
        self.prepare = prepare
        self.readDiff = readDiff
        self.readChanges = readChanges
    }

    var drafts: ReviewDrafts { store.drafts(forKey: modelKey) }

    func hasNewCommits(in detail: PullRequestDetail) -> Bool {
        shownHeadOid != nil && shownHeadOid != detail.headRefOid
    }

    /// Loads the detail's head unless it already shows or is loading it.
    func load(_ detail: PullRequestDetail, candidates: [String]) {
        switch phase {
        case .loading, .loaded: return
        case .idle, .noClone, .failed: start(detail, candidates: candidates)
        }
    }

    /// Fetches the detail's head again and swaps the model to it.
    func reload(_ detail: PullRequestDetail, candidates: [String]) {
        start(detail, candidates: candidates)
    }

    private func start(_ detail: PullRequestDetail, candidates: [String]) {
        generation += 1
        let generation = generation
        let request = Request(
            reference: reference,
            candidates: candidates,
            baseRefName: detail.baseRefName,
            baseOid: detail.baseRefOid,
            headOid: detail.headRefOid
        )
        if model == nil { phase = .loading }
        let anchors = PullRequestFilesLogic.threadAnchors(detail.threads)
        let prepare = prepare
        Task {
            let result: Result<ReviewSource?, any Error>
            do { result = .success(try await prepare(request)) } catch { result = .failure(error) }
            guard generation == self.generation else { return }
            switch result {
            case .success(let source?):
                let base = Self.mergeBase(of: source)
                switch await placeDrafts(on: request.headOid, base: base, in: source, generation: generation) {
                case .superseded:
                    return
                case .failed(let message):
                    if model == nil { phase = .failed(message) } else { placementError = message }
                    return
                case .placed:
                    break
                }
                let model = store.model(forKey: modelKey, source: source)
                model.commentsStayInDiff = true
                model.addCommentTitle = "Add to review"
                model.draftHeadOid = request.headOid
                model.draftBaseOid = base
                self.model = model
                shownHeadOid = request.headOid
                threadSnapshot = anchors
                placementError = nil
                phase = .loaded
            case .success(nil):
                phase = .noClone
            case .failure(let error):
                phase = .failed(error.localizedDescription)
            }
        }
    }

    nonisolated static func mergeBase(of source: ReviewSource) -> String? {
        if case .commits(let base, _) = source.range { return base }
        return nil
    }

    /// The threads the diff on screen shows, placed for its head.
    func inlineThreads(for detail: PullRequestDetail) -> [ReviewInlineThread] {
        if detail.headRefOid == shownHeadOid { threadSnapshot = PullRequestFilesLogic.threadAnchors(detail.threads) }
        return PullRequestFilesLogic.inlineThreads(
            detail.threads, hidingResolved: hidesResolved,
            detailHeadOid: detail.headRefOid, shownHeadOid: shownHeadOid, snapshot: threadSnapshot
        )
    }

    private enum Placement {
        case placed
        /// A newer load started; it places the drafts.
        case superseded
        case failed(String)
    }

    /// Moves every draft written against another head onto `head`, or marks
    /// it stale. Drafts change only once nothing newer has started, right
    /// before the model swaps to `head`. A diff that can't be read moves no
    /// draft, so a later Reload tries again.
    private func placeDrafts(on head: String, base: String?, in source: ReviewSource, generation: Int) async -> Placement {
        let drafts = drafts
        await drafts.loaded()
        var files: [PullRequestDraftReanchoring.File] = []
        var changes: [PullRequestDraftReanchoring.CommitChange] = []
        var readPaths: Set<String> = []
        var readRequests: Set<ChangeRequest> = []
        // A draft written on the old head while git ran asks for another read.
        for _ in 0 ..< 4 {
            guard generation == self.generation else { return .superseded }
            let moving = drafts.comments.filter { !$0.isStale && $0.headOid != head }
            let paths = Set(moving.map(\.path))
            let requests = Self.changeRequests(for: moving, head: head, base: base)
            if paths.isSubset(of: readPaths), requests.isSubset(of: readRequests) {
                drafts.applyPlacement(PullRequestDraftReanchoring.reanchor(moving, in: files, head: head, base: base, changes: changes))
                return .placed
            }
            do {
                files = try await readDiff(source, paths.union(readPaths))
            } catch {
                return .failed("Couldn't read the new diff to move your comments: \(error.localizedDescription)")
            }
            changes = await readChanges(source.directory, Array(requests))
            readPaths.formUnion(paths)
            readRequests = requests
        }
        return .failed("Comments kept changing while they were being moved. Reload to try again.")
    }

    nonisolated struct ChangeRequest: Hashable, Sendable {
        let from: String
        let to: String
        let paths: Set<String>
    }

    /// One request per pair of commits the drafts' lines move between.
    nonisolated static func changeRequests(for drafts: [ReviewComment], head: String, base: String?) -> Set<ChangeRequest> {
        var paths: [[String]: Set<String>] = [:]
        for draft in drafts {
            guard let from = draft.anchorOid, let to = draft.side == .new ? head : base, from != to else { continue }
            paths[[from, to], default: []].insert(draft.path)
        }
        return Set(paths.map { ChangeRequest(from: $0.key[0], to: $0.key[1], paths: $0.value) })
    }

    /// How each requested path changed between its two commits. A pair
    /// whose commit is gone from the clone, after a force-push and a gc,
    /// is left out, so its drafts fall back to matching their text.
    nonisolated static func readChanges(
        in directory: String, _ requests: [ChangeRequest]
    ) async -> [PullRequestDraftReanchoring.CommitChange] {
        await Task.detached(priority: .userInitiated) {
            requests.compactMap { request in
                guard PullRequestCheckout.hasCommit(request.from, in: directory),
                      PullRequestCheckout.hasCommit(request.to, in: directory),
                      let range = try? GitDiffEngine.resolve(.commits(base: request.from, head: request.to), in: directory),
                      let summaries = try? GitDiffEngine.snapshot(in: range, listsPaths: false).files
                else { return nil }
                var files: [String: PullRequestDraftReanchoring.FileChange] = [:]
                var targetLines: [String: [String]] = [:]
                for path in request.paths {
                    var newPath = path
                    if let file = summaries.first(where: { ($0.oldPath ?? $0.path) == path && $0.kind != .added }) {
                        if file.kind == .deleted {
                            files[path] = .removed
                            continue
                        }
                        let hunks: [DiffHunk]? = switch try? GitDiffEngine.content(for: file, in: range, lineCap: nil) {
                        case .text(let hunks): hunks
                        case .empty: []
                        default: nil
                        }
                        files[path] = .changed(path: file.path, hunks: hunks)
                        newPath = file.path
                    }
                    targetLines[newPath] = blobLines(request.to, newPath, in: directory)
                }
                return PullRequestDraftReanchoring.CommitChange(
                    from: request.from, to: request.to, files: files, targetLines: targetLines
                )
            }
        }.value
    }

    nonisolated static func blobLines(_ commit: String, _ path: String, in directory: String) -> [String]? {
        guard PullRequestCheckout.isObjectID(commit),
              let data = try? GitRunner.runData(["cat-file", "blob", "\(commit):\(path)"], in: directory),
              !data.prefix(8000).contains(0)
        else { return nil }
        return GitDiffEngine.lines(of: String(decoding: data, as: UTF8.self))
    }

    /// The lines a stale draft was written on, from its own commit, with a
    /// few lines around them. Nil when the commit or file is gone.
    nonisolated static func staleSnippet(for draft: ReviewComment, in directory: String, context: Int = 3) async -> [DiffHunkSnippet.Line]? {
        guard let commit = draft.anchorOid else { return nil }
        return await Task.detached(priority: .utility) {
            guard let lines = blobLines(commit, draft.path, in: directory), lines.indices.contains(draft.lines.lowerBound - 1)
            else { return nil }
            let first = max(draft.lines.lowerBound - context, 1)
            let last = min(draft.lines.upperBound + context, lines.count)
            return (first ... last).map { number in
                DiffHunkSnippet.Line(number: number, text: lines[number - 1], isMarked: draft.lines.contains(number))
            }
        }.value
    }

    func highlight(threadID: String) {
        highlightedThreadID = threadID
        highlightClear?.cancel()
        highlightClear = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            self?.highlightedThreadID = nil
        }
    }

    /// The hunks of the files at `paths`, or renamed from them, in full.
    nonisolated static func readDiff(_ source: ReviewSource, paths: Set<String>) async throws -> [PullRequestDraftReanchoring.File] {
        try await Task.detached(priority: .userInitiated) {
            guard let range = source.diffRange else { return [] }
            let resolved = try GitDiffEngine.resolve(range, in: source.directory)
            let files = try GitDiffEngine.snapshot(in: resolved, listsPaths: false).files
            return try files.filter { paths.contains($0.path) || $0.oldPath.map(paths.contains) == true }.map { file in
                let content = try GitDiffEngine.content(for: file, in: resolved, lineCap: nil)
                let hunks: [DiffHunk] = if case .text(let hunks) = content { hunks } else { [] }
                return PullRequestDraftReanchoring.File(path: file.path, oldPath: file.oldPath, hunks: hunks)
            }
        }.value
    }

    nonisolated static func prepareFromClone(_ request: Request) async throws -> ReviewSource? {
        try await Task.detached(priority: .userInitiated) {
            guard let clone = PullRequestCheckout.locateClone(for: request.reference, candidates: request.candidates) else {
                return nil
            }
            return try PullRequestCheckout.source(
                number: request.reference.number,
                baseRefName: request.baseRefName,
                baseOid: request.baseOid,
                headOid: request.headOid,
                in: clone
            )
        }.value
    }
}

/// One `PullRequestFilesSession` per pull request. Not observable, since a
/// view makes one from `onAppear`.
@MainActor
final class PullRequestFilesRegistry {
    static let shared = PullRequestFilesRegistry()

    private var sessions: [PullRequestReference: PullRequestFilesSession] = [:]

    func session(for reference: PullRequestReference) -> PullRequestFilesSession {
        if let session = sessions[reference] { return session }
        let session = PullRequestFilesSession(reference: reference)
        sessions[reference] = session
        return session
    }

    /// An existing session, without making one.
    func existingSession(for reference: PullRequestReference) -> PullRequestFilesSession? {
        sessions[reference]
    }
}
