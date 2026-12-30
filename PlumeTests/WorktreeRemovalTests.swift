import Foundation
import SwiftData
import Testing

@testable import Plume

/// Deleting or archiving a task removes its worktrees first. The task goes
/// only once git has removed every one, and a worktree git refuses stops the
/// rest, stays on disk and stays owned by the task.
@MainActor
@Suite(.hangGuard)
final class WorktreeRemovalTests {
    private let context: ModelContext
    private let task: WorkTask
    private let directory: String
    private let repo: String
    private var errors: [String] = []
    private var finishes = 0

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        task = TaskStore.createTask(in: context, siblings: [])
        directory = try makeScratchDirectory()
        repo = try makeScratchRepository(in: directory)
    }

    isolated deinit {
        try? FileManager.default.removeItem(atPath: directory)
    }

    private func ownedWorktree(_ name: String) throws -> WorktreeRemovalTarget {
        let path = "\(directory)/worktrees/\(name)"
        try runGit(["worktree", "add", "-q", "-b", name, path], in: repo)
        let owned = OwnedWorktree(path: path, repoPath: repo, branch: name)
        task.ownedWorktrees.append(owned)
        return WorktreeRemovalTarget(repository: repo, path: owned.path, branch: name)
    }

    private func remove(_ targets: [WorktreeRemovalTarget], deleteBranch: Bool = true) async {
        await TaskStore.removeWorktreesThenFinish(
            targets, of: task, deleteBranch: deleteBranch, in: context,
            onError: { self.errors.append($0.localizedDescription) }, finish: { self.finishes += 1 }
        )?.value
    }

    private func exists(_ target: WorktreeRemovalTarget) -> Bool {
        FileManager.default.fileExists(atPath: target.path)
    }

    private var branches: [String] {
        get throws {
            try runGit(["branch", "--sort=refname", "--format=%(refname:short)"], in: repo).components(separatedBy: "\n")
        }
    }

    @Test func aTaskWithNoWorktreesFinishesAtOnce() {
        let removal = TaskStore.removeWorktreesThenFinish(
            [], of: task, deleteBranch: true, in: context,
            onError: { self.errors.append($0.localizedDescription) }, finish: { self.finishes += 1 }
        )
        #expect(removal == nil)
        #expect(finishes == 1)
        #expect(errors.isEmpty)
    }

    @Test func aKeptBranchSaysWhatHappenedToTheTask() {
        let error = WorkspaceProvisioner.BranchDeletionError(branch: "fix-login", reason: "git says no")
        let failure = WorktreeRemovalPrompt.Failure(error, verb: .archive)
        #expect(failure.title == "Could Not Remove Branch")
        #expect(failure.message == """
            Plume removed the worktree, but couldn’t remove its branch “fix-login”, so the task wasn’t archived. \
            Archive the task again to finish. The branch stays until you remove it yourself.

            git says no
            """)
    }

    @Test func everyWorktreeGoesBeforeTheTaskFinishes() async throws {
        let targets = [try ownedWorktree("one"), try ownedWorktree("two")]
        await remove(targets)
        #expect(finishes == 1)
        #expect(errors.isEmpty)
        #expect(!targets.contains(where: exists))
        #expect(task.ownedWorktrees.isEmpty)
        #expect(try branches == ["main"])
    }

    @Test func keepingTheBranchRemovesOnlyTheFolder() async throws {
        let target = try ownedWorktree("one")
        await remove([target], deleteBranch: false)
        #expect(!exists(target))
        #expect(try branches == ["main", "one"])
        #expect(finishes == 1)
    }

    @Test func aWorktreeGitRefusesStopsTheRestAndKeepsTheTask() async throws {
        let first = try ownedWorktree("one")
        let locked = try ownedWorktree("two")
        let last = try ownedWorktree("three")
        try runGit(["worktree", "lock", locked.path], in: repo)

        await remove([first, locked, last])

        #expect(finishes == 0)
        #expect(errors.count == 1)
        #expect(!exists(first))
        #expect(exists(locked))
        #expect(exists(last))
        #expect(task.ownedWorktrees.map(\.path) == [locked.path, last.path])
        #expect(try branches == ["main", "three", "two"])
    }

    @Test func aBranchGitKeepsLeavesNoOwnedEntryForItsRemovedWorktree() async throws {
        let target = try ownedWorktree("one")
        try runGit(["worktree", "add", "-q", "--force", "\(directory)/elsewhere", "one"], in: repo)

        await remove([target])

        #expect(!exists(target))
        #expect(task.ownedWorktrees.isEmpty)
        #expect(errors.count == 1)
        #expect(finishes == 0)
        #expect(try branches == ["main", "one"])
    }

    @Test func aWorktreeNotBeingRemovedStaysOwned() async throws {
        let kept = try ownedWorktree("kept")
        let removed = try ownedWorktree("removed")
        await remove([removed])
        #expect(exists(kept))
        #expect(task.ownedWorktrees.map(\.path) == [kept.path])
    }
}
