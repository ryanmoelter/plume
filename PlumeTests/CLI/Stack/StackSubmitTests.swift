import Foundation
import Testing
@testable import Plume

/// `stack submit` against real repositories with only the forge faked: every
/// branch below the current one is pushed, bottom first, then gets a PR based
/// on its parent or has its open one retargeted.
///
/// main ← b1 ← b2 ← b3, with b2 checked out.
struct StackSubmitTests {
    private let repo: StackScratchRepo
    private let console = BufferConsole()

    init() throws {
        repo = try StackScratchRepo()
        try repo.pushTrunk()
        var state: StackBranches = [:]
        var parent = "main"
        for branch in ["b1", "b2", "b3"] {
            let base = try repo.rev(parent)
            try repo.git("switch", "-qc", branch)
            try repo.commit("\(branch)-one")
            try repo.commit("\(branch)-two")
            state[branch] = entry(parent, base)
            parent = branch
        }
        try repo.git("switch", "-q", "b2")
        try repo.writeState(state)
    }

    private func submit(_ forge: RecordingStackForge, _ arguments: [String] = []) throws {
        try Stack.submit(repo.context(forge: forge, console: console), arguments)
    }

    private func pushedBranches() throws -> [String] {
        try repo.git("branch", "--sort=refname", "--format=%(refname:short)", in: repo.origin).components(separatedBy: "\n")
    }

    private func isPushed(_ branch: String) throws -> Bool {
        try repo.git("rev-parse", "refs/heads/\(branch)", in: repo.origin) == repo.rev(branch)
    }

    @Test func newBranchesArePushedAndGetDraftsBasedOnTheirParents() throws {
        let forge = RecordingStackForge()
        try submit(forge)
        #expect(try pushedBranches() == ["b1", "b2", "main"])
        #expect(try isPushed("b1"))
        #expect(try isPushed("b2"))
        #expect(forge.created.map(\.head) == ["b1", "b2"])
        #expect(forge.created.map(\.base) == ["main", "b1"])
        #expect(forge.created.map(\.title) == ["b1-one", "b2-one"])
        #expect(forge.created.map(\.draft) == [true, true])
        #expect(forge.edits.isEmpty)
    }

    @Test func readyCreatesPRsThatAreNotDrafts() throws {
        let forge = RecordingStackForge()
        try submit(forge, ["--ready"])
        #expect(forge.created.map(\.draft) == [false, false])
    }

    @Test func allSubmitsTheWholeStackBottomFirst() throws {
        let forge = RecordingStackForge()
        try submit(forge, ["--all"])
        #expect(forge.created.map(\.head) == ["b1", "b2", "b3"])
        #expect(try isPushed("b3"))
    }

    @Test func anOpenPRIsRetargetedOnlyWhenItsBaseIsWrong() throws {
        let forge = RecordingStackForge(["b1": stackPR(1, base: "main"), "b2": stackPR(2, base: "main")])
        try submit(forge)
        #expect(forge.edits.map(\.number) == [2])
        #expect(forge.edits.map(\.base) == ["b1"])
        #expect(forge.created.isEmpty)
    }

    @Test func aMergedPRIsLeftAloneWithAWarning() throws {
        let forge = RecordingStackForge(["b1": stackPR(1, state: .merged), "b2": stackPR(2, base: "b1")])
        try submit(forge)
        #expect(forge.created.isEmpty)
        #expect(forge.edits.isEmpty)
        #expect(console.stderr.contains("'b1' PR #1 is already merged — run `stack sync`"))
    }

    @Test func aClosedPRIsReplacedByANewOne() throws {
        let forge = RecordingStackForge(["b1": stackPR(1), "b2": stackPR(2, state: .closed, base: "b1")])
        try submit(forge)
        #expect(forge.created.map(\.head) == ["b2"])
    }

    @Test func aDryRunPushesAndChangesNothing() throws {
        let forge = RecordingStackForge(["b1": stackPR(1, base: "elsewhere")])
        try submit(forge, ["--dry-run"])
        #expect(try pushedBranches() == ["main"])
        #expect(forge.created.isEmpty)
        #expect(forge.edits.isEmpty)
        #expect(console.stdout.contains("would push b1"))
        #expect(console.stdout.contains("would retarget PR #1 (b1) base → main"))
        #expect(console.stdout.contains("would create draft PR for b2 (base b1): b2-one"))
    }

    @Test func aFailedCreateIsReportedAndFailsAfterTheRest() throws {
        let forge = RecordingStackForge()
        forge.uncreatableHeads = ["b1"]
        let failure = cliFailure { try submit(forge) }
        #expect(failure?.code == 1)
        #expect(forge.created.map(\.head) == ["b2"])
        #expect(console.stderr.contains("failed to create PR for 'b1': no such head"))
    }

    /// Someone else pushed to the branch, which `--force-with-lease` must not replace.
    @Test func aPushThatWouldDropRemoteCommitsFailsAndKeepsThem() throws {
        let remoteTip = try repo.rev("b3")
        try repo.git("push", "-q", repo.origin, "b3:refs/heads/b1")
        let forge = RecordingStackForge(["b1": stackPR(1), "b2": stackPR(2, base: "b1")])
        let failure = cliFailure { try submit(forge) }
        #expect(failure?.code == 1)
        #expect(console.stderr.contains("push failed for 'b1'"))
        #expect(try repo.git("rev-parse", "refs/heads/b1", in: repo.origin) == remoteTip)
        #expect(try isPushed("b2"))
    }

    @Test func anUnknownArgumentSubmitsNothing() throws {
        let forge = RecordingStackForge()
        #expect(cliFailure { try submit(forge, ["--force"]) }?.message == "unknown argument: --force")
        #expect(try pushedBranches() == ["main"])
    }
}
