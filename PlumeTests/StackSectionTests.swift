import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import Plume

/// The stack's pure parts: the tree order and distances the graph gives it,
/// the rows and lanes built from a snapshot, folding far branches, its place
/// in the pull request section, the read-only loader, the store, and the
/// fake forge.
///
/// The tree used throughout, children sorted by name, and how
/// `plume stack list` draws it, the last child continuing its parent's lane:
///
///     a ─ b ─ c ─ d ─ e        │ ● h
///     │    └─ f                │ ● g
///     └─ g ─ h                 │ │ ● f
///                              │ │ │ ● e
///                              │ │ │ ● d
///                              │ │ │ ● c
///                              │ │ ├─╯
///                              │ │ ● b
///                              │ ├─╯
///                              │ ● a
///                              ├─╯
///                              ● main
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
private func names(_ rows: [InfoPaneFacts.StackFacts.GraphRow]) -> [String] {
    rows.map {
        switch $0.kind {
        case .branch(let row): row.name
        case .fold(let rows): "[" + rows.map(\.name).joined(separator: ",") + "]"
        case .foldHeader(let rows): "^[" + rows.map(\.name).joined(separator: ",") + "]"
        case .trunk(let name): "(\(name))"
        case .issue(let id, let rows, let isExpanded): id + (isExpanded ? "" : "[" + rows.map(\.name).joined(separator: ",") + "]")
        }
    }
}

/// `docs/stack-port.md`'s fixture: `side` forks off `one`.
private let fixture: StackBranches = [
    "one": entry("main", "m"),
    "two": entry("one", "o1"),
    "three": entry("two", "t1"),
    "four": entry("three", "t2"),
    "five": entry("four", "f1"),
    "side": entry("one", "o1"),
]

@MainActor
private func fixtureFacts(current: String) throws -> InfoPaneFacts.StackFacts {
    let snapshot = StackSnapshot(trunk: "main", current: current, branches: fixture, pushed: Set(fixture.keys))
    return try #require(InfoPaneFacts.stack(snapshot: snapshot, pullRequests: nil, forge: .github))
}

struct StackGraphTreeTests {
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
    static let repository = ForgeIdentity(originURL: "git@github.com:o/r.git", forge: .github)

    static func source(_ branch: String, repository: ForgeIdentity = repository) -> PullRequestSource {
        PullRequestSource(branch: branch, repository: repository)
    }

    @Test func rowsRunNewestFirstOnTheirLanesWithMarkers() throws {
        let pullRequest = PullRequest(number: 7, state: .open, isDraft: true, url: "https://github.com/o/r/pull/7")
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d", needsRestack: ["d", "e"], behindTrunk: ["a"]),
            pullRequests: ["c": pullRequest],
            forge: .github
        ))
        #expect(facts.rows.map(\.name) == ["h", "g", "f", "e", "d", "c", "b", "a"])
        #expect(facts.rows.map(\.lane) == [1, 1, 2, 3, 3, 3, 2, 1])
        #expect(facts.rows.map(\.parent) == ["g", "a", "b", "d", "c", "b", "a", nil])
        #expect(facts.rows.filter(\.isCurrent).map(\.name) == ["d"])
        #expect(facts.rows.filter(\.needsRestack).map(\.name) == ["e", "d"])
        #expect(facts.rows.filter(\.isBehindTrunk).map(\.name) == ["a"])
        #expect(facts.rows.first { $0.name == "c" }?.pullRequest == pullRequest)
        #expect(facts.rows.first { $0.name == "c" }?.url == URL(string: "https://github.com/o/r/pull/7"))
        #expect(facts.count == 8)
        #expect(facts.needsRestackCount == 2)
    }

    @Test func theFixtureMatchesTheCommandLinesLayout() throws {
        let rows = try fixtureFacts(current: "two").layout(openedBranches: [])
        #expect(names(rows) == ["five", "four", "three", "two", "side", "one", "(main)"])
        #expect(rows.map(\.lane) == [1, 1, 1, 1, 2, 1, 0])
        #expect(rows.map(\.parentID) == ["branch:four", "branch:three", "branch:two", "branch:one", "branch:one", "trunk:main", nil])
    }

    @Test func forksPastThreeLanesKeepIndenting() throws {
        let deep: StackBranches = [
            "a": entry("main", "m"),
            "b": entry("a", "a1"), "z": entry("a", "a1"),
            "c": entry("b", "b1"), "y": entry("b", "b1"),
            "d": entry("c", "c1"), "x": entry("c", "c1"),
            "e": entry("d", "d1"), "w": entry("d", "d1"),
        ]
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: StackSnapshot(trunk: "main", current: "e", branches: deep),
            pullRequests: nil,
            forge: .github
        ))
        #expect(facts.rows.map(\.name) == ["z", "y", "x", "w", "e", "d", "c", "b", "a"])
        #expect(facts.rows.map(\.lane) == [1, 2, 3, 4, 5, 4, 3, 2, 1])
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

    @Test func theCurrentRowPrefersTheBranchsOwnPullRequest() throws {
        let own = PullRequest(number: 9, state: .open, isDraft: false, url: "https://github.com/o/r/pull/9")
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d"),
            pullRequests: nil,
            currentPullRequest: own,
            currentPullRequestSource: Self.source("d"),
            repository: Self.repository,
            forge: .github
        ))
        #expect(facts.rows.first { $0.name == "d" }?.pullRequest == own)
        #expect(facts.rows.filter { $0.pullRequest != nil }.map(\.name) == ["d"])

        let looked = PullRequest(number: 4, state: .open, isDraft: false, url: "https://github.com/o/r/pull/4")
        let answered = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d"),
            pullRequests: ["d": looked],
            currentPullRequest: own,
            currentPullRequestSource: Self.source("d"),
            repository: Self.repository,
            forge: .github
        ))
        #expect(answered.rows.first { $0.name == "d" }?.pullRequest == own)
    }

    @Test func anotherBranchsPullRequestNeverShowsOnTheCurrentRow() throws {
        let previous = PullRequest(number: 9, state: .open, isDraft: false, url: "https://github.com/o/r/pull/9")
        let looked = PullRequest(number: 4, state: .open, isDraft: false, url: "https://github.com/o/r/pull/4")
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d"),
            pullRequests: ["d": looked],
            currentPullRequest: previous,
            currentPullRequestSource: Self.source("c"),
            repository: Self.repository,
            forge: .github
        ))
        #expect(facts.rows.first { $0.name == "d" }?.pullRequest == looked)
    }

    @Test func anotherRepositorysPullRequestNeverShowsOnTheCurrentRow() throws {
        let previous = PullRequest(number: 9, state: .open, isDraft: false, url: "https://github.com/old/r/pull/9")
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d"),
            pullRequests: nil,
            currentPullRequest: previous,
            currentPullRequestSource: Self.source("d", repository: ForgeIdentity(originURL: "git@github.com:old/r.git", forge: .github)),
            repository: Self.repository,
            forge: .github
        ))
        #expect(facts.rows.first { $0.name == "d" }?.pullRequest == nil)

        let unknown = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d"),
            pullRequests: nil,
            currentPullRequest: previous,
            currentPullRequestSource: Self.source("d"),
            repository: nil,
            forge: .github
        ))
        #expect(unknown.rows.first { $0.name == "d" }?.pullRequest == nil)
    }

    @Test func anUnpushedCurrentBranchShowsNoPullRequestFromEitherSource() throws {
        let own = PullRequest(number: 9, state: .open, isDraft: false, url: "https://github.com/o/r/pull/9")
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d", pushed: ["a"]),
            pullRequests: ["d": own],
            currentPullRequest: own,
            currentPullRequestSource: Self.source("d"),
            repository: Self.repository,
            forge: .github
        ))
        #expect(facts.rows.first { $0.name == "d" }?.pullRequest == nil)
    }

    @Test func aPinOfTheBranchsPullRequestStaysWhileTheStackShowsIt() throws {
        let own = PullRequest(number: 1, state: .open, isDraft: false, url: "https://github.com/a/b/pull/1")
        let branch = InfoPaneFacts.pullRequest(state: .pullRequest(own)) { $0.checkRollup(ignoredWhenPending: []) }
        let unpushed = InfoPaneFacts.stack(
            snapshot: snapshot(current: "d", pushed: ["a"]),
            pullRequests: nil,
            currentPullRequest: own,
            currentPullRequestSource: Self.source("d"),
            repository: Self.repository,
            forge: .github
        )
        let pushed = InfoPaneFacts.stack(
            snapshot: snapshot(current: "d"),
            pullRequests: nil,
            currentPullRequest: own,
            currentPullRequestSource: Self.source("d"),
            repository: Self.repository,
            forge: .github
        )
        #expect(InfoPaneFacts.editedPullRequestURL(branch, stack: unpushed) == nil)
        #expect(InfoPaneFacts.editedPullRequestURL(branch, stack: pushed) == nil)
        #expect(InfoPaneFacts.editedPullRequestURL(branch, stack: nil) == URL(string: "https://github.com/a/b/pull/1"))
    }

    @Test func aParentLoopDrawsEachBranchOnce() throws {
        let loop: StackBranches = ["a": entry("b", "b1"), "b": entry("a", "a1")]
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: StackSnapshot(trunk: "main", current: "a", branches: loop),
            pullRequests: nil,
            forge: .github
        ))
        #expect(Set(facts.rows.map(\.name)) == ["a", "b"])
        #expect(facts.rows.count == 2)
        #expect(facts.rows.last?.parent == nil)
        #expect(facts.layout(openedBranches: []).dropLast().last?.parentID == "trunk:main")

        let selfLoop = try #require(InfoPaneFacts.stack(
            snapshot: StackSnapshot(trunk: "main", current: "a", branches: ["a": entry("a", "a1")]),
            pullRequests: nil,
            forge: .github
        ))
        #expect(names(selfLoop.layout(openedBranches: [])) == ["a", "(main)"])
        #expect(selfLoop.layout(openedBranches: []).first?.parentID == "trunk:main")
    }

    @Test func noSnapshotOrAnUntrackedBranchMeansNoStack() {
        #expect(InfoPaneFacts.stack(snapshot: nil, pullRequests: nil, forge: nil) == nil)
        let untracked = StackSnapshot(trunk: "main", current: "zzz", branches: tree)
        #expect(InfoPaneFacts.stack(snapshot: untracked, pullRequests: nil, forge: nil) == nil)
    }

    @Test func anUnknownForgeLabelsLikeGitHub() throws {
        #expect(try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "a"), pullRequests: nil, forge: ForgeKind.none)).forge == .github)
        #expect(try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "a"), pullRequests: nil, forge: .gitlab)).forge == .gitlab)
    }

    @Test func aFarRunOnOneLaneFoldsAndAFoldNeverCrossesAFork() throws {
        let facts = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "d"), pullRequests: nil, forge: .github))
        // g and h are 4–5 hops away on lane 1; f (3 hops) and a (3 hops) are alone on their lanes.
        let rows = facts.layout(openedBranches: [])
        #expect(names(rows) == ["[h,g]", "f", "e", "d", "c", "b", "a", "(main)"])
        #expect(rows.map(\.lane) == [1, 2, 3, 3, 3, 2, 1, 0])
        #expect(rows.first?.id == "fold:h")
        #expect(rows.first?.parentID == "branch:a")
    }

    @Test func aBranchStackedOnAFoldHangsFromIt() throws {
        let facts = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "a"), pullRequests: nil, forge: .github))
        let rows = facts.layout(openedBranches: [])
        #expect(names(rows) == ["h", "g", "f", "[e,d]", "c", "b", "a", "(main)"])
        #expect(rows.first { $0.id == "fold:e" }?.parentID == "branch:c")
    }

    @Test func foldsFollowTheFixturesCurrentBranch() throws {
        #expect(names(try fixtureFacts(current: "one").layout(openedBranches: []))
            == ["[five,four]", "three", "two", "side", "one", "(main)"])
        #expect(names(try fixtureFacts(current: "five").layout(openedBranches: []))
            == ["five", "four", "three", "two", "side", "one", "(main)"])
        let fromSide = try fixtureFacts(current: "side").layout(openedBranches: [])
        #expect(names(fromSide) == ["[five,four,three]", "two", "side", "one", "(main)"])
        #expect(fromSide.first { $0.id == "branch:two" }?.parentID == "branch:one")
        #expect(fromSide.first?.parentID == "branch:two")
    }

    @Test func aFoldCarriesTheMarkersOfTheRowsItHides() throws {
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d", needsRestack: ["g"], behindTrunk: ["a"]),
            pullRequests: nil,
            forge: .github
        ))
        let rows = facts.layout(openedBranches: [])
        let fold = try #require(rows.first)
        #expect(names([fold]) == ["[h,g]"])
        #expect(fold.needsRestack)
        #expect(!fold.isBehindTrunk)
        // a stays out of any fold, so its own row carries the marker.
        #expect(rows.first { $0.id == "branch:a" }?.isBehindTrunk == true)

        let quiet = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "d"), pullRequests: nil, forge: .github))
        #expect(quiet.layout(openedBranches: []).first?.needsRestack == false)
    }

    @Test func anExpandedFoldShowsItsRows() throws {
        let facts = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "f"), pullRequests: nil, forge: .github))
        #expect(names(facts.layout(openedBranches: [])) == ["[h,g]", "f", "[e,d]", "c", "b", "a", "(main)"])
        #expect(names(facts.layout(openedBranches: ["g"])) == ["^[h,g]", "h", "g", "f", "[e,d]", "c", "b", "a", "(main)"])
        #expect(names(facts.layout(openedBranches: ["h", "d"]))
            == ["^[h,g]", "h", "g", "f", "^[e,d]", "e", "d", "c", "b", "a", "(main)"])
        let rows = facts.layout(openedBranches: ["g"])
        #expect(rows.first?.id == "fold-header:h")
        #expect(rows.first?.lane == 1)
    }

    /// `h` is the newest branch, so nothing runs into its header from above,
    /// while `x3` stacks on `x2` and its line passes through `x2`'s header.
    @Test func aFoldHeaderLinesDownOnlyWhenABranchStacksOnItsRun() throws {
        let facts = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "f"), pullRequests: nil, forge: .github))
        let newest = try #require(facts.layout(openedBranches: ["g"]).first { $0.id == "fold-header:h" })
        #expect(newest.parentID == nil)

        let chain: StackBranches = [
            "x1": entry("main", "m"),
            "x2": entry("x1", "a"),
            "x3": entry("x2", "b"),
            "x4": entry("x3", "c"),
            "x5": entry("x4", "d"),
        ]
        let stacked = try #require(InfoPaneFacts.stack(
            snapshot: StackSnapshot(trunk: "main", current: "x5", branches: chain),
            pullRequests: nil,
            forge: .github
        ))
        let rows = stacked.layout(openedBranches: ["x1"])
        #expect(names(rows) == ["x5", "x4", "x3", "^[x2,x1]", "x2", "x1", "(main)"])
        #expect(rows.first { $0.id == "fold-header:x2" }?.parentID == "branch:x2")
        #expect(rows.first { $0.id == "branch:x3" }?.parentID == "fold-header:x2")
    }

    /// From `x5`, `x2` and `x1` fold; `x3` above them and `f`, forked off
    /// `x2`, both hang from the opened run's header instead of `x2`.
    @Test func linesIntoAnOpenedRunEndAtItsHeader() throws {
        let chain: StackBranches = [
            "x1": entry("main", "m"),
            "x2": entry("x1", "a"),
            "x3": entry("x2", "b"),
            "x4": entry("x3", "c"),
            "x5": entry("x4", "d"),
            "f": entry("x2", "b"),
        ]
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: StackSnapshot(trunk: "main", current: "x5", branches: chain),
            pullRequests: nil,
            forge: .github
        ))
        #expect(names(facts.layout(openedBranches: [])) == ["x5", "x4", "x3", "f", "[x2,x1]", "(main)"])
        let rows = facts.layout(openedBranches: ["x1"])
        #expect(names(rows) == ["x5", "x4", "x3", "f", "^[x2,x1]", "x2", "x1", "(main)"])
        let parents = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.parentID) })
        #expect(parents["branch:x3"] == "fold-header:x2")
        #expect(parents["branch:f"] == "fold-header:x2")
        #expect(parents["fold-header:x2"] == "branch:x2")
        #expect(parents["branch:x2"] == "branch:x1")
    }

    @Test func anOpenedFoldStaysOpenWhenTheCurrentBranchMoves() throws {
        #expect(names(try fixtureFacts(current: "one").layout(openedBranches: ["four"]))
            == ["^[five,four]", "five", "four", "three", "two", "side", "one", "(main)"])
        #expect(names(try fixtureFacts(current: "side").layout(openedBranches: ["four"]))
            == ["^[five,four,three]", "five", "four", "three", "two", "side", "one", "(main)"])
    }

    @Test func branchesForOneIssueGatherUnderIt() throws {
        let facts = try fixtureFacts(current: "one")
        let issueIDs = ["four": "P-1", "three": "P-1", "two": "P-2", "side": "P-1"]
        let rows = facts.layout(openedBranches: [], issueIDs: issueIDs)
        #expect(names(rows) == ["five", "P-1[four,three]", "P-2[two]", "P-1[side]", "one", "(main)"])
        #expect(rows.map(\.lane) == [1, 1, 1, 2, 1, 0])
        #expect(rows.map(\.parentID) == ["issue:P-1:four", "issue:P-2:two", "branch:one", "branch:one", "trunk:main", nil])
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test func anExpandedIssuesBranchesFollowOneLaneRight() throws {
        let issueIDs = ["four": "P-1", "three": "P-1"]
        let rows = try fixtureFacts(current: "one").layout(openedBranches: [], issueIDs: issueIDs, expandedIssues: ["P-1"])
        #expect(names(rows) == ["five", "P-1", "four", "three", "two", "side", "one", "(main)"])
        #expect(rows.map(\.lane) == [1, 1, 2, 2, 1, 2, 1, 0])
        #expect(rows.map(\.parentID) == [
            "issue:P-1:four", "branch:two", "branch:three", nil, "branch:one", "branch:one", "trunk:main", nil,
        ])
        #expect(rows[1].lastBranchID == "branch:three")
        #expect(rows.compactMap(\.issueID) == ["P-1", "P-1"])
    }

    @Test func aForkSplitsAnIssuesBranches() throws {
        let issueIDs = ["two": "P-1", "side": "P-2", "one": "P-1"]
        let rows = try fixtureFacts(current: "one").layout(openedBranches: ["four"], issueIDs: issueIDs)
        #expect(names(rows).suffix(4) == ["P-1[two]", "P-2[side]", "P-1[one]", "(main)"])
        #expect(rows.suffix(4).map(\.parentID) == ["issue:P-1:one", "issue:P-1:one", "trunk:main", nil])
    }

    @Test func siblingForksEachHangFromTheirParent() throws {
        let siblings: StackBranches = [
            "p": entry("main", "m"),
            "a": entry("p", "p1"),
            "b": entry("p", "p1"),
            "c": entry("p", "p1"),
        ]
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: StackSnapshot(trunk: "main", current: "p", branches: siblings),
            pullRequests: nil,
            forge: .github
        ))
        let rows = facts.layout(openedBranches: [])
        #expect(names(rows) == ["c", "a", "b", "p", "(main)"])
        #expect(rows.map(\.lane) == [1, 2, 2, 1, 0])
        #expect(rows.map(\.parentID) == ["branch:p", "branch:p", "branch:p", "trunk:main", nil])
    }

    @Test func theCurrentForkKeepsItsOwnPullRequestForItsChecksRow() throws {
        let own = PullRequest(number: 4, state: .open, isDraft: false, url: "https://github.com/o/r/pull/4")
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: StackSnapshot(trunk: "main", current: "side", branches: fixture, pushed: Set(fixture.keys)),
            pullRequests: nil,
            currentPullRequest: own,
            currentPullRequestSource: Self.source("side"),
            repository: Self.repository,
            forge: .github
        ))
        let side = try #require(facts.layout(openedBranches: []).first { $0.id == "branch:side" })
        #expect(side.lane == 2)
        #expect(side.rows.first?.isCurrent == true)
        #expect(side.rows.first?.url == URL(string: own.url ?? ""))
        // The checks row starts at the fork's node, clear of lane 1's line.
        #expect(StackGraphLayout.nodeLeading(lane: side.lane) == StackGraphLayout.laneStep)
    }

    @Test func pullRequestsCountOnceEach() throws {
        let shared = PullRequest(number: 5, state: .open, isDraft: false, url: "https://github.com/o/r/pull/5")
        let other = PullRequest(number: 6, state: .merged, isDraft: false, url: "https://github.com/o/r/pull/6")
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "a"),
            pullRequests: ["a": shared, "b": shared, "e": other],
            forge: .github
        ))
        #expect(facts.pullRequestURLs.sorted() == ["https://github.com/o/r/pull/5", "https://github.com/o/r/pull/6"])
    }

    @Test func theTrunkIsAheadOnlyWhenTheRootIsBehindIt() throws {
        let behind = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "d", behindTrunk: ["a"]), pullRequests: nil, forge: .github))
        #expect(behind.isTrunkAhead)
        let even = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "d"), pullRequests: nil, forge: .github))
        #expect(!even.isTrunkAhead)
        // Only a root is ever behind the trunk; a mark on another branch doesn't count.
        let notRoot = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "d", behindTrunk: ["b"]), pullRequests: nil, forge: .github))
        #expect(!notRoot.isTrunkAhead)
    }

    @Test func aForksLineBendsWithinItsRow() {
        let edge = StackGraphLayout.edge(from: CGPoint(x: 20, y: 10), to: CGPoint(x: 10, y: 40), joinY: 22)
        #expect(edge.currentPoint == CGPoint(x: 10, y: 40))
        let bounds = edge.boundingRect
        #expect(bounds.minX == 10 && bounds.maxX == 20)
        #expect(bounds.minY == 10 && bounds.maxY == 40)

        let straight = StackGraphLayout.edge(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 40), joinY: 22)
        #expect(straight.boundingRect == CGRect(x: 10, y: 10, width: 0, height: 30))
    }

    @Test func theStackLivesInThePullRequestSectionEvenWithNoPullRequest() throws {
        var facts = InfoPaneFacts(tabID: UUID())
        facts.branch = InfoPaneFacts.Branch(name: "d", isWorktree: false, ahead: nil, behind: nil, isDirty: false)
        facts.stack = InfoPaneFacts.stack(snapshot: snapshot(current: "d"), pullRequests: nil, forge: .github)
        facts.planTitle = "Plan"
        #expect(facts.sections == [.pullRequests, .plan, .branch])
        #expect(facts.collapsedSections == [.pullRequests, .plan])

        facts.stack = nil
        #expect(facts.sections == [.plan, .branch])
        #expect(facts.collapsedSections == [.plan])
    }
}

@MainActor
struct StackGraphGeometryTests {
    @Test func theTrunkNeverShiftsLaneOne() {
        #expect(StackGraphLayout.nodeLeading(lane: 0) == 0)
        #expect(StackGraphLayout.nodeLeading(lane: 1) == 0)
        #expect(StackGraphLayout.labelLeading(lane: 0) == StackGraphLayout.labelLeading(lane: 1))
        #expect(StackGraphLayout.labelLeading(lane: 1) == InfoPaneLayout.iconColumnWidth + InfoPaneLayout.columnSpacing)
    }

    @Test func aForksTrackRunsUnderItsParentsName() {
        for lane in 1...4 {
            let center = StackGraphLayout.nodeLeading(lane: lane + 1) + StackGraphLayout.laneWidth / 2
            #expect(center == StackGraphLayout.labelLeading(lane: lane))
        }
        let indent = StackGraphLayout.labelLeading(lane: 1) - StackGraphLayout.laneWidth / 2
        #expect(StackGraphLayout.labelLeading(lane: 3) - StackGraphLayout.nodeLeading(lane: 3) - StackGraphLayout.laneWidth / 2 == indent)
    }

    @Test func aForksBendSpansFromItsNodeToItsRowsBottom() throws {
        let child = CGRect(x: 16, y: 0, width: 12, height: 12)
        let parent = CGRect(x: 2, y: 40, width: 12, height: 12)
        let joinY: CGFloat = 30
        var elements: [Path.Element] = []
        StackGraphLayout.edge(fromNode: child, toNode: parent, joinY: joinY).forEach { elements.append($0) }
        #expect(elements.count == 3)
        guard case .move(let start) = elements[0],
              case .curve(let end, let control1, let control2) = elements[1],
              case .line(let last) = elements[2]
        else {
            Issue.record("expected a move, a curve and a line, got \(elements)")
            return
        }
        #expect(start == CGPoint(x: child.midX, y: child.maxY + StackGraphLayout.nodeGap))
        #expect(end == CGPoint(x: parent.midX, y: joinY))
        #expect(control1.x == child.midX && control2.x == parent.midX)
        #expect(last == CGPoint(x: parent.midX, y: parent.minY - StackGraphLayout.nodeGap))
    }

    /// The root's glyph sits in lane 1 (x 2...14) of a row spanning y 0...40;
    /// the trunk's dot sits at the column's leading edge in the row below.
    private let root = CGRect(x: 2, y: 14, width: 12, height: 12)
    private let rootRowTop: CGFloat = 0
    private let dot = CGRect(x: 0, y: 50, width: 5, height: 5)

    @Test func theRootsLineBendsIntoTheTopOfTheTrunkDot() throws {
        var elements: [Path.Element] = []
        StackGraphLayout.edge(fromNode: root, toNode: dot, joinY: dot.minY).forEach { elements.append($0) }
        guard elements.count == 3, case .curve(let end, _, _) = elements[1] else {
            Issue.record("expected a move, a curve and a line, got \(elements)")
            return
        }
        #expect(end.x == dot.midX)
        #expect(end.y == dot.minY - StackGraphLayout.nodeGap)
    }

    @Test func theTrunksLineFadesFromHalfwayUpToItsTop() throws {
        let top = StackGraphLayout.trunkContinuationTop(fromNode: dot, toRootNode: root, rootRowTop: rootRowTop)
        #expect(top == root.maxY + StackGraphLayout.nodeGap)
        let fade = try #require(StackGraphLayout.trunkFade(atX: dot.midX, lineBottom: top + 20, lineTop: top))
        #expect(fade.start == CGPoint(x: dot.midX, y: top + 10))
        #expect(fade.end == CGPoint(x: dot.midX, y: top))
    }

    @Test func theTrunksLineStaysOpaqueWithNoHeight() {
        let top = StackGraphLayout.trunkContinuationTop(fromNode: dot, toRootNode: root, rootRowTop: rootRowTop)
        #expect(StackGraphLayout.trunkFade(atX: dot.midX, lineBottom: top, lineTop: top) == nil)
        #expect(StackGraphLayout.trunkFade(atX: dot.midX, lineBottom: top - 4, lineTop: top) == nil)
    }

    @Test func theTrunksLineRisesFromItsDotToTheRootsGlyph() {
        let bounds = StackGraphLayout.trunkContinuation(fromNode: dot, toRootNode: root, rootRowTop: rootRowTop).boundingRect
        let top = root.maxY + StackGraphLayout.nodeGap
        let start = StackGraphLayout.trunkContinuationStart(fromNode: dot, toRootNode: root, rootRowTop: rootRowTop)
        #expect(start < dot.minY - StackGraphLayout.nodeGap)
        #expect(bounds.minX == dot.midX && bounds.width == 0)
        #expect(bounds.minY == top)
        #expect(abs(bounds.height - (start - top)) < 1e-3)
    }

    @Test func theTrunksLineStartsWhereTheRootsCurveLeavesIt() throws {
        let bend = try #require(StackGraphLayout.Bend(
            from: CGPoint(x: root.midX, y: root.maxY + StackGraphLayout.nodeGap),
            to: CGPoint(x: dot.midX, y: dot.minY - StackGraphLayout.nodeGap),
            joinY: dot.minY
        ))
        let start = StackGraphLayout.trunkContinuationStart(fromNode: dot, toRootNode: root, rootRowTop: rootRowTop)
        let separation = StackGraphLayout.trunkLineSeparation
        #expect(abs(bend.x(atY: start) - dot.midX) >= separation - 1e-6)
        #expect(abs(bend.x(atY: start + 0.05) - dot.midX) < separation)
    }

    @Test func theTrunksLineStartsAtTheDotWhenTheCurveNeverLeavesIt() {
        let nearRoot = CGRect(x: -2.5, y: 14, width: 12, height: 12)
        let start = StackGraphLayout.trunkContinuationStart(fromNode: dot, toRootNode: nearRoot, rootRowTop: rootRowTop)
        #expect(start == dot.minY - StackGraphLayout.nodeGap)
    }

    @Test func theTrunksLineNeverLeavesTheRootsRow() {
        let bounds = StackGraphLayout.trunkContinuation(fromNode: dot, toRootNode: root, rootRowTop: 30).boundingRect
        #expect(bounds.minY == 30)
    }

    @Test func anEdgeStopsShortOfBothNodes() {
        let child = CGRect(x: 2, y: 0, width: 12, height: 12)
        let parent = CGRect(x: 2, y: 30, width: 12, height: 12)
        let bounds = StackGraphLayout.edge(fromNode: child, toNode: parent, joinY: 20).boundingRect
        #expect(bounds.minY == child.maxY + StackGraphLayout.nodeGap)
        #expect(bounds.maxY == parent.minY - StackGraphLayout.nodeGap)
        #expect(bounds.midX == child.midX)
    }

    @Test func theRestackSymbolFallsBackToOneThatResolves() {
        #expect(StackGraphLayout.firstAvailableSymbol(["no.such.symbol.plume", "arrow.triangle.2.circlepath"]) == "arrow.triangle.2.circlepath")
        #expect(StackGraphLayout.restackSymbolCandidates.contains(StackGraphLayout.restackSymbol))
        #expect(NSImage(systemSymbolName: StackGraphLayout.restackSymbol, accessibilityDescription: nil) != nil)
    }
}

@MainActor
struct OpenedStackFoldSettingsTests {
    private func scratchDefaults() -> UserDefaults {
        ScratchDefaults.make(suiteName: "OpenedStackFoldSettingsTests-\(UUID().uuidString)")!
    }

    @Test func openedBranchesPersistPerRepository() {
        let defaults = scratchDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.openStackFold(["b", "a"], in: "/r/.git")
        #expect(AppSettings(defaults: defaults).openedStackBranches(in: "/r/.git") == ["a", "b"])
        #expect(AppSettings(defaults: defaults).openedStackBranches(in: "/other/.git").isEmpty)

        settings.closeStackFold(["b", "a"], in: "/r/.git")
        #expect(AppSettings(defaults: defaults).openedStackBranches(in: "/r/.git").isEmpty)
    }

    @Test func theOldestBranchGoesFirstPastTheLimit() {
        let settings = AppSettings(defaults: scratchDefaults())
        let limit = AppSettings.openedStackFoldLimit
        settings.openStackFold((0..<limit - 1).map { "x\($0)" }, in: "/one/.git")
        // Opening again makes x0 the newest, so x1 is now the oldest.
        settings.openStackFold(["x0"], in: "/one/.git")
        settings.openStackFold(["y0", "y1"], in: "/two/.git")
        let one = settings.openedStackBranches(in: "/one/.git")
        #expect(one.count == limit - 2)
        #expect(one.contains("x0"))
        #expect(!one.contains("x1"))
        #expect(settings.openedStackBranches(in: "/two/.git") == ["y0", "y1"])
    }
}

@MainActor
struct StackPullRequestGroupTests {
    private let stackPullRequest = PullRequest(number: 5, state: .open, isDraft: false, url: "https://github.com/o/r/pull/5")

    private func stack() throws -> InfoPaneFacts.StackFacts {
        try #require(InfoPaneFacts.stack(
            snapshot: snapshot(current: "d"),
            pullRequests: ["d": stackPullRequest, "c": stackPullRequest, "b": PullRequest(number: 6, state: .open, isDraft: false, url: "https://github.com/o/r/pull/6")],
            forge: .github
        ))
    }

    private func items(pinned: [Int], mentioned: [Int]) -> [InfoPanePullRequestItem] {
        let branch = InfoPaneFacts.PullRequestFacts(state: .pullRequest(stackPullRequest), checkRollup: CheckRollup.none, forge: .github)
        let linked = pinned.map { InfoPaneFacts.LinkedPullRequestFacts(reference: PullRequestReference(owner: "o", repo: "r", number: $0), role: .pinned) }
            + mentioned.map { InfoPaneFacts.LinkedPullRequestFacts(reference: PullRequestReference(owner: "o", repo: "r", number: $0), role: .mentioned) }
        return InfoPanePullRequestItem.items(branch: branch, linked: linked)
    }

    /// Builds the section the way `ChatTabView` does, from pin references
    /// through `linkedPullRequests`. Pins of another repository's #12 and
    /// #13 sit outside the stack, so they add 2 to its count.
    @Test func pinsBesideAStackShowAndCountThroughTheTabsPath() throws {
        let stack = try stack()
        let branch = InfoPaneFacts.PullRequestFacts(state: .pullRequest(stackPullRequest), checkRollup: CheckRollup.none, forge: .github)
        let pins = [12, 13].map { PullRequestReference(owner: "plume", repo: "greeter", number: $0) }
        let linked = InfoPaneFacts.linkedPullRequests(
            pinned: pins,
            mentioned: [],
            branchPullRequestURL: InfoPaneFacts.editedPullRequestURL(branch, stack: stack),
            detail: { _ in nil }
        )
        let groups = InfoPanePullRequestGroups(InfoPanePullRequestItem.items(branch: branch, linked: linked), stack: stack)
        #expect(groups.pinned.map(\.number) == [12, 13])
        #expect(groups.headerCount == stack.pullRequestURLs.count + 2)
    }

    /// #5 is the current row's pull request, so pinning it adds nothing to
    /// the count.
    @Test func aPinOfTheCurrentRowsPullRequestStaysPinned() throws {
        let stack = try stack()
        let branch = InfoPaneFacts.PullRequestFacts(state: .pullRequest(stackPullRequest), checkRollup: CheckRollup.none, forge: .github)
        let linked = InfoPaneFacts.linkedPullRequests(
            pinned: [PullRequestReference(owner: "o", repo: "r", number: 5)],
            mentioned: [PullRequestReference(owner: "o", repo: "r", number: 5)],
            branchPullRequestURL: InfoPaneFacts.editedPullRequestURL(branch, stack: stack),
            detail: { _ in nil }
        )
        let groups = InfoPanePullRequestGroups(InfoPanePullRequestItem.items(branch: branch, linked: linked), stack: stack)
        #expect(groups.pinned.map(\.number) == [5])
        #expect(groups.pinned.first?.reference != nil)
        #expect(groups.mentioned.isEmpty)
        #expect(groups.headerCount == stack.pullRequestURLs.count)
    }

    @Test func theCurrentRowsChecksComeFromTheStackLookupWithoutABranchItem() throws {
        let checked = PullRequest(
            number: 7,
            state: .open,
            isDraft: false,
            url: "https://github.com/o/r/pull/7",
            checkContexts: [CheckContext(name: "build", status: "PENDING")]
        )
        var stack = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "d"), pullRequests: ["d": checked], forge: .github))
        stack.ignoredChecks = ["build"]
        let current = try #require(stack.rows.first { $0.isCurrent })

        let item = try #require(PullRequestStackGroup.checksItem(under: current, branchItem: nil, stack: stack))
        #expect(item.url == current.url)
        #expect(item.summary?.checkContexts == checked.checkContexts)
        #expect(item.summary?.ignoredChecks == ["build"])

        let branch = try #require(items(pinned: [], mentioned: []).first)
        #expect(PullRequestStackGroup.checksItem(under: current, branchItem: branch, stack: stack)?.number == 7)
    }

    @Test func theCollapsedChipFollowsTheStacksCurrentRow() throws {
        let own = PullRequest(number: 9, state: .open, isDraft: false, url: "https://github.com/o/r/pull/9")
        var facts = InfoPaneFacts(tabID: UUID())
        facts.pullRequest = InfoPaneFacts.PullRequestFacts(state: .pullRequest(own), checkRollup: CheckRollup.none, forge: .github)
        #expect(facts.collapsedPullRequest == facts.pullRequest)

        facts.stack = InfoPaneFacts.stack(snapshot: snapshot(current: "d", pushed: ["a"]), pullRequests: nil, forge: .github)
        #expect(facts.collapsedPullRequest == nil)

        facts.stack = try stack()
        #expect(facts.collapsedPullRequest?.state == .pullRequest(stackPullRequest))
    }

    @Test func theStackTakesEditedsPlaceAndAlwaysGroups() throws {
        let groups = InfoPanePullRequestGroups(items(pinned: [], mentioned: []), stack: try stack())
        #expect(groups.edited.isEmpty)
        #expect(groups.branch?.number == 5)
        #expect(groups.isGrouped)
        #expect(!groups.isEmpty)
    }

    @Test func aMentionTheStackShowsDropsAndAPinStays() throws {
        let groups = InfoPanePullRequestGroups(items(pinned: [6, 7], mentioned: [6, 8]), stack: try stack())
        #expect(groups.pinned.map(\.number) == [6, 7])
        #expect(groups.mentioned.map(\.number) == [8])
    }

    @Test func theHeaderCountsStackAndPinnedPullRequestsOnceAndNoMentions() throws {
        // #5 and #6 from the stack, #7 pinned; the pin of #6 and mention #8 add nothing.
        let groups = InfoPanePullRequestGroups(items(pinned: [6, 7], mentioned: [8]), stack: try stack())
        #expect(groups.headerCount == 3)

        let withoutStack = InfoPanePullRequestGroups(items(pinned: [7], mentioned: [8, 9]))
        #expect(withoutStack.headerCount == 2)
        #expect(InfoPanePullRequestGroups(InfoPanePullRequestItem.items(
            branch: nil,
            linked: [.init(reference: PullRequestReference(owner: "o", repo: "r", number: 8), role: .mentioned)]
        )).headerCount == nil)
    }

    @Test func aGitLabStackBesideAGitHubPinReadsNeutral() {
        #expect(PullRequestsSection.sectionForge(itemForges: [.github], branchForge: nil, stackForge: .gitlab) == nil)
        #expect(PullRequestsSection.sectionForge(itemForges: [], branchForge: nil, stackForge: .gitlab) == .gitlab)
        #expect(PullRequestsSection.sectionForge(itemForges: [.gitlab], branchForge: nil, stackForge: .gitlab) == .gitlab)
    }

    @Test func aStackWithNoPullRequestShowsNoCountButIsNotEmpty() throws {
        let bare = try #require(InfoPaneFacts.stack(snapshot: snapshot(current: "d"), pullRequests: nil, forge: .github))
        let groups = InfoPanePullRequestGroups([], stack: bare)
        #expect(groups.headerCount == nil)
        #expect(!groups.isEmpty)
        #expect(InfoPanePullRequestGroups([]).isEmpty)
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
        let store = StackStore(load: { _, _ in Self.load }, client: { _, _ in client }, pollScheduler: ManualTimeoutScheduler())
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
        let store = StackStore(load: { [load] _, _ in load }, client: { _, _ in client }, pollScheduler: ManualTimeoutScheduler())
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
        let store = StackStore(load: { _, _ in loads.next() }, client: { _, _ in client }, pollScheduler: ManualTimeoutScheduler())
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

    @Test func aStackAwaitsItsPullRequestsUntilTheLookupAnswers() async {
        let store = StackStore(load: { _, _ in Self.load }, client: { _, _ in StallingForgeClient() }, pollScheduler: ManualTimeoutScheduler())
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        for _ in 0..<1000 where store.snapshot(for: "/repo") == nil { await Task.yield() }
        #expect(store.awaitsStackPullRequests(for: "/repo"))
        store.reset()

        let answered = StackStore(load: { _, _ in Self.load }, client: { _, _ in nil }, pollScheduler: ManualTimeoutScheduler())
        answered.configuration = { ProjectsConfiguration() }
        answered.watch("/repo", fetchesPullRequests: true)
        await answered.settle()
        #expect(!answered.awaitsStackPullRequests(for: "/repo"))
        answered.reset()
    }

    @Test func oneOrNoPushedBranchDecidesWhetherAStackAwaits() async {
        for (pushed, branches, awaits) in [(["d"], nil, true), ([], nil, false), (["d"], ["d"], false)] as [(Set<String>, Set<String>?, Bool)] {
            var load = Self.load
            load.snapshot?.pushed = pushed
            if let branches { load.snapshot?.branches = Self.load.snapshot?.branches.filter { branches.contains($0.key) } ?? [:] }
            let store = StackStore(load: { [load] _, _ in load }, client: { _, _ in StallingForgeClient() }, pollScheduler: ManualTimeoutScheduler())
            store.configuration = { ProjectsConfiguration() }
            store.watch("/repo", fetchesPullRequests: true)
            for _ in 0..<1000 where store.snapshot(for: "/repo") == nil { await Task.yield() }
            #expect(store.awaitsStackPullRequests(for: "/repo") == awaits)
            store.reset()
        }
    }

    @Test func withNothingPushedTheForgeIsNeverAsked() async {
        var load = Self.load
        load.snapshot?.pushed = []
        let client = FakeStackForgeClient(server: FakeStackForgeServer(scenario: .mixed))
        let store = StackStore(load: { [load] _, _ in load }, client: { _, _ in client }, pollScheduler: ManualTimeoutScheduler())
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()

        #expect(await client.server.settled.isEmpty)
        #expect(store.pullRequests(for: "/repo") == [:])
        store.reset()
    }

    @Test func withPullRequestStatusOffTheForgeIsNeverAsked() async {
        let client = FakeStackForgeClient(server: FakeStackForgeServer(scenario: .mixed))
        let store = StackStore(load: { _, _ in Self.load }, client: { _, _ in client }, pollScheduler: ManualTimeoutScheduler())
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
        let store = StackStore(load: { _, _ in Self.load }, client: { _, _ in client }, pollScheduler: ManualTimeoutScheduler())
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()

        #expect(store.snapshot(for: "/repo") != nil)
        #expect(store.pullRequests(for: "/repo") == nil)
        store.reset()
    }

    @Test func aFailedLookupIsFlaggedKeepsItsAnswerAndOnlyAPollRetries() async throws {
        let client = SwitchableForgeClient()
        let store = StackStore(load: { _, _ in Self.load }, client: { _, _ in client }, pollScheduler: ManualTimeoutScheduler())
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()
        let answer = try #require(store.pullRequests(for: "/repo"))

        await client.setFails(true)
        store.pollForges()
        await store.settle()
        #expect(store.pullRequestLookupFailed(for: "/repo"))
        #expect(store.pullRequests(for: "/repo") == answer)
        let callsWhenFailing = await client.calls

        for _ in 0..<3 {
            store.gitStateDidChange(for: "/repo")
            await store.settle()
        }
        #expect(await client.calls == callsWhenFailing)

        await client.setFails(false)
        store.pollStacks()
        await store.settle()
        #expect(await client.calls == callsWhenFailing + 1)
        #expect(store.pullRequestLookupFailed(for: "/repo") == false)
        store.reset()
    }

    private static let worktrees = (0..<15).map { "/repo-\($0)" }

    /// A store whose every directory is a worktree of one clone, on the same stack.
    private func worktreeStore(client: SwitchableForgeClient, now: @escaping () -> Date = Date.init) -> StackStore {
        var load = Self.load
        load.commonDirectory = "/repo/.git"
        let store = StackStore(
            load: { [load] _, _ in load }, client: { _, _ in client }, pollScheduler: ManualTimeoutScheduler(), now: now
        )
        store.configuration = { ProjectsConfiguration() }
        return store
    }

    @Test func worktreesOfOneCloneShareEachPollsLookup() async {
        let client = SwitchableForgeClient()
        let store = worktreeStore(client: client)
        for directory in Self.worktrees { store.watch(directory, fetchesPullRequests: true) }
        await store.settle()
        #expect(await client.calls == 1)
        #expect(Self.worktrees.allSatisfy { store.pullRequests(for: $0)?.isEmpty == false })

        store.pollForges()
        await store.settle()
        #expect(await client.calls == 2)

        await client.setFails(true)
        store.pollForges()
        await store.settle()
        #expect(await client.calls == 3)
        #expect(Self.worktrees.allSatisfy(store.pullRequestLookupFailed(for:)))

        await client.setFails(false)
        store.pollStacks()
        await store.settle()
        #expect(await client.calls == 4)
        #expect(!Self.worktrees.contains(where: store.pullRequestLookupFailed(for:)))
        store.reset()
    }

    @Test func aNewWatchReusesAnAnswerUntilThePollInterval() async {
        let client = SwitchableForgeClient()
        var date = Date(timeIntervalSinceReferenceDate: 0)
        let store = worktreeStore(client: client, now: { date })
        store.watch("/repo-0", fetchesPullRequests: true)
        await store.settle()
        store.release("/repo-0")

        date += StackStore.forgePollInterval - 1
        store.watch("/repo-0", fetchesPullRequests: true)
        store.watch("/repo-1", fetchesPullRequests: true)
        await store.settle()
        #expect(await client.calls == 1)
        #expect(store.pullRequests(for: "/repo-1")?.isEmpty == false)
        store.release("/repo-0")
        store.release("/repo-1")

        date += 1
        store.watch("/repo-0", fetchesPullRequests: true)
        await store.settle()
        #expect(await client.calls == 2)
        store.reset()
    }

    @Test func twoClonesOfOneOriginAreLookedUpApart() async {
        let client = SwitchableForgeClient()
        let store = StackStore(
            load: { directory, _ in
                var load = Self.load
                load.commonDirectory = "\(directory)/.git"
                return load
            },
            client: { _, _ in client },
            pollScheduler: ManualTimeoutScheduler()
        )
        store.configuration = { ProjectsConfiguration() }
        store.watch("/one", fetchesPullRequests: true)
        store.watch("/two", fetchesPullRequests: true)
        await store.settle()
        #expect(await client.calls == 2)
        store.reset()
    }

    @Test func aFolderThatBecomesARepositoryIsReadOnItsFirstGitState() async {
        let loads = LoadSequence([StackLoad(), Self.load])
        let store = StackStore(load: { _, _ in loads.next() }, client: { _, _ in nil }, pollScheduler: ManualTimeoutScheduler())
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: false)
        await store.settle()
        #expect(store.snapshot(for: "/repo") == nil)

        store.gitStateAppeared(for: "/repo")
        await store.settle()
        #expect(store.snapshot(for: "/repo") == Self.load.snapshot)
        store.reset()
    }

    @Test func aMissingStateDirectoryIsResolvedAgainOnAGitStateChange() async {
        let gone = StackLoad(stateDirectory: "/nonexistent-\(UUID().uuidString)/.git/stack", forge: .github)
        let loads = LoadSequence([gone, Self.load])
        let store = StackStore(load: { _, _ in loads.next() }, client: { _, _ in nil }, pollScheduler: ManualTimeoutScheduler())
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: false)
        await store.settle()

        store.pollStacks()
        await store.settle()
        #expect(store.snapshot(for: "/repo") == nil)

        store.gitStateDidChange(for: "/repo")
        await store.settle()
        #expect(store.snapshot(for: "/repo") == Self.load.snapshot)
        store.reset()
    }

    @Test func aNewOriginForgetsTheLastOnesFailureAndLooksUpAtOnce() async {
        var other = Self.load
        other.originURL = "git@github.com:o/other.git"
        let loads = LoadSequence([Self.load, other])
        let client = SwitchableForgeClient()
        await client.setFails(true)
        let store = StackStore(load: { _, _ in loads.next() }, client: { _, _ in client }, pollScheduler: ManualTimeoutScheduler())
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()
        #expect(store.pullRequestLookupFailed(for: "/repo"))
        let calls = await client.calls

        await client.setFails(false)
        store.gitStateDidChange(for: "/repo")
        await store.settle()
        #expect(await client.calls == calls + 1)
        #expect(store.pullRequestLookupFailed(for: "/repo") == false)
        #expect(store.lookupIdentity(for: "/repo") == ForgeIdentity(originURL: other.originURL, forge: .github))
        store.reset()
    }

    @Test func aNewOriginDropsTheLastRepositorysPullRequests() async {
        var other = Self.load
        other.originURL = "https://example.com/o/other.git"
        other.forge = .none
        let loads = LoadSequence([Self.load, other])
        let client = FakeStackForgeClient(server: FakeStackForgeServer(scenario: .mixed))
        let store = StackStore(load: { _, _ in loads.next() }, client: { forge, _ in forge == .none ? nil : client }, pollScheduler: ManualTimeoutScheduler())
        store.configuration = { ProjectsConfiguration() }
        store.watch("/repo", fetchesPullRequests: true)
        await store.settle()
        #expect(store.pullRequests(for: "/repo")?.isEmpty == false)

        store.gitStateDidChange(for: "/repo")
        await store.settle()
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

/// Answers every branch with an open pull request until told to fail.
private actor SwitchableForgeClient: ForgeClient {
    struct Down: Error {}
    private(set) var calls = 0
    private var fails = false

    func setFails(_ fails: Bool) {
        self.fails = fails
    }

    func fetchPullRequests(forBranches branches: [String], in repository: String) async throws -> [String: PullRequest?] {
        calls += 1
        if fails { throw Down() }
        return Dictionary(uniqueKeysWithValues: branches.map { ($0, FakeStackForgeServer.pullRequest(number: 101, assignment: .open)) })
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

nonisolated private struct StallingForgeClient: ForgeClient {
    func fetchPullRequests(forBranches branches: [String], in repository: String) async throws -> [String: PullRequest?] {
        try await Task.sleep(for: .seconds(3600))
        return [:]
    }
}
