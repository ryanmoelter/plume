import Foundation

/// The stack holding a checkout's branch: its tracked branches and which of
/// them need a restack.
nonisolated struct StackSnapshot: Equatable, Sendable {
    var trunk: String
    var current: String
    /// The stack holding `current`, and no other.
    var branches: StackBranches
    var needsRestack: Set<String> = []
    /// Roots behind the trunk tip.
    var behindTrunk: Set<String> = []
    /// Branches with an upstream or an `origin/<branch>`. The forge matches a
    /// pull request by head branch name only, so a branch never pushed could
    /// match someone else's; only these are looked up.
    var pushed: Set<String> = []
}

/// What one read of a checkout found. Everything but the snapshot is about
/// the repository, so it is known even when the branch is in no stack.
nonisolated struct StackLoad: Equatable, Sendable {
    /// `<git-common-dir>/stack`; nil outside a repository.
    var stateDirectory: String?
    /// The git common dir with symlinks resolved, so every worktree of a
    /// repository names it alike.
    var commonDirectory: String?
    var stateDirectoryExists = false
    var originURL: String?
    var forge: ForgeKind = .none
    var snapshot: StackSnapshot?
    /// HEAD is detached by a rebase, as during `plume stack restack`, so the
    /// missing snapshot says nothing about the stack.
    var isRebasing = false
}

/// Reads stack state without writing it; a prune stays in memory.
nonisolated enum StackSnapshotLoader {
    static func load(directory: String, configuration: ProjectsConfiguration) -> StackLoad {
        guard let located = try? WorktreeContext.locate(git: ProcessWorktreeGit(workingDirectory: directory)) else {
            return StackLoad()
        }
        let git = ProcessStackGit(workingDirectory: directory)
        let settings = configuration.settings(forRepository: located.root)
        let originURL = git.originURL()
        let stateDirectory = "\(located.commonDir)/stack"
        let trunk = WTSettings.baseBranch(configured: settings.baseBranch, originHead: git.originHead())
        let snapshot = snapshot(git: git, stateDirectory: stateDirectory, trunk: trunk)
        let isRebasing = snapshot == nil && git.currentBranch() == nil
            && (try? Stack.rebaseInProgress(StackContext(git: git, stateDirectory: stateDirectory))) == true
        return StackLoad(
            stateDirectory: stateDirectory,
            commonDirectory: URL(fileURLWithPath: located.commonDir).resolvingSymlinksInPath().path,
            stateDirectoryExists: FileManager.default.fileExists(atPath: stateDirectory),
            originURL: originURL,
            forge: ForgeKind.resolving(originURL: originURL, override: settings.forge),
            snapshot: snapshot,
            isRebasing: isRebasing
        )
    }

    /// Nil when the checkout is on no branch, or its branch is untracked.
    static func snapshot(git: any StackGit, stateDirectory: String, trunk: String) -> StackSnapshot? {
        // Most repositories never use stacks; this skips listing their branches.
        guard FileManager.default.fileExists(atPath: stateDirectory),
              let current = git.currentBranch()
        else { return nil }
        let context = StackContext(git: git, trunk: trunk, stateDirectory: stateDirectory)
        context.quiet = true
        guard let all = try? context.loadState(), all[current] != nil else { return nil }
        let stack = StackGraph.stack(all, of: current)
        let cascaded = cascadedNeedsRestack(stack, context: context)
        let behind = StackGraph.roots(stack).filter { (try? context.behindTrunk(stack, $0)) == true }
        let pushed = pushedBranches(git: git).intersection(stack.keys)
        return StackSnapshot(
            trunk: trunk,
            current: current,
            branches: stack,
            needsRestack: Set(cascaded.filter(\.value).keys),
            behindTrunk: Set(behind),
            pushed: pushed
        )
    }

    /// `StackContext.cascadedNeedsRestack`, except that a branch git can't
    /// read loses only its own marker rather than the whole stack's.
    private static func cascadedNeedsRestack(_ stack: StackBranches, context: StackContext) -> [String: Bool] {
        var result: [String: Bool] = [:]
        for branch in StackGraph.topologicalOrder(stack) {
            let parentMoves = stack[branch].flatMap { result[$0.parent] } ?? false
            result[branch] = parentMoves || (try? context.needsRestack(stack, branch)) == true
        }
        return result
    }

    /// Local branches whose configured upstream is the same branch on a
    /// remote, even one since deleted there, or with an `origin/<branch>`
    /// ref. An upstream of another name, as `checkout -b fix origin/main`
    /// sets, says nothing about whether `fix` was pushed. A merged branch whose
    /// remote head was pruned is the one that most needs its pull request
    /// shown. Two git processes, whatever the number of branches.
    static func pushedBranches(git: any StackGit) -> Set<String> {
        var pushed = Set<String>()
        if let result = try? git.run(["for-each-ref", "--format=%(refname:lstrip=2)%09%(upstream)", "refs/heads"]),
           result.status == 0 {
            for line in result.stdout.split(separator: "\n") {
                let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                guard fields.count == 2, fields[1].hasPrefix("refs/remotes/") else { continue }
                let branch = String(fields[0])
                let upstream = fields[1].dropFirst("refs/remotes/".count).split(separator: "/", maxSplits: 1)
                if upstream.count == 2, upstream[1] == branch { pushed.insert(branch) }
            }
        }
        if let result = try? git.run(["for-each-ref", "--format=%(refname:lstrip=3)", "refs/remotes/origin"]),
           result.status == 0 {
            pushed.formUnion(result.stdout.split(separator: "\n").map(String.init))
        }
        return pushed
    }
}
