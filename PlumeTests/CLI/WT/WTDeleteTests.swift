import Foundation
import Testing
@testable import Plume

/// `wt delete` refuses a protected worktree always and a dirty one unless
/// forced, and never deletes the branch.
struct WTDeleteTests {
    private let path = "/repo/.plume/worktrees/feature"

    private func context(dirty: Bool = false) -> FakeWTContext {
        let ctx = FakeWTContext(
            worktrees: [wtRow("repo", "main", "0"), wtRow("feature", "ryanm/feature", "1")],
            branches: ["main", "ryanm/feature"],
            branchByPath: ["/repo": "main", "/repo/.plume/worktrees/feature": "ryanm/feature"]
        )
        ctx.protected = ["repo"]
        if dirty { ctx.fakeGit.dirtyPaths = [path, "/repo"] }
        return ctx
    }

    @Test(arguments: [[], ["-f"]])
    func aNameIsRequired(arguments: [String]) {
        let ctx = context()
        #expect(cliFailure { try WT.delete(ctx, arguments) }?.message == "worktree name required")
        #expect(ctx.fakeGit.removed.isEmpty)
    }

    @Test(arguments: [["repo"], ["repo", "-f"], ["--force", "repo"]])
    func aProtectedWorktreeIsNeverDeleted(arguments: [String]) {
        let ctx = context()
        #expect(cliFailure { try WT.delete(ctx, arguments) }?.message == "refusing to delete protected worktree: repo")
        #expect(ctx.fakeGit.removed.isEmpty)
    }

    @Test func uncommittedChangesAreKept() {
        let ctx = context(dirty: true)
        #expect(cliFailure { try WT.delete(ctx, ["feature"]) }?.message == "feature has uncommitted changes (use -f to force)")
        #expect(ctx.fakeGit.removed.isEmpty)
    }

    @Test(arguments: ["-f", "--force"])
    func forceDeletesUncommittedChanges(flag: String) throws {
        let ctx = context(dirty: true)
        try WT.delete(ctx, ["feature", flag])
        #expect(ctx.fakeGit.forceRemoved == [path])
    }

    /// Unforced, so git still refuses changes made after the check.
    @Test func aCleanWorktreeIsRemovedUnforcedAndItsBranchStays() throws {
        let ctx = context()
        try WT.delete(ctx, ["feature"])
        #expect(ctx.fakeGit.removed == [path])
        #expect(ctx.fakeGit.forceRemoved.isEmpty)
        #expect(ctx.fakeGit.branches == ["main", "ryanm/feature"])
        #expect(ctx.buffer.stdout.contains("deleted worktree feature (branch ryanm/feature left intact)"))
    }
}
