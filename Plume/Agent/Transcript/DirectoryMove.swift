import Foundation

/// The session moving to another folder, drawn as a "Moved to" row: an
/// `EnterWorktree` or `ExitWorktree` call that succeeded, or a `/cd`, which
/// the transcript records only as `relocated` rows.
nonisolated struct DirectoryMove: Equatable, Sendable {
    /// A worktree tool call, remembered from its input until its result names
    /// where the session went.
    enum WorktreeTool: Equatable, Sendable {
        case enter(path: String?)
        case exit(removesWorktree: Bool)

        init?(name: String, input: [String: JSONValue]) {
            switch name {
            case "EnterWorktree": self = .enter(path: input["path"]?.stringValue?.trimmedNonEmpty)
            case "ExitWorktree": self = .exit(removesWorktree: input["action"]?.stringValue == "remove")
            default: return nil
            }
        }
    }

    let path: String
    /// The worktree an `ExitWorktree` removed on its way out, when it did.
    var removedWorktree: String?
    var removedAWorktree = false
    var isWorktreeMove = false

    init(path: String, removedWorktree: String? = nil, removedAWorktree: Bool = false, isWorktreeMove: Bool = false) {
        self.path = path
        self.isWorktreeMove = isWorktreeMove
        self.removedWorktree = removedWorktree
        self.removedAWorktree = removedAWorktree || removedWorktree != nil
    }

    /// Nil when the result names no folder, which leaves the call drawn as a
    /// plain tool row.
    init?(_ tool: WorktreeTool, result: TranscriptToolUseResult?) {
        switch tool {
        case .enter(let path):
            guard let destination = result?.worktreePath ?? path else { return nil }
            self.init(path: destination, isWorktreeMove: true)
        case .exit(let removesWorktree):
            guard let destination = result?.restoredCwd else { return nil }
            self.init(
                path: destination,
                removedWorktree: removesWorktree ? result?.worktreePath : nil,
                removedAWorktree: removesWorktree,
                isWorktreeMove: true
            )
        }
    }

    var notice: ChatNotice {
        ChatNotice(
            kind: .moved,
            title: "Moved to \((path as NSString).lastPathComponent)" + (removedAWorktree ? " · removed worktree" : ""),
            detail: removedAWorktree
                ? removedWorktree.map { "Removed the worktree at \(Self.abbreviated($0))." } ?? "Removed the worktree."
                : nil,
            symbol: isWorktreeMove ? "tree" : nil,
            subtitle: Self.abbreviated(path)
        )
    }

    private static func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}
