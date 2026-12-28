import Foundation
import Observation
import os

/// One GitHub pull request, fetched through `gh` and kept current while a
/// tab shows it.
///
/// Refreshes coalesce: a call during a running refresh waits for that one. A
/// write applies its obvious effect to `detail` at once and then refetches;
/// a refresh that started before the write lands is discarded, so it cannot
/// undo that effect.
@MainActor
@Observable
final class PullRequestDetailStore: PullRequestReviewing {
    static let pollInterval: Duration = .seconds(60)
    /// A merged or closed pull request still changes, by a reopen or a late
    /// comment, but rarely.
    static let settledPollFactor = 10

    let reference: PullRequestReference
    private(set) var state: PullRequestDetailState = .loading
    private(set) var detail: PullRequestDetail?
    private(set) var isRefreshing = false
    private(set) var lastError: String?

    @ObservationIgnored private let run: GitHubGraphQL.Runner
    @ObservationIgnored private let directory: OSAllocatedUnfairLock<String?>
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var teamIDs: [String: String] = [:]
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored var didJoinRefresh: (() -> Void)?
    @ObservationIgnored private var writeGeneration = 0
    @ObservationIgnored private var activeCount = 0
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var nextLocalID = 0
    @ObservationIgnored private var writesInFlight: Set<String> = []

    init(
        reference: PullRequestReference,
        directory: String?,
        pollInterval: Duration = PullRequestDetailStore.pollInterval,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        run: GitHubGraphQL.Runner? = nil
    ) {
        self.reference = reference
        self.pollInterval = pollInterval
        self.sleep = sleep
        let box = OSAllocatedUnfairLock(initialState: directory)
        self.directory = box
        self.run = run ?? GitHubGraphQL.ghRunner(directory: { box.withLock { $0 } })
    }

    /// The folder `gh` runs in from the next request on.
    func useDirectory(_ directory: String) {
        self.directory.withLock { $0 = directory }
    }

    var currentDirectory: String? { directory.withLock { $0 } }

    // MARK: Loading

    /// Polls while any caller holds it active; calls must pair.
    func setActive(_ active: Bool) {
        activeCount = max(0, activeCount + (active ? 1 : -1))
        if activeCount > 0, pollTask == nil {
            let interval = pollInterval
            pollTask = Task { [weak self, sleep] in
                while !Task.isCancelled {
                    let isOpen = (self?.detail?.state ?? .open) == .open
                    try? await sleep(isOpen ? interval : interval * Self.settledPollFactor)
                    guard !Task.isCancelled, let self else { return }
                    await self.refresh()
                }
            }
        } else if activeCount == 0 {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    var isPolling: Bool { pollTask != nil }

    func refresh() async {
        if let refreshTask {
            didJoinRefresh?()
            await refreshTask.value
            return
        }
        // Cleared inside the task, before any waiter resumes, so a waiter
        // that refreshes again starts a new fetch.
        let task = Task {
            await performRefresh()
            refreshTask = nil
        }
        refreshTask = task
        await task.value
    }

    private func performRefresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        let generation = writeGeneration
        do {
            let fetched = try await GitHubPullRequestDetailQuery.fetch(reference, run: run)
            guard generation == writeGeneration else { return }
            teamIDs = fetched.teamIDs
            setDetail(fetched.detail)
        } catch is CancellationError {
        } catch {
            guard generation == writeGeneration else { return }
            state = .failed(GitHubGraphQL.message(for: error))
        }
    }

    private func setDetail(_ new: PullRequestDetail) {
        if detail != new { detail = new }
        if state != .loaded(new) { state = .loaded(new) }
        PullRequestTabTitles.shared.record(new)
    }

    // MARK: Writes

    func submitReview(_ submission: PullRequestReviewSubmission) async throws {
        try await write(once: "review") { [run] detail in
            _ = try await GitHubGraphQL.send(
                GitHubPullRequestMutations.submitReview(pullRequestID: detail.id, headOid: submission.commitOID ?? detail.headRefOid, submission),
                run: run
            )
        } optimistic: { detail in
            let viewer = PullRequestDetail.Actor(login: detail.viewer.login)
            var threadIDs: [String] = []
            let isOutdated = submission.commitOID.map { $0 != detail.headRefOid } ?? false
            for draft in submission.comments {
                let id = localID("PRRT")
                threadIDs.append(id)
                detail.threads.append(PullRequestDetail.ReviewThread(
                    id: id, path: draft.path, side: draft.side, line: isOutdated ? nil : draft.line,
                    startLine: isOutdated ? nil : draft.startLine,
                    originalLine: draft.line, isResolved: false, isOutdated: isOutdated, isCollapsed: false,
                    viewerCanResolve: true, viewerCanReply: true,
                    comments: [localComment(draft.body, viewer: viewer)], diffHunk: nil,
                    originalStartLine: draft.startLine, originalCommitOid: submission.commitOID ?? detail.headRefOid
                ))
            }
            let state: PullRequestDetail.Review.State = switch submission.event {
            case .approve: .approved
            case .requestChanges: .changesRequested
            case .comment: .commented
            }
            if !submission.body.isEmpty || !threadIDs.isEmpty || state != .commented {
                detail.timeline.append(.review(PullRequestDetail.Review(
                    id: localID("PRR"), author: viewer, state: state, body: submission.body,
                    submittedAt: Date(), threadIDs: threadIDs
                )))
            }
        }
    }

    func reply(toThread id: String, body: String) async throws {
        try await write(once: "reply \(id)") { [run] _ in
            _ = try await GitHubGraphQL.send(GitHubPullRequestMutations.reply(threadID: id, body: body), run: run)
        } optimistic: { detail in
            guard let index = detail.threads.firstIndex(where: { $0.id == id }) else { return }
            detail.threads[index].comments.append(localComment(body, viewer: PullRequestDetail.Actor(login: detail.viewer.login)))
        }
    }

    func setResolved(_ resolved: Bool, thread id: String) async throws {
        try await write { [run] _ in
            _ = try await GitHubGraphQL.send(GitHubPullRequestMutations.setResolved(resolved, threadID: id), run: run)
        } optimistic: { detail in
            guard let index = detail.threads.firstIndex(where: { $0.id == id }) else { return }
            detail.threads[index].isResolved = resolved
            detail.threads[index].isCollapsed = resolved
        }
    }

    func addComment(_ body: String) async throws {
        try await write(once: "comment") { [run] detail in
            _ = try await GitHubGraphQL.send(GitHubPullRequestMutations.addComment(subjectID: detail.id, body: body), run: run)
        } optimistic: { detail in
            detail.timeline.append(.comment(localComment(body, viewer: PullRequestDetail.Actor(login: detail.viewer.login))))
        }
    }

    func setLabels(_ labels: [PullRequestDetail.Label]) async throws {
        try await write { [run] detail in
            let change = GitHubPullRequestMutations.diff(current: detail.labels.map(\.id), desired: labels.map(\.id))
            if !change.added.isEmpty {
                _ = try await GitHubGraphQL.send(GitHubPullRequestMutations.addLabels(labelableID: detail.id, labelIDs: change.added), run: run)
            }
            if !change.removed.isEmpty {
                _ = try await GitHubGraphQL.send(GitHubPullRequestMutations.removeLabels(labelableID: detail.id, labelIDs: change.removed), run: run)
            }
        } optimistic: { detail in
            detail.labels = labels
        }
    }

    /// Requests review from exactly `logins`, keeping requested teams. A
    /// login that already reviewed keeps that review rather than being asked
    /// again.
    func setReviewers(logins: [String]) async throws {
        let teamIDs = teamIDs
        try await write { [run] detail in
            let requested = Self.requestedLogins(detail)
            let reviewed = Set(detail.reviewers.compactMap { reviewer -> String? in
                guard case .user(let actor) = reviewer.identity, reviewer.status != .requested else { return nil }
                return actor.login.lowercased()
            })
            let wanted = logins.filter { requested.contains($0.lowercased()) || !reviewed.contains($0.lowercased()) }
            guard Set(wanted.map { $0.lowercased() }) != Set(requested) else { return }
            let ids = try await Self.userIDs(wanted, run: run)
            let teams = detail.reviewers.compactMap { reviewer -> String? in
                guard case .team(let slug, _) = reviewer.identity, reviewer.status == .requested else { return nil }
                return teamIDs[slug]
            }
            _ = try await GitHubGraphQL.send(
                GitHubPullRequestMutations.requestReviews(pullRequestID: detail.id, userIDs: wanted.compactMap { ids[$0.lowercased()] }, teamIDs: teams),
                run: run
            )
        } optimistic: { detail in
            let wanted = Set(logins.map { $0.lowercased() })
            let kept = detail.reviewers.filter { reviewer in
                guard case .user(let actor) = reviewer.identity else { return true }
                return wanted.contains(actor.login.lowercased()) || reviewer.status != .requested
            }
            let present = Set(kept.compactMap { reviewer -> String? in
                if case .user(let actor) = reviewer.identity { return actor.login.lowercased() }
                return nil
            })
            detail.reviewers = kept + logins.filter { !present.contains($0.lowercased()) }.map {
                PullRequestDetail.Reviewer(identity: .user(PullRequestDetail.Actor(login: $0)), status: .requested)
            }
        }
    }

    func setAssignees(logins: [String]) async throws {
        try await write { [run] detail in
            let change = GitHubPullRequestMutations.diff(
                current: detail.assignees.map { $0.login.lowercased() },
                desired: logins.map { $0.lowercased() }
            )
            guard !change.added.isEmpty || !change.removed.isEmpty else { return }
            let ids = try await Self.userIDs(change.added + change.removed, run: run)
            if !change.added.isEmpty {
                _ = try await GitHubGraphQL.send(
                    GitHubPullRequestMutations.addAssignees(assignableID: detail.id, userIDs: change.added.compactMap { ids[$0] }),
                    run: run
                )
            }
            if !change.removed.isEmpty {
                _ = try await GitHubGraphQL.send(
                    GitHubPullRequestMutations.removeAssignees(assignableID: detail.id, userIDs: change.removed.compactMap { ids[$0] }),
                    run: run
                )
            }
        } optimistic: { detail in
            detail.assignees = logins.map { login in
                detail.assignees.first { $0.login.lowercased() == login.lowercased() } ?? PullRequestDetail.Actor(login: login)
            }
        }
    }

    func merge(method: MergeMethod) async throws {
        try await write(once: "merge") { [run] detail in
            _ = try await GitHubGraphQL.send(
                GitHubPullRequestMutations.merge(pullRequestID: detail.id, method: method, expectedHeadOid: detail.headRefOid),
                run: run
            )
        } optimistic: { $0.state = .merged }
    }

    func close() async throws {
        try await write { [run] detail in
            _ = try await GitHubGraphQL.send(GitHubPullRequestMutations.close(pullRequestID: detail.id), run: run)
        } optimistic: { $0.state = .closed }
    }

    func reopen() async throws {
        try await write { [run] detail in
            _ = try await GitHubGraphQL.send(GitHubPullRequestMutations.reopen(pullRequestID: detail.id), run: run)
        } optimistic: { $0.state = .open }
    }

    // MARK: Lookups

    func repositoryLabels() async throws -> [PullRequestDetail.Label] {
        do {
            return try await Self.fetchRepositoryLabels(reference, run: run)
        } catch {
            throw GitHubGraphQLError(message: GitHubGraphQL.message(for: error))
        }
    }

    func assignableUsers(matching query: String) async throws -> [PullRequestDetail.Actor] {
        do {
            let response = try await GitHubGraphQL.send(
                GitHubPullRequestMutations.assignableUsers(owner: reference.owner, name: reference.repo, query: query),
                decoding: GitHubPullRequestMutations.AssignableUsersResponse.self,
                run: run
            )
            return (response.data?.repository?.assignableUsers?.present ?? []).compactMap(\.actor)
        } catch {
            throw GitHubGraphQLError(message: GitHubGraphQL.message(for: error))
        }
    }

    @concurrent
    private static func fetchRepositoryLabels(_ reference: PullRequestReference, run: GitHubGraphQL.Runner) async throws -> [PullRequestDetail.Label] {
        var labels: [PullRequestDetail.Label] = []
        var cursor: String?
        for _ in 0..<GitHubPullRequestDetailQuery.maxPages {
            let response = try await GitHubGraphQL.send(
                GitHubPullRequestMutations.repositoryLabels(owner: reference.owner, name: reference.repo, after: cursor),
                decoding: GitHubPullRequestMutations.LabelsResponse.self,
                run: run
            )
            let page = response.data?.repository?.labels
            labels += (page?.present ?? []).map(\.label)
            guard let next = page?.pageInfo?.nextCursor else { break }
            cursor = next
        }
        return labels
    }

    @concurrent
    private static func userIDs(_ logins: [String], run: GitHubGraphQL.Runner) async throws -> [String: String] {
        guard !logins.isEmpty else { return [:] }
        let data = try await GitHubGraphQL.send(GitHubPullRequestMutations.userIDs(logins: logins), run: run)
        return try GitHubPullRequestMutations.decodeUserIDs(data)
    }

    nonisolated private static func requestedLogins(_ detail: PullRequestDetail) -> Set<String> {
        Set(detail.reviewers.compactMap { reviewer -> String? in
            guard case .user(let actor) = reviewer.identity, reviewer.status == .requested else { return nil }
            return actor.login.lowercased()
        })
    }

    // MARK: Helpers

    /// A write with a `once` key is refused while another with that key
    /// runs, since GitHub would post it twice; the refusal leaves `lastError`
    /// alone so the running write's outcome still shows.
    private func write(
        once key: String? = nil,
        _ perform: @Sendable (PullRequestDetail) async throws -> Void,
        optimistic: (inout PullRequestDetail) -> Void
    ) async throws {
        guard let current = detail else {
            let message = "The pull request hasn't loaded."
            lastError = message
            throw GitHubGraphQLError(message: message)
        }
        if let key {
            guard writesInFlight.insert(key).inserted else {
                throw GitHubGraphQLError(message: "The last one is still sending.")
            }
        }
        defer { if let key { writesInFlight.remove(key) } }
        do {
            try await perform(current)
        } catch {
            let message = GitHubGraphQL.message(for: error)
            lastError = message
            throw GitHubGraphQLError(message: message)
        }
        writeGeneration += 1
        lastError = nil
        if var changed = detail {
            optimistic(&changed)
            changed.updatedAt = Date()
            setDetail(changed)
        }
        if let refreshTask { await refreshTask.value }
        await refresh()
    }

    private func localID(_ prefix: String) -> String {
        nextLocalID += 1
        return "\(prefix)_local_\(nextLocalID)"
    }

    private func localComment(_ body: String, viewer: PullRequestDetail.Actor) -> PullRequestDetail.Comment {
        PullRequestDetail.Comment(
            id: localID("C"), databaseID: nil, author: viewer, body: body, createdAt: Date(),
            url: nil, isMinimized: false, viewerDidAuthor: true
        )
    }
}
