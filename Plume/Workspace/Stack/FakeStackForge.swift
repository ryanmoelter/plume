#if DEBUG
import Foundation

/// The forge as the Stack section sees it, offline: one pull request per
/// branch, made the first time a lookup names the branch.
///
/// `PLUME_STACK_FIXTURE=<scenario>` turns it on. Knobs:
/// - `PLUME_STACK_FIXTURE_PRS=a=open,b=draft,c=merged,d=closed,e=none`
///   fixes the state of the named branches.
/// - `PLUME_STACK_FIXTURE_DELAY=<seconds>` holds every lookup that long.
nonisolated struct FakeStackForgeServer: Equatable, Sendable {
    enum Scenario: String, CaseIterable, Sendable {
        /// Branches take open, draft, merged, closed and no pull request in
        /// turn, in the order lookups first name them.
        case mixed
        /// No branch has a pull request.
        case none
        /// Every lookup fails, as an unreachable forge does.
        case failing
    }

    enum Assignment: String, Equatable, Sendable {
        case open, draft, merged, closed, none
    }

    static let firstNumber = 101
    /// The text is an approximation of `gh api graphql` failing offline.
    static let failureMessage = "error connecting to api.github.com"

    let scenario: Scenario
    var overrides: [String: Assignment] = [:]
    private(set) var pullRequests: [String: PullRequest] = [:]
    private(set) var settled: Set<String> = []
    private(set) var nextNumber = firstNumber
    private var cycle = 0

    init(scenario: Scenario, overrides: [String: Assignment] = [:]) {
        self.scenario = scenario
        self.overrides = overrides
    }

    /// Settles every branch not seen before, in code-point order, so a run
    /// over the same branches always numbers them the same.
    mutating func lookUp(_ branches: [String]) throws -> [String: PullRequest?] {
        if scenario == .failing { throw ForgeError(message: Self.failureMessage) }
        for branch in Set(branches).sorted(by: StackJSON.codePointPrecedes) where settled.insert(branch).inserted {
            settle(branch)
        }
        return Dictionary(uniqueKeysWithValues: Set(branches).map { ($0, pullRequests[$0]) })
    }

    /// Someone else changes a pull request; the next lookup shows it.
    mutating func set(_ assignment: Assignment, for branch: String) {
        settled.insert(branch)
        guard assignment != .none else {
            pullRequests[branch] = nil
            return
        }
        let number = pullRequests[branch]?.number ?? takeNumber()
        pullRequests[branch] = Self.pullRequest(number: number, assignment: assignment)
    }

    private mutating func settle(_ branch: String) {
        let assignment: Assignment
        if let fixed = overrides[branch] {
            assignment = fixed
        } else if scenario == .mixed {
            let order: [Assignment] = [.open, .draft, .merged, .closed, .none]
            assignment = order[cycle % order.count]
            cycle += 1
        } else {
            assignment = .none
        }
        set(assignment, for: branch)
    }

    private mutating func takeNumber() -> Int {
        defer { nextNumber += 1 }
        return nextNumber
    }

    static func pullRequest(number: Int, assignment: Assignment) -> PullRequest {
        let state: PullRequestState = switch assignment {
        case .merged: .merged
        case .closed: .closed
        case .open, .draft, .none: .open
        }
        return PullRequest(
            number: number,
            state: state,
            isDraft: assignment == .draft,
            url: "https://github.com/plume-fixture/stack/pull/\(number)",
            title: "Fixture pull request \(number)"
        )
    }

    /// `a=open,b=draft`; an entry that doesn't parse is skipped.
    static func overrides(parsing text: String) -> [String: Assignment] {
        var overrides: [String: Assignment] = [:]
        for pair in text.split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty, let assignment = Assignment(rawValue: parts[1]) else { continue }
            overrides[parts[0]] = assignment
        }
        return overrides
    }
}

actor FakeStackForgeClient: ForgeClient {
    static let scenarioKey = "PLUME_STACK_FIXTURE"
    static let pullRequestsKey = "PLUME_STACK_FIXTURE_PRS"
    static let delayKey = "PLUME_STACK_FIXTURE_DELAY"

    /// Built once from the launch environment, so its state lasts the run;
    /// nil when the variable is unset or names no scenario.
    static let shared: FakeStackForgeClient? = fromEnvironment(ProcessInfo.processInfo.environment)

    private(set) var server: FakeStackForgeServer
    nonisolated let delay: Duration

    init(server: FakeStackForgeServer, delay: Duration = .zero) {
        self.server = server
        self.delay = delay
    }

    static func fromEnvironment(_ environment: [String: String]) -> FakeStackForgeClient? {
        guard let name = environment[scenarioKey],
              let scenario = FakeStackForgeServer.Scenario(rawValue: name.isEmpty ? "mixed" : name)
        else { return nil }
        let overrides = environment[pullRequestsKey].map(FakeStackForgeServer.overrides(parsing:)) ?? [:]
        let parsed = environment[delayKey].flatMap(Double.init) ?? 0
        let seconds = parsed.isFinite ? min(max(0, parsed), 600) : 0
        return FakeStackForgeClient(
            server: FakeStackForgeServer(scenario: scenario, overrides: overrides),
            delay: .milliseconds(Int(seconds * 1000))
        )
    }

    func fetchPullRequests(forBranches branches: [String], in repository: String) async throws -> [String: PullRequest?] {
        if delay > .zero { try await Task.sleep(for: delay) }
        return try server.lookUp(branches)
    }

    func set(_ assignment: FakeStackForgeServer.Assignment, for branch: String) {
        server.set(assignment, for: branch)
    }
}
#endif
