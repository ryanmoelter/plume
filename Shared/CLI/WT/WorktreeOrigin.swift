import Foundation

/// The note `wt` leaves in a worktree it created, so the app gives a task only
/// those: any process can ask over the socket, and an owned worktree is
/// offered for removal. It sits in git's own folder for the worktree, which
/// moves and goes with it and never shows in `git status`.
nonisolated struct WorktreeOrigin: Codable, Equatable, Sendable {
    /// The branch `wt` created with the worktree. Nil when it already existed.
    var createdBranch: String?

    private static let fileName = "plume-created.json"

    /// Best effort: without the note the app only never offers the removal.
    func record(at worktree: String) {
        guard let directory = Self.gitDirectory(of: worktree) else { return }
        try? JSONEncoder().encode(self).write(to: directory.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// Nil for a worktree `wt` didn't create.
    static func read(at worktree: String) -> WorktreeOrigin? {
        gitDirectory(of: worktree)
            .flatMap { try? Data(contentsOf: $0.appendingPathComponent(fileName)) }
            .flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    /// What a linked worktree's `.git` file points at. Nil for a main
    /// checkout, whose `.git` is a folder.
    private static func gitDirectory(of worktree: String) -> URL? {
        let root = URL(fileURLWithPath: worktree, isDirectory: true)
        let prefix = "gitdir: "
        guard let pointer = try? String(contentsOf: root.appendingPathComponent(".git"), encoding: .utf8),
              pointer.hasPrefix(prefix)
        else { return nil }
        // Relative to the worktree with `worktree.useRelativePaths`.
        let path = pointer.dropFirst(prefix.count).trimmingCharacters(in: .newlines)
        return URL(fileURLWithPath: path, isDirectory: true, relativeTo: root)
    }
}
