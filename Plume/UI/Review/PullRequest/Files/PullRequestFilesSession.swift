import Foundation
import Observation

/// A pull request's Files view state: which clone it reads, the head it
/// shows, and the review model for that head. One per pull request, kept
/// for the app's lifetime, so it outlives the view on a task switch.
///
/// The model is keyed by the pull request alone, so a new head swaps the
/// model's source and keeps the drafts on disk under the same key.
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

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let store: ReviewStore
    @ObservationIgnored private let prepare: @Sendable (Request) async throws -> ReviewSource?
    @ObservationIgnored private var highlightClear: Task<Void, Never>?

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
        prepare: @escaping @Sendable (Request) async throws -> ReviewSource? = PullRequestFilesSession.prepareFromClone
    ) {
        self.reference = reference
        self.store = store
        self.prepare = prepare
    }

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
        let prepare = prepare
        Task {
            let result: Result<ReviewSource?, any Error>
            do { result = .success(try await prepare(request)) } catch { result = .failure(error) }
            guard generation == self.generation else { return }
            switch result {
            case .success(let source?):
                model = store.model(forKey: modelKey, source: source)
                model?.commentsStayInDiff = true
                model?.addCommentTitle = "Add to review"
                shownHeadOid = request.headOid
                phase = .loaded
            case .success(nil):
                phase = .noClone
            case .failure(let error):
                phase = .failed(error.localizedDescription)
            }
        }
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
