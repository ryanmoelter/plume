import Foundation

/// The key Settings ▸ Projects stores a repository's settings under: the one
/// `plume wt` looks up, through the same `WorktreeContext.locate`. That is
/// the main worktree, the folder holding `.bare`, or another bare repository
/// itself, from any checkout (`BareRepository`).
///
/// Not `CheckoutFacts.projectRoot`, whose standardizing strips `/private`
/// from paths git reports with it.
nonisolated enum ProjectRoot {
    /// Nil outside a git repository. Blocks on `git`, so call it off the
    /// main actor.
    static func containing(_ path: String) -> String? {
        try? WorktreeContext.locate(git: ProcessWorktreeGit(workingDirectory: path)).root
    }

    /// Where git runs repository-wide commands for `root`: the bare
    /// repository when `root` is a container for one, else `root` itself,
    /// which a bare repository keyed by its own folder also is. This is what
    /// a tab records as its `repoPath`.
    static func repositoryDirectory(forRoot root: String) -> String {
        BareRepository.repository(inContainer: root) ?? root
    }

    /// The inverse of `repositoryDirectory(forRoot:)`, with no git call.
    static func root(forRepositoryDirectory repository: String) -> String {
        isBareLayoutRepository(repository) ? BareRepository.projectRoot(of: repository) : repository
    }

    /// Whether `repository` is bare, so its worktrees belong beside it,
    /// never inside it.
    static func isBareLayoutRepository(_ repository: String) -> Bool {
        BareRepository.isBareLayout(repository)
    }
}

/// What a project's unset fields fall back to, as `plume wt` derives them
/// from git. Shown as placeholders in Settings ▸ Projects.
nonisolated struct ProjectFallbacks: Equatable, Sendable {
    /// Nil when `user.email` is missing.
    var branchPrefix: String?
    var baseBranch: String
    var forge: ForgeKind

    static let unloaded = ProjectFallbacks(branchPrefix: nil, baseBranch: "main", forge: .none)

    /// Blocks on `git`, so call it off the main actor. A nil `root`, the
    /// defaults row, reads only global config and has no origin.
    static func load(root: String?) -> ProjectFallbacks {
        let git = ProcessWorktreeGit(workingDirectory: root == nil ? NSHomeDirectory() : nil)
        if let root { git.repoDir = ProjectRoot.repositoryDirectory(forRoot: root) }
        return ProjectFallbacks(
            branchPrefix: WTSettings.branchPrefix(configured: nil, userEmail: git.configGet("user.email")),
            baseBranch: WTSettings.baseBranch(configured: nil, originHead: root == nil ? nil : git.originHead()),
            forge: root == nil ? .none : ForgeKind.sniffing(originURL: git.originURL())
        )
    }
}
