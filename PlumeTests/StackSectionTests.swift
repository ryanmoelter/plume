import Foundation
import Synchronization
import Testing
@testable import Plume

/// The Stack section's pure parts: the tree order and distances the graph
/// gives it, the rows built from a snapshot, folding far branches, the
/// read-only loader, the store, and the fake forge.
///
/// The tree used throughout, children sorted by name:
///
///     a ─ b ─ c ─ d ─ e
///     │    └─ f
///     └─ g ─ h
private let tree: StackBranches = [
    "a": entry("main", "m"),
    "b": entry("a", "a1"),
    "c": entry("b", "b1"),
    "d": entry("c", "c1"),
    "e": entry("d", "d1"),
    "f": entry("b", "b1"),
    "g": entry("a", "a1"),
    "h": entry("g", "g1"),
]

private func snapshot(
    current: String,
    needsRestack: Set<String> = [],
    behindTrunk: Set<String> = [],
    pushed: Set<String> = Set(tree.keys)
) -> StackSnapshot {
    StackSnapshot(trunk: "main", current: current, branches: tree, needsRestack: needsRestack, behindTrunk: behindTrunk, pushed: pushed)
}

@MainActor
private func names(_ items: [InfoPaneFacts.StackFacts.Item]) -> [String] {
    items.map {
        switch $0 {
        case .branch(let row): row.name
        case .fold(let rows): "[" + rows.map(\.name).joined(separator: ",") + "]"
        }
    }
}

struct StackGraphTreeTests {
    @Test func depthFirstPutsEachBranchsSubtreeRightAfterIt() {
        #expect(StackGraph.depthFirst(tree, from: "a") == ["a", "b", "c", "d", "e", "f", "g", "h"])
        #expect(StackGraph.depthFirst(tree, from: "g") == ["g", "h"])
    }

    @Test func distancesCountHopsUpAndDown() {
        let distances = StackGraph.distances(tree, from: "d")
        #expect(distances == ["d": 0, "c": 1, "e": 1, "b": 2, "a": 3, "f": 3, "g": 4, "h": 5])
    }

    @Test func aParentOutsideTheStackIsNotAHop() {
        #expect(StackGraph.distances(tree, from: "a")["main"] == nil)
    }
}

@MainActor
struct StackFactsTests {
    @Test func rowsRunRootFirstWithDepthsAndMarkers() throws {
        let pullRequest = PullRequest(number: 7, state: .open, isDraft: true, url: "https://github.com/o/r/pull/7")
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d", needsRestack: ["d", "e"], behindTrunk: ["a"]),
            pullRequests: ["c": pullRequest],
            forge: .github
        ))
        #expect(facts.rows.map(\.name) == ["a", "b", "c", "d", "e", "f", "g", "h"])
        #expect(facts.rows.map(\.depth) == [0, 1, 2, 3, 4, 2, 1, 2])
        #expect(facts.rows.filter(\.isCurrent).map(\.name) == ["d"])
        #expect(facts.rows.filter(\.needsRestack).map(\.name) == ["d", "e"])
        #expect(facts.rows.filter(\.isBehindTrunk).map(\.name) == ["a"])
        #expect(facts.rows.first { $0.name == "c" }?.pullRequest == pullRequest)
        #expect(facts.rows.first { $0.name == "c" }?.url == URL(string: "https://github.com/o/r/pull/7"))
        #expect(facts.count == 8)
        #expect(facts.needsRestackCount == 2)
    }

    @Test func anUnpushedBranchShowsNoPullRequestEvenWhenTheForgeNamesOne() throws {
        let stale = PullRequest(number: 3, state: .merged, isDraft: false, url: "https://github.com/fork/r/pull/3")
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d", pushed: ["a"]),
            pullRequests: ["a": stale, "d": stale],
            forge: .github
        ))
        #expect(facts.rows.first { $0.name == "a" }?.pullRequest == stale)
        #expect(facts.rows.first { $0.name == "d" }?.pullRequest == nil)
        #expect(facts.rows.first { $0.name == "d" }?.url == nil)
    }

    @Test func noSnapshotOrAnUntrackedBranchMeansNoSection() {
        #expect(InfoPaneFacts.stack(snapshot: nil, pullRequests: nil, forge: nil) == nil)
        let untracked = StackSnapshot(trunk: "main", current: "zzz", branches: tree)
        #expect(InfoPaneFacts.stack(snapshot: untracked, pullRequests: nil, forge: nil) == nil)
    }

    @Test func anUnknownForgeLabelsLikeGitHub() throws {
        #expect(try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "a"), pullRequests: nil, forge: ForgeKind.none)).forge == .github)
        #expect(try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "a"), pullRequests: nil, forge: .gitlab)).forge == .gitlab)
    }

    @Test func farRunsBelowFoldAndALoneFarRowShows() throws {
        let facts = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "d"), pullRequests: nil, forge: .github))
        // a is three hops up but alone in its run; f, g and h are 3–5 hops away.
        #expect(names(facts.items(expandedFolds: [])) == ["a", "b", "c", "d", "e", "[f,g,h]"])
    }

    @Test func fromTheRootTheDeepEndFolds() throws {
        let facts = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "a"), pullRequests: nil, forge: .github))
        #expect(names(facts.items(expandedFolds: [])) == ["a", "b", "c", "[d,e]", "f", "g", "h"])
    }

    @Test func siblingsShowAndRunsAboveAndBelowFoldApart() throws {
        let facts = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "f"), pullRequests: nil, forge: .github))
        // c is f's sibling, two hops away.
        #expect(names(facts.items(expandedFolds: [])) == ["a", "b", "c", "[d,e]", "f", "[g,h]"])
    }

    @Test func aFoldCarriesTheMarkersOfTheRowsItHides() throws {
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d", needsRestack: ["g"], behindTrunk: ["a"]),
            pullRequests: nil,
            forge: .github
        ))
        let items = facts.items(expandedFolds: [])
        let fold = try #require(items.last)
        #expect(names([fold]) == ["[f,g,h]"])
        #expect(fold.needsRestack)
        #expect(!fold.isBehindTrunk)
        // a stays out of any fold, so its own row carries the marker.
        #expect(items.first?.isBehindTrunk == true)

        let quiet = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "d"), pullRequests: nil, forge: .github))
        #expect(quiet.items(expandedFolds: []).last?.needsRestack == false)
    }

    @Test func anExpandedFoldShowsItsRows() throws {
        let facts = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "f"), pullRequests: nil, forge: .github))
        #expect(names(facts.items(expandedFolds: ["g"])) == ["a", "b", "c", "[d,e]", "f", "g", "h"])
        #expect(names(facts.items(expandedFolds: ["d", "g"])) == ["a", "b", "c", "d", "e", "f", "g", "h"])
    }

    @Test func theSectionFollowsPullRequestsAndShowsWhenCollapsed() throws {
        var facts = InfoPaneFacts(tabID: UUID())
        facts.branch = InfoPaneFacts.Branch(name: "d", isWorktree: false, ahead: nil, behind: nil, isDirty: false)
        facts.stack = InfoPaneFacts.stack(snapshot: snapshot(current: "d"), pullRequests: nil, forge: .github)
        facts.canPinPullRequests = true
        facts.planTitle = "Plan"
        #expect(facts.sections == [.pullRequests, .stack, .plan, .branch])
        #expect(facts.collapsedSections == [.stack, .plan])

        facts.canPinPullRequests = false
        #expect(facts.sections == [.stack, .plan, .branch])
    }
}

struct StackSnapshotLoaderTests {
    /// main moved to m2 after a forked; b moved to b2 after c forked, so c
    /// and d above it need a restack.
    private func git(current: String?) -> FakeStackGit {
        FakeStackGit(
            tips: ["main": "m2", "a": "a1", "b": "b2", "c": "c1", "d": "d1", "loose": "l1"],
            ancestors: [
                "m1": [], "m2": ["m1"],
                "a1": ["m1"],
                "b1": ["a1", "m1"], "b2": ["b1", "a1", "m1"],
                "c1": ["b1", "a1", "m1"],
                "d1": ["c1", "b1", "a1", "m1"],
                "l1": ["m1"],
            ],
            current: current
        )
    }

    private func stateDirectory(_ branches: StackBranches) throws -> String {
        let directory = "\(try makeScratchDirectory())/stack"
        try StackStateStore(directory: directory).save(branches) { _ in }
        return directory
    }

    private let branches: StackBranches = [
        "a": entry("main", "m1"),
        "b": entry("a", "a1"),
        "c": entry("b", "b1"),
        "d": entry("c", "c1"),
    ]

    @Test func readsTheStackAndItsRestackState() throws {
        let directory = try stateDirectory(branches)
        let before = try String(contentsOfFile: "\(directory)/branches.json", encoding: .utf8)
        let snapshot = try #require(StackSnapshotLoader.snapshot(git: git(current: "b"), stateDirectory: directory, trunk: "main"))
        #expect(snapshot.current == "b")
        #expect(Set(snapshot.branches.keys) == ["a", "b", "c", "d"])
        #expect(snapshot.needsRestack == ["c", "d"])
        #expect(snapshot.behindTrunk == ["a"])
        #expect(try String(contentsOfFile: "\(directory)/branches.json", encoding: .utf8) == before)
    }

    @Test func anUntrackedOrDetachedCheckoutHasNoSnapshot() throws {
        let directory = try stateDirectory(branches)
        #expect(StackSnapshotLoader.snapshot(git: git(current: "loose"), stateDirectory: directory, trunk: "main") == nil)
        #expect(StackSnapshotLoader.snapshot(git: git(current: nil), stateDirectory: directory, trunk: "main") == nil)
        #expect(StackSnapshotLoader.snapshot(git: git(current: "b"), stateDirectory: "/nonexistent-stack", trunk: "main") == nil)
    }

    @Test func aPruneStaysInMemory() throws {
        var withDeleted = branches
        withDeleted["gone"] = entry("b", "b1")
        withDeleted["c"] = entry("gone", "g1")
        let directory = try stateDirectory(withDeleted)
        let before = try String(contentsOfFile: "\(directory)/branches.json", encoding: .utf8)
        let snapshot = try #require(StackSnapshotLoader.snapshot(git: git(current: "c"), stateDirectory: directory, trunk: "main"))
        #expect(snapshot.branches["c"]?.parent == "b")
        #expect(try String(contentsOfFile: "\(directory)/branches.json", encoding: .utf8) == before)
    }

    @Test func loadsARealRepository() throws {
        let repo = try StackScratchRepo()
        try repo.git("checkout", "-q", "-b", "one")
        let one = try repo.commit("one")
        try repo.git("checkout", "-q", "-b", "two")
        try repo.commit("two")
        try repo.writeState(["one": entry("main", try repo.rev("main")), "two": entry("one", one)])

        let load = StackSnapshotLoader.load(directory: repo.work, configuration: ProjectsConfiguration())
        #expect(load.stateDirectoryExists)
        #expect(load.stateDirectory.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            == URL(fileURLWithPath: repo.stateDirectory).resolvingSymlinksInPath().path)
        let snapshot = try #require(load.snapshot)
        #expect(snapshot.current == "two")
        #expect(Set(snapshot.branches.keys) == ["one", "two"])
        #expect(snapshot.needsRestack.isEmpty)
        #expect(snapshot.pushed.isEmpty)

        try repo.git("push", "-q", "origin", "one")
        #expect(StackSnapshotLoader.load(directory: repo.work, configuration: ProjectsConfiguration()).snapshot?.pushed == ["one"])
    }

    @Test func anUpstreamOfAnotherNameDoesNotCountAsPushed() throws {
        let repo = try StackScratchRepo()
        try repo.pushTrunk()
        try repo.git("fetch", "-q", "origin")
        try repo.git("checkout", "-q", "-b", "fix-tests", "--track", "origin/main")
        try repo.commit("fix")
        #expect(try repo.git("rev-parse", "--abbrev-ref", "fix-tests@{upstream}") == "origin/main")

        let pushed = StackSnapshotLoader.pushedBranches(git: ProcessStackGit(workingDirectory: repo.work))
        #expect(!pushed.contains("fix-tests"))
        #expect(pushed.contains("main"))
    }

    @Test func aRebaseKeepsTheLoadFromClearingTheStack() throws {
        let repo = try StackScratchRepo()
        try repo.git("checkout", "-q", "-b", "one")
        try repo.commit("one")
        try repo.writeState(["one": entry("main", try repo.rev("main"))])
        #expect(!StackSnapshotLoader.load(directory: repo.work, configuration: ProjectsConfiguration()).isRebasing)

        try repo.git("checkout", "-q", "--detach")
        let gitDirectory = try repo.git("rev-parse", "--absolute-git-dir")
        try FileManager.default.createDirectory(atPath: "\(gitDirectory)/rebase-merge", withIntermediateDirectories: true)
        let load = StackSnapshotLoader.load(directory: repo.work, configuration: ProjectsConfiguration())
        #expect(load.snapshot == nil)
        #expect(load.isRebasing)
    }

    @Test func aBranchWhoseRemoteHeadWasPrunedStillCountsAsPushed() throws {
        let repo = try StackScratchRepo()
        try repo.git("checkout", "-q", "-b", "one")
        let one = try repo.commit("one")
        try repo.git("checkout", "-q", "-b", "two")
        try repo.commit("two")
        try repo.writeState(["one": entry("main", try repo.rev("main")), "two": entry("one", one)])
        try repo.git("push", "-q", "-u", "origin", "one", "two")
        try repo.git("push", "-q", "origin", "--delete", "two")
        try repo.git("fetch", "-q", "--prune", "origin")
        #expect(try repo.git("for-each-ref", "--format=%(refname)", "refs/remotes/origin") == "refs/remotes/origin/one")

        let pushed = StackSnapshotLoader.pushedBranches(git: ProcessStackGit(workingDirectory: repo.work))
        #expect(pushed.isSuperset(of: ["one", "two"]))
        #expect(!pushed.contains("main"))
        #expect(StackSnapshotLoader.load(directory: repo.work, configuration: ProjectsConfiguration()).snapshot?.pushed == ["one", "two"])
    }
}

@MainActor
struct StackStoreTests {
    nonisolated private static let load = StackLoad(
        stateDirectory: "/repo/.git/stack",
        originURL: "git@github.com:o/r.git",
        forge: .github,
        snapshot: snapshot(current: "d")
    )

    @Test func localStateArrivesThenOneLookupForTheWholeStack() async throws {
        let client = FakeStackForgeClient(server: FakeStackForgeServer(scenario: .mixed))
        let store = StackStore(load: { _, _ in Self.load }, client: { _, _ in client })
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()

        #expect(store.snapshot(for: "/repo") == Self.load.snapshot)
        #expect(store.forge(for: "/repo") == .github)
        let pullRequests = try #require(store.pullRequests(for: "/repo"))
        // mixed: a open, b draft, c merged, d closed, e none, then again.
        #expect(pullRequests["a"]?.number == 101)
        #expect(pullRequests["b"]?.isDraft == true)
        #expect(pullRequests["c"]?.state == .merged)
        #expect(pullRequests["e"] == nil)
        #expect(await client.server.settled == Set(tree.keys))
        store.reset()
    }

    @Test func onlyPushedBranchesAreLookedUp() async {
        var load = Self.load
        load.snapshot?.pushed = ["a", "b"]
        let client = FakeStackForgeClient(server: FakeStackForgeServer(scenario: .mixed))
        let store = StackStore(load: { [load] _, _ in load }, client: { _, _ in client })
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()

        #expect(await client.server.settled == ["a", "b"])
        #expect(store.pullRequests(for: "/repo").map { Set($0.keys) } == ["a", "b"])
        store.reset()
    }

    @Test func aRebasingLoadKeepsTheLastStackAndPullRequests() async {
        let loads = LoadSequence([Self.load, StackLoad(stateDirectory: "/repo/.git/stack", forge: .github, isRebasing: true)])
        let client = FakeStackForgeClient(server: FakeStackForgeServer(scenario: .mixed))
        let store = StackStore(load: { _, _ in loads.next() }, client: { _, _ in client })
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()
        let pullRequests = store.pullRequests(for: "/repo")
        #expect(pullRequests != nil)

        store.release("/repo")
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()
        #expect(store.snapshot(for: "/repo") == Self.load.snapshot)
        #expect(store.pullRequests(for: "/repo") == pullRequests)
        store.reset()
    }

    @Test func withNothingPushedTheForgeIsNeverAsked() async {
        var load = Self.load
        load.snapshot?.pushed = []
        let client = FakeStackForgeClient(server: FakeStackForgeServer(scenario: .mixed))
        let store = StackStore(load: { [load] _, _ in load }, client: { _, _ in client })
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()

        #expect(await client.server.settled.isEmpty)
        #expect(store.pullRequests(for: "/repo") == [:])
        store.reset()
    }

    @Test func withPullRequestStatusOffTheForgeIsNeverAsked() async {
        let client = FakeStackForgeClient(server: FakeStackForgeServer(scenario: .mixed))
        let store = StackStore(load: { _, _ in Self.load }, client: { _, _ in client })
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: false)
        await store.settle()

        #expect(store.snapshot(for: "/repo") != nil)
        #expect(store.pullRequests(for: "/repo") == nil)
        #expect(await client.server.settled.isEmpty)

        store.setFetchesPullRequests(true, for: "/repo")
        await store.settle()
        #expect(store.pullRequests(for: "/repo")?.isEmpty == false)
        store.reset()
    }

    @Test func aFailedLookupLeavesTheBranchesShowing() async {
        let client = FakeStackForgeClient(server: FakeStackForgeServer(scenario: .failing))
        let store = StackStore(load: { _, _ in Self.load }, client: { _, _ in client })
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()

        #expect(store.snapshot(for: "/repo") != nil)
        #expect(store.pullRequests(for: "/repo") == nil)
        store.reset()
    }
}

struct FakeStackForgeTests {
    @Test func mixedNumbersBranchesInNameOrderAndRemembersThem() throws {
        var server = FakeStackForgeServer(scenario: .mixed)
        let first = try server.lookUp(["b", "a"])
        #expect(first["a"]??.number == 101)
        #expect(first["b"]??.isDraft == true)
        let second = try server.lookUp(["a", "b", "c"])
        #expect(second["a"] == first["a"])
        #expect(second["c"]??.state == .merged)
    }

    @Test func twoRunsGiveTheSameState() throws {
        var one = FakeStackForgeServer(scenario: .mixed)
        var two = FakeStackForgeServer(scenario: .mixed)
        _ = try one.lookUp(["x", "y", "z", "w", "v", "u"])
        _ = try two.lookUp(["u", "v", "w", "x", "y", "z"])
        #expect(one == two)
    }

    @Test func overridesWinAndSomeoneElseCanMerge() throws {
        var server = FakeStackForgeServer(scenario: .none, overrides: FakeStackForgeServer.overrides(parsing: "a=closed, b=bogus,c"))
        #expect(server.overrides == ["a": .closed])
        let first = try server.lookUp(["a", "b"])
        #expect(first["a"]??.state == .closed)
        #expect(first["b"] == .some(nil))

        server.set(.merged, for: "a")
        #expect(try server.lookUp(["a"])["a"]??.state == .merged)
        #expect(try server.lookUp(["a"])["a"]??.number == first["a"]??.number)
    }

    @Test func failingRefusesEveryLookup() {
        var server = FakeStackForgeServer(scenario: .failing)
        #expect(throws: ForgeError.self) { try server.lookUp(["a"]) }
    }

    @Test func theEnvironmentPicksTheScenario() async {
        #expect(FakeStackForgeClient.fromEnvironment([:]) == nil)
        #expect(FakeStackForgeClient.fromEnvironment(["PLUME_STACK_FIXTURE": "nope"]) == nil)
        let client = FakeStackForgeClient.fromEnvironment([
            "PLUME_STACK_FIXTURE": "",
            "PLUME_STACK_FIXTURE_PRS": "a=draft",
            "PLUME_STACK_FIXTURE_DELAY": "0.5",
        ])
        #expect(client?.delay == .milliseconds(500))
        #expect(await client?.server.scenario == .mixed)
        #expect(await client?.server.overrides == ["a": .draft])
    }
}

/// Hands out loads in order, repeating the last.
private final class LoadSequence: Sendable {
    private let loads: Mutex<[StackLoad]>

    init(_ loads: [StackLoad]) {
        self.loads = Mutex(loads)
    }

    func next() -> StackLoad {
        loads.withLock { loads in loads.count > 1 ? loads.removeFirst() : loads[0] }
    }
}
