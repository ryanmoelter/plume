import Darwin
import Foundation
import Testing
@testable import Plume

/// Bare repositories in three layouts. A is `.bare` plus a `.git` file, and
/// its project root is the folder holding it. B is `repo.git` with sibling
/// worktrees, and C is a bare repository whose worktree lives elsewhere.
/// Both are their own project root. No layout has a main worktree, and new
/// worktrees go beside the repository.
struct BareRepositoryTests {
    private struct Layout {
        let root: String
        let repository: String
        let worktree: String
    }

    private func makeScratch() throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appending(path: "plume-bare-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return resolved(path)
    }

    /// git reports `/private/var` where the temp directory says `/var`.
    private func resolved(_ path: String) -> String {
        guard let pointer = realpath(path, nil) else { return path }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    private func makeSource(in scratch: String) throws -> String {
        let source = "\(scratch)/source"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try GitRunner.run(["init", "-b", "main"], in: source)
        try GitRunner.run(["config", "user.email", "test@example.com"], in: source)
        try GitRunner.run(["config", "user.name", "Test"], in: source)
        // The user's global config signs commits; the signer is unreachable
        // from a test host and would hang for 60s before failing.
        try GitRunner.run(["config", "commit.gpgsign", "false"], in: source)
        try "hello\n".write(toFile: "\(source)/README.md", atomically: true, encoding: .utf8)
        try GitRunner.run(["add", "."], in: source)
        try GitRunner.run(["commit", "-m", "init"], in: source)
        try GitRunner.run(["branch", "feature"], in: source)
        return source
    }

    private func makeBare(at repository: String, from source: String) throws {
        try FileManager.default.createDirectory(
            atPath: (repository as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try GitRunner.run(["clone", "--bare", source, repository], in: (source as NSString).deletingLastPathComponent)
    }

    private func layoutA(in scratch: String, bareName: String = ".bare") throws -> Layout {
        let source = try makeSource(in: scratch)
        let root = "\(scratch)/project"
        let repository = "\(root)/\(bareName)"
        try makeBare(at: repository, from: source)
        try "gitdir: ./\(bareName)\n".write(toFile: "\(root)/.git", atomically: true, encoding: .utf8)
        try GitRunner.run(["worktree", "add", "../main", "main"], in: repository)
        try GitRunner.run(["worktree", "add", "../feature", "feature"], in: repository)
        return Layout(root: root, repository: repository, worktree: "\(root)/main")
    }

    private func layoutB(in scratch: String) throws -> Layout {
        let source = try makeSource(in: scratch)
        let repository = "\(scratch)/project/repo.git"
        try makeBare(at: repository, from: source)
        try GitRunner.run(["worktree", "add", "../main", "main"], in: repository)
        try GitRunner.run(["worktree", "add", "../feature", "feature"], in: repository)
        return Layout(root: repository, repository: repository, worktree: "\(scratch)/project/main")
    }

    private func layoutC(in scratch: String) throws -> Layout {
        let source = try makeSource(in: scratch)
        let repository = "\(scratch)/repos/C.git"
        try makeBare(at: repository, from: source)
        let worktree = "\(scratch)/elsewhere/main"
        try GitRunner.run(["worktree", "add", worktree, "main"], in: repository)
        return Layout(root: repository, repository: repository, worktree: worktree)
    }

    private func layout(_ name: String, in scratch: String) throws -> Layout {
        switch name {
        case "A": try layoutA(in: scratch)
        case "A named": try layoutA(in: scratch, bareName: "repo.git")
        case "B": try layoutB(in: scratch)
        default: try layoutC(in: scratch)
        }
    }

    @Test(arguments: ["A", "A named", "B", "C"])
    func aBareRepositoryHasNoMainWorktree(layoutName: String) throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let layout = try layout(layoutName, in: scratch)

        let worktrees = GitRunner.worktrees(in: layout.repository)

        #expect(worktrees.contains { $0.branch == "main" })
        #expect(!worktrees.contains { resolved($0.path) == resolved(layout.repository) })
        #expect(worktrees.allSatisfy { !$0.isMain })
    }

    @Test(arguments: ["A", "A named", "B", "C"])
    func eachLayoutResolvesItsRootAndRepository(layoutName: String) throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let layout = try layout(layoutName, in: scratch)

        #expect(ProjectRoot.containing(layout.worktree) == layout.root)
        #expect(ProjectRoot.repositoryDirectory(forRoot: layout.root) == layout.repository)
        #expect(ProjectRoot.root(forRepositoryDirectory: layout.repository) == layout.root)
        #expect(ProjectRoot.isBareLayoutRepository(layout.repository))
    }

    @Test(arguments: ["A", "A named", "B", "C"])
    func checkoutFactsNameTheRepositoryGitRunsIn(layoutName: String) throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let layout = try layout(layoutName, in: scratch)

        let facts = try #require(GitRunner.checkoutFacts(containing: layout.worktree))

        #expect(resolved(facts.projectRoot) == layout.root)
        #expect(resolved(facts.repositoryDirectory) == layout.repository)
        #expect(facts.isWorktree)
    }

    @Test(arguments: ["A", "A named", "B", "C"])
    func newWorktreesGoBesideTheRepository(layoutName: String) throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let layout = try layout(layoutName, in: scratch)

        let path = WorkspaceProvisioner.worktreePath(repository: layout.repository, branch: "next")

        #expect(path == "\((layout.repository as NSString).deletingLastPathComponent)/next")
    }

    @Test func twoBareRepositoriesInOneFolderKeepApartUnderABasePath() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let source = try makeSource(in: scratch)
        try makeBare(at: "\(scratch)/repos/one.git", from: source)
        try makeBare(at: "\(scratch)/repos/two.git", from: source)

        let one = WorkspaceProvisioner.worktreePath(repository: "\(scratch)/repos/one.git", branch: "x", basePath: "/wt")
        let two = WorkspaceProvisioner.worktreePath(repository: "\(scratch)/repos/two.git", branch: "x", basePath: "/wt")

        #expect(one == "/wt/one/x")
        #expect(two == "/wt/two/x")
    }

    @Test func aCheckoutsOwnGitDirectoryWinsOverABareFolderInsideIt() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let source = try makeSource(in: scratch)
        try makeBare(at: "\(source)/.bare", from: source)

        #expect(ProjectRoot.repositoryDirectory(forRoot: source) == source)
        #expect(ProjectRoot.containing(source) == source)
    }

    @Test func aStandardRepositoryIsNotBare() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let source = try makeSource(in: scratch)

        #expect(BareRepository.isBare("\(source)/.git") == false)
        #expect(ProjectRoot.isBareLayoutRepository(source) == false)
        #expect(ProjectRoot.repositoryDirectory(forRoot: source) == source)
    }

    @Test(arguments: [
        ("[core]\n\tbare = true\n", true),
        ("[core]\n\tbare = false\n", false),
        ("[CORE]\n\tBare=yes\n", true),
        ("[core]\n\tbare\n", true),
        ("[core]\n\tbare = \"true\"\n", true),
        ("[core]\n\tbare = true ; set by clone\n", true),
        ("[core]\n\tbare = true\n\tbare = false\n", false),
        ("[core]\n\trepositoryformatversion = 0\n", false),
        ("[remote \"origin\"]\n\tbare = true\n", false),
    ])
    func configDeclaresBare(config: String, expected: Bool) {
        #expect(BareRepository.configDeclaresBare(config) == expected)
    }
}

struct WorktreeListParsingTests {
    @Test func aBareFirstRecordIsDroppedAndLeavesNoMain() {
        let output = """
            worktree /repo/repo.git
            bare

            worktree /repo/main
            HEAD 5126fbd96a6e8dcd3e295c4b2c3e7dbac0b2c7ae
            branch refs/heads/main

            """
        let worktrees = GitRunner.parseWorktreeList(output)

        #expect(worktrees == [GitWorktree(path: "/repo/main", branch: "main", isMain: false)])
    }

    @Test func aNonBareFirstRecordIsMainAndADetachedOneIsKept() {
        let output = """
            worktree /repo
            HEAD 5126fbd96a6e8dcd3e295c4b2c3e7dbac0b2c7ae
            branch refs/heads/main

            worktree /repo/.plume/worktrees/feature
            HEAD 5126fbd96a6e8dcd3e295c4b2c3e7dbac0b2c7ae
            detached

            """
        let worktrees = GitRunner.parseWorktreeList(output)

        #expect(worktrees.map(\.isMain) == [true, false])
        #expect(worktrees[1].branch == nil)
    }
}
