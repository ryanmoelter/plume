import Foundation
import Testing
@testable import Plume

/// `ProcessWorktreeGit` and `WorktreeContext.detect` against real scratch
/// repositories, in both layouts.
struct WTGitIntegrationTests {
    private func detect(from directory: String, settings: ProjectsConfiguration = ProjectsConfiguration()) throws -> WorktreeContext {
        try WorktreeContext.detect(
            git: ProcessWorktreeGit(workingDirectory: directory),
            settingsSource: StaticSettingsSource(configuration: settings),
            console: BufferConsole(), environment: [:]
        )
    }

    @Test func detectFindsTheStandardLayout() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try makeScratchRepository(in: tmp)
        let ctx = try detect(from: repo)
        #expect(ctx.layout == .standard)
        #expect(ctx.root == repo)
        #expect(ctx.mainName == "repo")
        #expect(ctx.newWorktreesDirectory == "\(repo)/.plume/worktrees")
        #expect(ctx.currentWorktree()?.path == repo)
    }

    @Test func detectFromALinkedWorktreeFindsTheMainWorktree() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try makeScratchRepository(in: tmp)
        let linked = "\(repo)/.plume/worktrees/a"
        try runGit(["worktree", "add", "-q", "-b", "ryanm/a", linked], in: repo)
        let ctx = try detect(from: linked)
        #expect(ctx.root == repo)
        #expect(ctx.currentWorktree()?.name == "a")
        #expect(ctx.currentWorktree()?.path == linked)
        #expect(ctx.listWorktreeNames() == ["repo", "a"])
    }

    @Test func listMarksWorktreesThatChangeTheSameFile() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try makeScratchRepository(in: tmp)
        for name in ["a", "b", "c"] {
            try runGit(["worktree", "add", "-q", "-b", "ryanm/\(name)", "\(repo)/.plume/worktrees/\(name)"], in: repo)
        }
        for (name, file) in [("a", "README"), ("b", "README"), ("c", "other")] {
            let dir = "\(repo)/.plume/worktrees/\(name)"
            try "\(name)\n".write(toFile: "\(dir)/\(file)", atomically: true, encoding: .utf8)
            try runGit(["add", file], in: dir)
            try runGit(["commit", "-q", "-m", name], in: dir)
        }
        let rows = WT.buildRows(try detect(from: repo))
        #expect(rows.map(\.overlaps.count) == [0, 1, 1, 0])
        #expect(rows[1].overlaps.first?.name == "b")
        #expect(rows[1].overlaps.first?.files == ["README"])
    }

    /// The app reads the origin to decide what a task owns.
    @Test(arguments: [false, true])
    func aCreatedWorktreeRecordsItsOriginAndKeepsItThroughAMove(relativePaths: Bool) throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try makeScratchRepository(in: tmp)
        try runGit(["config", "worktree.useRelativePaths", "\(relativePaths)"], in: repo)
        try runGit(["branch", "existing"], in: repo)
        let git = ProcessWorktreeGit(workingDirectory: repo)

        #expect(try git.worktreeAdd(path: "\(tmp)/new", branch: "new", new: true, baseRef: nil, fatal: true))
        #expect(try git.worktreeAdd(path: "\(tmp)/old", branch: "existing", new: false, baseRef: nil, fatal: false))
        try runGit(["worktree", "add", "-q", "-b", "other", "\(tmp)/other"], in: repo)

        #expect(WorktreeOrigin.read(at: "\(tmp)/new") == WorktreeOrigin(createdBranch: "new"))
        #expect(WorktreeOrigin.read(at: "\(tmp)/old") == WorktreeOrigin(createdBranch: nil))
        #expect(WorktreeOrigin.read(at: "\(tmp)/other") == nil)
        #expect(WorktreeOrigin.read(at: repo) == nil)
        #expect(try git.isClean("\(tmp)/new"))

        try git.worktreeMove(from: "\(tmp)/new", to: "\(tmp)/moved")
        #expect(WorktreeOrigin.read(at: "\(tmp)/moved") == WorktreeOrigin(createdBranch: "new"))
        try git.worktreeRemove(path: "\(tmp)/moved", force: false)
        #expect(!FileManager.default.fileExists(atPath: "\(repo)/.git/worktrees/new"))
    }

    @Test func detectFindsTheBareLayout() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let source = try makeScratchRepository(in: tmp, name: "source")
        let project = "\(tmp)/proj"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try runGit(["clone", "-q", "--bare", source, "\(project)/.bare"], in: tmp)
        try runGit(["worktree", "add", "-q", "\(project)/main", "main"], in: "\(project)/.bare")
        let ctx = try detect(from: "\(project)/main")
        #expect(ctx.layout == .bare)
        #expect(ctx.root == project)
        #expect(ctx.repoDir == "\(project)/.bare")
        #expect(ctx.mainName == "")
        #expect(ctx.newWorktreesDirectory == project)
        #expect(ctx.listWorktreeNames() == ["main"])
    }

    @Test(arguments: ["", "/.bare"])
    func detectFromTheBareLayoutsRootFolderFindsTheLayout(_ suffix: String) throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let source = try makeScratchRepository(in: tmp, name: "source")
        let project = "\(tmp)/proj"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try runGit(["clone", "-q", "--bare", source, "\(project)/.bare"], in: tmp)
        try runGit(["worktree", "add", "-q", "\(project)/main", "main"], in: "\(project)/.bare")
        let ctx = try detect(from: project + suffix)
        #expect(ctx.layout == .bare)
        #expect(ctx.root == project)
        #expect(ctx.repoDir == "\(project)/.bare")
        #expect(ctx.currentWorktree() == nil)

        try WT.list(ctx, [])
        #expect((ctx.console as? BufferConsole)?.stdout.contains("main") == true)
    }

    /// A bare repository under another name is its own root, whether its
    /// worktrees are its siblings or live elsewhere, and from the worktree or
    /// the repository itself.
    @Test(arguments: [("proj/repo.git", "proj/main"), ("repos/C.git", "elsewhere/main")])
    func detectFindsABareRepositoryUnderAnyName(repository: String, worktree: String) throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let source = try makeScratchRepository(in: tmp, name: "source")
        let bare = "\(tmp)/\(repository)"
        try FileManager.default.createDirectory(
            atPath: (bare as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try runGit(["clone", "-q", "--bare", source, bare], in: tmp)
        try runGit(["worktree", "add", "-q", "\(tmp)/\(worktree)", "main"], in: bare)

        for directory in ["\(tmp)/\(worktree)", bare] {
            let ctx = try detect(from: directory)
            #expect(ctx.layout == .bare)
            #expect(ctx.root == bare)
            #expect(ctx.repoDir == bare)
            #expect(ctx.mainName == "")
            #expect(ctx.newWorktreesDirectory == (bare as NSString).deletingLastPathComponent)
            #expect(ctx.listWorktreeNames() == ["main"])
            #expect(ctx.protected.isEmpty)
        }
    }

    /// A submodule's common dir is `<super>/.git/modules/<name>`, whose
    /// parent is no checkout.
    @Test func detectInASubmoduleFindsItsCheckout() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let source = try makeScratchRepository(in: tmp, name: "source")
        let superproject = try makeScratchRepository(in: tmp, name: "super")
        try runGit(["-c", "protocol.file.allow=always", "submodule", "add", "-q", source, "sub"], in: superproject)
        let submodule = "\(superproject)/sub"
        let linked = "\(tmp)/sub-linked"
        try runGit(["worktree", "add", "-q", "-b", "x", linked], in: submodule)

        #expect(try detect(from: submodule).root == submodule)
        #expect(try detect(from: linked).root == submodule)
        #expect(ProjectRoot.containing(linked) == submodule)
    }

    @Test func detectWithASeparateGitDirFindsTheCheckout() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let work = "\(tmp)/work"
        try runGit(["init", "-q", "-b", "main", "--separate-git-dir", "\(tmp)/store.git", work], in: tmp)

        let ctx = try detect(from: work)
        #expect(ctx.layout == .standard)
        #expect(ctx.root == work)
        #expect(ctx.mainName == "work")
        #expect(ProjectRoot.containing(work) == work)
    }

    @Test func detectReadsTheProjectsIgnoredChecks() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try makeScratchRepository(in: tmp)
        let ctx = try WorktreeContext.detect(
            git: ProcessWorktreeGit(workingDirectory: repo),
            settingsSource: StaticSettingsSource(
                configuration: ProjectsConfiguration(repositories: [repo: ProjectSettings(ignoredPendingChecks: ["project-check"])])
            ),
            console: BufferConsole(), environment: [:]
        )
        #expect(ctx.ui.ignoredPendingChecks == ["project-check"])
    }

    @Test func processEntriesIncludeDetachedWorktrees() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try makeScratchRepository(in: tmp)
        let detached = "\(repo)/.plume/worktrees/det"
        try runGit(["worktree", "add", "-q", "--detach", detached], in: repo)
        #expect(ProcessWorktreeGit(workingDirectory: repo).worktreeEntries() == [
            WorktreeEntry(path: repo, branch: "main"),
            WorktreeEntry(path: detached, branch: nil),
        ])
    }

    @Test func cobCreatesASelfIgnoredWorktree() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try makeScratchRepository(in: tmp)
        let settings = ProjectsConfiguration(repositories: [repo: ProjectSettings(branchPrefix: "ryanm/")])
        let ctx = try detect(from: repo, settings: settings)
        try WT.checkout(ctx, ["x", "--no-tab"], create: true)

        let worktree = "\(repo)/.plume/worktrees/x"
        #expect(try runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: worktree) == "ryanm/x")
        #expect((try? String(contentsOfFile: "\(repo)/.plume/.gitignore", encoding: .utf8)) == "*\n")
        #expect(try runGit(["status", "--porcelain"], in: repo) == "")
        #expect((ctx.console as? BufferConsole)?.stdout.contains("(cd ") == false)
    }

    /// Another process can push to the shared stash list between a push and
    /// its restore, so the restore must find its own entry rather than take
    /// the top one.
    @Test func aStashRestoresItsOwnEntryAfterAnotherIsPushed() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try makeScratchRepository(in: tmp)
        let git = ProcessWorktreeGit(workingDirectory: repo)
        try "mine\n".write(toFile: "\(repo)/README", atomically: true, encoding: .utf8)
        let sha = try git.stashPush(repo, message: "mine")
        try "other\n".write(toFile: "\(repo)/other.txt", atomically: true, encoding: .utf8)
        try runGit(["stash", "push", "-q", "--include-untracked", "-m", "other"], in: repo)

        #expect(git.stashRestoreOK(repo, sha: sha, silent: true))

        #expect(try String(contentsOfFile: "\(repo)/README", encoding: .utf8) == "mine\n")
        #expect(!FileManager.default.fileExists(atPath: "\(repo)/other.txt"))
        #expect(try runGit(["stash", "list", "--format=%gs"], in: repo) == "On main: other")
    }

    @Test func backgroundMovesChangesAndLeavesOtherStashesAlone() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try makeScratchRepository(in: tmp)
        try "unrelated\n".write(toFile: "\(repo)/unrelated.txt", atomically: true, encoding: .utf8)
        try runGit(["stash", "push", "-q", "--include-untracked", "-m", "unrelated"], in: repo)
        try runGit(["checkout", "-q", "-b", "ryanm/feat"], in: repo)
        try "work\n".write(toFile: "\(repo)/README", atomically: true, encoding: .utf8)
        let settings = ProjectsConfiguration(repositories: [repo: ProjectSettings(branchPrefix: "ryanm/")])
        let ctx = try detect(from: repo, settings: settings)

        try WT.background(ctx, ["--no-tab"])

        let moved = "\(repo)/.plume/worktrees/feat"
        #expect(try String(contentsOfFile: "\(moved)/README", encoding: .utf8) == "work\n")
        #expect(try runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: repo) == "main")
        #expect(try runGit(["stash", "list", "--format=%gs"], in: repo) == "On main: unrelated")
    }

    // MARK: a branch and a tag with one name

    private func repositoryWithTagAndBranch(in tmp: String) throws -> String {
        let repo = try makeScratchRepository(in: tmp)
        try runGit(["tag", "v2"], in: repo)
        try runGit(["switch", "-q", "-c", "v2"], in: repo)
        try "more\n".write(toFile: "\(repo)/more.txt", atomically: true, encoding: .utf8)
        try runGit(["add", "more.txt"], in: repo)
        try runGit(["commit", "-q", "-m", "Unpushed"], in: repo)
        try runGit(["switch", "-q", "main"], in: repo)
        return repo
    }

    @Test func localBranchesKeepsABranchNamedLikeATag() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try repositoryWithTagAndBranch(in: tmp)
        #expect(ProcessWorktreeGit(workingDirectory: repo).localBranches().sorted() == ["main", "v2"])
    }

    @Test func aBranchNamedLikeATagIsNotMergedWhenOnlyTheTagIs() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try repositoryWithTagAndBranch(in: tmp)
        let git = ProcessWorktreeGit(workingDirectory: repo)
        let mainHead = try runGit(["rev-parse", "main"], in: repo)
        #expect(!WT.isMergedLocally(git, branch: "v2", baseRef: GitRef.origin("main")))
        #expect(!WT.isWithinPRHead(git, branch: "v2", headOid: mainHead))
    }

    @Test func branchOfNamesABranchSharingATagsName() throws {
        let tmp = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let repo = try repositoryWithTagAndBranch(in: tmp)
        try runGit(["switch", "-q", "v2"], in: repo)
        #expect(try ProcessWorktreeGit(workingDirectory: repo).branchOf(repo) == "v2")
    }
}
