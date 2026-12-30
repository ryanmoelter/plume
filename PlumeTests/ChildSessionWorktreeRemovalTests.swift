import Foundation
import Testing
@testable import Plume

/// A child session that fails to start removes the worktree cut for it, and
/// nothing else.
struct ChildSessionWorktreeRemovalTests {
    private func withRepository(_ body: (_ directory: String, _ repo: String) async throws -> Void) async throws {
        let directory = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try await body(directory, try makeScratchRepository(in: directory))
    }

    private func cut(_ branch: String, in directory: String, repo: String) throws -> ChildSessionWorkspace.Worktree {
        let path = "\(directory)/\(branch)"
        try runGit(["worktree", "add", "-q", "-b", branch, path], in: repo)
        return .init(path: path, repository: repo, branch: branch, workingDirectory: "\(path)/subfolder")
    }

    private func branches(of repo: String) throws -> [String] {
        try runGit(["branch", "--sort=refname", "--format=%(refname:short)"], in: repo).components(separatedBy: "\n")
    }

    @Test func onlyTheChildsWorktreeAndBranchGo() async throws {
        try await withRepository { directory, repo in
            let child = try cut("child", in: directory, repo: repo)
            let sibling = try cut("sibling", in: directory, repo: repo)

            await ChildSessionWorkspace.remove(child)

            #expect(!FileManager.default.fileExists(atPath: child.path))
            #expect(FileManager.default.fileExists(atPath: "\(sibling.path)/README"))
            #expect(FileManager.default.fileExists(atPath: "\(repo)/README"))
            #expect(try branches(of: repo) == ["main", "sibling"])
        }
    }

    @Test func aWorktreeGitRefusesKeepsItsBranch() async throws {
        try await withRepository { directory, repo in
            let child = try cut("child", in: directory, repo: repo)
            try runGit(["worktree", "lock", child.path], in: repo)

            await ChildSessionWorkspace.remove(child)

            #expect(FileManager.default.fileExists(atPath: "\(child.path)/README"))
            #expect(try branches(of: repo) == ["child", "main"])
        }
    }
}
