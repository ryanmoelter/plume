#if DEBUG
import Foundation
import Observation

/// `PullRequestReviewing` over a `FakeGitHubServer`, with the store's
/// contract: writes refuse while one with the same key runs, a failed write
/// sets `lastError` and throws `GitHubGraphQLError`, a write refetches, and
/// polling runs while some caller holds it active.
@MainActor
@Observable
final class FakePullRequestReviewing: PullRequestReviewing {
    /// What `PLUME_PR_FAKE_FAIL` names.
    enum Operation: String, CaseIterable, Sendable {
        case refresh, submitReview, reply, resolve, comment, labels, reviewers, assignees
        case merge, close, reopen, repositoryLabels, assignableUsers
    }

    struct Knobs: Equatable, Sendable {
        /// Added before every call returns.
        var delay: Duration = .zero
        /// Fail every time.
        var failing: Set<Operation> = []
        /// Fails the next write, then clears.
        var failsNextWrite = false
        var pollInterval: Duration = .seconds(10)

        static let delayKey = "PLUME_PR_FAKE_DELAY_MS"
        static let failKey = "PLUME_PR_FAKE_FAIL"
        static let pollKey = "PLUME_PR_FAKE_POLL_S"

        /// `PLUME_PR_FAKE_FAIL` takes operation names and `next-write`,
        /// comma-separated.
        init(environment: [String: String]) {
            if let milliseconds = environment[Self.delayKey].flatMap(Int.init) { delay = .milliseconds(milliseconds) }
            if let seconds = environment[Self.pollKey].flatMap(Double.init), seconds > 0 { pollInterval = .seconds(seconds) }
            for name in (environment[Self.failKey] ?? "").split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                if name == "next-write" {
                    failsNextWrite = true
                } else if let operation = Operation(rawValue: name) {
                    failing.insert(operation)
                }
            }
        }

        init() {}
    }

    let reference: PullRequestReference
    let scenario: FakeGitHubScenario
    var knobs: Knobs
    private(set) var state: PullRequestDetailState = .loading
    private(set) var detail: PullRequestDetail?
    private(set) var isRefreshing = false
    private(set) var lastError: String?
    /// GitHub's side; nil until the first fetch builds the repository.
    private(set) var server: FakeGitHubServer?

    @ObservationIgnored private let repository: @Sendable () async throws -> FakeGitHubRepository.Built
    /// Stands in for `Task.sleep`, so a test can hold a call where it waits.
    @ObservationIgnored var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var activeCount = 0
    @ObservationIgnored private var writesInFlight: Set<String> = []

    init(
        reference: PullRequestReference,
        scenario: FakeGitHubScenario,
        knobs: Knobs = Knobs(),
        now: @escaping @Sendable () -> Date = Date.init,
        repository: @escaping @Sendable () async throws -> FakeGitHubRepository.Built
    ) {
        self.reference = reference
        self.scenario = scenario
        self.knobs = knobs
        self.now = now
        self.repository = repository
    }

    convenience init(
        reference: PullRequestReference,
        scenario: FakeGitHubScenario,
        built: FakeGitHubRepository.Built,
        knobs: Knobs = Knobs(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.init(reference: reference, scenario: scenario, knobs: knobs, now: now) { built }
    }

    // MARK: Loading

    func setActive(_ active: Bool) {
        activeCount = max(0, activeCount + (active ? 1 : -1))
        if activeCount > 0, pollTask == nil {
            let interval = knobs.pollInterval
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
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
            await refreshTask.value
            return
        }
        let task = Task {
            await performRefresh()
            refreshTask = nil
        }
        refreshTask = task
        await task.value
    }

    func cancelRefresh() {
        refreshTask?.cancel()
    }

    private func performRefresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await pause()
        switch scenario.load {
        case .never:
            while !Task.isCancelled { await sleep(.seconds(3600)) }
            return
        case .fails(let message):
            state = .failed(message ?? "Could not resolve to a PullRequest with the number of \(reference.number).")
            return
        case .loads:
            break
        }
        if knobs.failing.contains(.refresh) {
            state = .failed(Self.failure(.refresh))
            return
        }
        do {
            if server == nil {
                let built = try await repository()
                if server == nil { server = scenario.server(for: reference, repository: built, now: now) }
            }
            if let fetched = server?.fetch() { setDetail(fetched) }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func setDetail(_ new: PullRequestDetail) {
        if detail != new { detail = new }
        if state != .loaded(new) { state = .loaded(new) }
        PullRequestTabTitles.shared.record(new)
    }

    // MARK: Writes

    func submitReview(_ submission: PullRequestReviewSubmission) async throws {
        try await write(.submitReview, once: "review") { try $0.submitReview(submission, clientHeadOid: $1.headRefOid) }
    }

    func reply(toThread id: String, body: String) async throws {
        try await write(.reply, once: "reply \(id)") { server, _ in try server.reply(toThread: id, body: body) }
    }

    func setResolved(_ resolved: Bool, thread id: String) async throws {
        try await write(.resolve) { server, _ in try server.setResolved(resolved, thread: id) }
    }

    func addComment(_ body: String) async throws {
        try await write(.comment, once: "comment") { server, _ in try server.addComment(body) }
    }

    func setLabels(_ labels: [PullRequestDetail.Label]) async throws {
        try await write(.labels) { server, _ in try server.setLabels(labels) }
    }

    /// Asks exactly `logins`, as the store does: a login that already
    /// reviewed is not asked again, and an unchanged set sends nothing.
    func setReviewers(logins: [String]) async throws {
        try await write(.reviewers) { server, detail in
            var requested = Set<String>()
            var reviewed = Set<String>()
            for reviewer in detail.reviewers {
                guard case .user(let actor) = reviewer.identity else { continue }
                if reviewer.status == .requested { requested.insert(actor.login.lowercased()) } else { reviewed.insert(actor.login.lowercased()) }
            }
            let wanted = logins.filter { requested.contains($0.lowercased()) || !reviewed.contains($0.lowercased()) }
            guard Set(wanted.map { $0.lowercased() }) != requested else { return }
            try server.requestReviews(logins: wanted)
        }
    }

    func setAssignees(logins: [String]) async throws {
        try await write(.assignees) { server, _ in try server.setAssignees(logins: logins) }
    }

    func merge(method: MergeMethod) async throws {
        try await write(.merge, once: "merge") { try $0.merge(method: method, expectedHeadOid: $1.headRefOid) }
    }

    func close() async throws {
        try await write(.close) { server, _ in try server.close() }
    }

    func reopen() async throws {
        try await write(.reopen) { server, _ in try server.reopen() }
    }

    func repositoryLabels() async throws -> [PullRequestDetail.Label] {
        try await lookup(.repositoryLabels) { $0.repositoryLabels }
    }

    func assignableUsers(matching query: String) async throws -> [PullRequestDetail.Actor] {
        try await lookup(.assignableUsers) { $0.assignableUsers(matching: query) }
    }

    // MARK: Someone else

    /// Lands on GitHub's side at once; the viewer sees it on the next fetch.
    func pushNewCommits() {
        changeServer { try $0.pushNewCommits() }
    }

    func queueIncomingComment() {
        changeServer { $0.queueIncomingComment() }
    }

    func queueIncomingReview() {
        changeServer { $0.queueIncomingReview() }
    }

    func failNextWrite() {
        knobs.failsNextWrite = true
    }

    var canPush: Bool { server.map { !$0.isPushed && $0.detail.state == .open } ?? false }

    private func changeServer(_ change: (inout FakeGitHubServer) throws -> Void) {
        guard var server else { return }
        do {
            try change(&server)
            self.server = server
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Helpers

    private func write(
        _ operation: Operation,
        once key: String? = nil,
        _ change: (inout FakeGitHubServer, PullRequestDetail) throws -> Void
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
        await pause()
        if knobs.failsNextWrite || knobs.failing.contains(operation) {
            knobs.failsNextWrite = false
            let message = Self.failure(operation)
            lastError = message
            throw GitHubGraphQLError(message: message)
        }
        guard var server else { throw GitHubGraphQLError(message: "The pull request hasn't loaded.") }
        do {
            try change(&server, current)
        } catch {
            let message = error.localizedDescription
            lastError = message
            throw GitHubGraphQLError(message: message)
        }
        lastError = nil
        let fetched = server.fetch()
        self.server = server
        setDetail(fetched)
    }

    private func lookup<Value>(_ operation: Operation, _ read: (FakeGitHubServer) -> Value) async throws -> Value {
        await pause()
        if knobs.failing.contains(operation) { throw GitHubGraphQLError(message: Self.failure(operation)) }
        guard let server else { throw GitHubGraphQLError(message: "The pull request hasn't loaded.") }
        return read(server)
    }

    private func pause() async {
        if knobs.delay > .zero { await sleep(knobs.delay) }
    }

    private static func failure(_ operation: Operation) -> String {
        "Something went wrong (fake failure: \(operation.rawValue))."
    }
}

/// Where the fake GitHub backend plugs into the app: the registry asks it
/// first, and it builds the scenario `PLUME_PR_FIXTURE` names, or for a
/// review queue fixture's pull request the one `ReviewQueueFixture` names.
@MainActor
enum FakeGitHub {
    static let scenarioKey = "PLUME_PR_FIXTURE"

    static var directory: URL {
        AppPaths.applicationSupport.appending(path: "fake-github", directoryHint: .isDirectory)
    }

    /// Nil unless the environment selects a scenario. Its clone, or its
    /// lack of one, is registered with `PullRequestCheckout` before the
    /// detail loads, so Files never looks at a real folder.
    static func makeReviewing(reference: PullRequestReference, environment: [String: String]) -> FakePullRequestReviewing? {
        guard let name = environment[scenarioKey]
            ?? ReviewQueueFixture.scenarioName(for: reference, environment: environment)
        else { return nil }
        let known = FakeGitHubScenario.all.map(\.name).joined(separator: ", ")
        let scenario = FakeGitHubScenario.named(name)
            ?? FakeGitHubScenario(name: name, load: .fails("No fake scenario named \"\(name)\". Try one of: \(known).")) { _ in }
        if !scenario.hasClone { PullRequestCheckout.useFakeClone(nil, for: reference) }
        let parent = directory
        let reviewing = FakePullRequestReviewing(reference: reference, scenario: scenario, knobs: .init(environment: environment)) {
            let built = try await Task.detached(priority: .userInitiated) {
                try FakeGitHubRepository.prepare(scenario.content, under: parent)
            }.value
            if scenario.hasClone {
                PullRequestCheckout.useFakeClone(PullRequestCheckout.Clone(directory: built.directory, remote: "origin"), for: reference)
            }
            return built
        }
        Task { await reviewing.refresh() }
        return reviewing
    }

    /// The default scenario in a throwaway repository, for previews.
    static func previewReviewing() -> FakePullRequestReviewing {
        let parent = FileManager.default.temporaryDirectory.appending(path: "plume-fake-github-preview")
        let scenario = FakeGitHubScenario.named(FakeGitHubScenario.defaultName)!
        let reviewing = FakePullRequestReviewing(reference: PullRequestReference(owner: "plume", repo: "greeter", number: 12), scenario: scenario) {
            try await Task.detached { try FakeGitHubRepository.prepare(scenario.content, under: parent) }.value
        }
        Task { await reviewing.refresh() }
        return reviewing
    }
}
#endif
