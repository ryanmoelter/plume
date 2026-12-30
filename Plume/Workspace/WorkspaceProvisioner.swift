import Foundation

/// Creates the working directories tasks run in.
///
/// Worktrees live inside the repo at `<repo>/.plume/worktrees/<branch-slug>`,
/// with a `<repo>/.plume/.gitignore` of `*` so nothing under `.plume/` is ever
/// tracked.
nonisolated enum WorkspaceProvisioner {
    static let plumeDirectoryName = ".plume"

    // MARK: - Branch naming

    static let defaultBranchPrefix = "plume/"

    /// `<prefix><slugified-title>-<4 hex chars>`. The suffix keeps two tasks
    /// with the same title from colliding.
    static func suggestedBranchName(
        for title: String,
        suffix: String = randomSuffix(),
        prefix: String = defaultBranchPrefix
    ) -> String {
        let slug = slugify(title)
        return "\(prefix)\(slug.isEmpty ? "task" : slug)-\(suffix)"
    }

    static func slugify(_ text: String) -> String {
        let lowered = text.lowercased()
        let mapped = lowered.map { character -> Character in
            character.isLetter || character.isNumber ? character : "-"
        }
        let collapsed = String(mapped)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return String(collapsed.prefix(40))
    }

    /// Directory name for a branch: `plume/fix-login` → `plume-fix-login`.
    ///
    /// `strippingPrefix` drops everything before the last `/` first, so
    /// `ryanm/plume-183` becomes `plume-183`. A branch with no `/`, and one
    /// whose last segment is empty, keep the whole name — stripping to
    /// nothing would name every such worktree `worktree`.
    static func worktreeDirectoryName(for branch: String, strippingPrefix: Bool = false) -> String {
        var name = branch
        if strippingPrefix, let lastSegment = branch.split(separator: "/").last {
            name = String(lastSegment)
        }
        let slug = slugify(name.replacingOccurrences(of: "/", with: "-"))
        return slug.isEmpty ? "worktree" : slug
    }

    /// The branch prefix `plume wt` would use in `repository`: its Settings ▸
    /// Projects value over the defaults row, else the local part of
    /// `user.email` plus `/`. An empty string means no prefix. Nil when
    /// nothing is set and there is no usable email, which is when Plume falls
    /// back to its own `plume/`.
    ///
    /// Blocks on `git`, so call it off the main actor.
    static func configuredBranchPrefix(in repository: String?, configuration: ProjectsConfiguration) -> String? {
        let root = repository.flatMap(ProjectRoot.containing)
        let settings = root.map(configuration.settings(forRepository:)) ?? configuration.defaults
        let email = try? GitRunner.run(["config", "--get", "user.email"], in: repository)
        return WTSettings.branchPrefix(configured: settings.branchPrefix, userEmail: email)
    }

    static func randomSuffix() -> String {
        String(format: "%04x", Int.random(in: 0..<0x10000))
    }

    // MARK: - Provisioning

    /// Worktrees live under `<repo>/.plume/worktrees` by default. A `basePath`
    /// from Settings resolves relative to the repository. Inside it, the base
    /// replaces `.plume/worktrees`; outside it, the base is shared by every
    /// repository, so it is namespaced by a repository-derived folder to keep
    /// worktrees from different repos from colliding.
    ///
    /// `explicitPath` is the sheet's own override, which the user typed in
    /// full and which therefore bypasses both derivations.
    static func worktreePath(
        repository: String,
        branch: String,
        basePath: String? = nil,
        strippingPrefix: Bool = false,
        explicitPath: String? = nil
    ) -> String {
        if let explicitPath {
            let trimmed = explicitPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return (trimmed as NSString).expandingTildeInPath }
        }
        let directoryName = worktreeDirectoryName(for: branch, strippingPrefix: strippingPrefix)
        let project = placementFolder(for: repository)
        // The Settings field stores raw text, so a stray space would otherwise name a folder.
        let basePath = basePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let basePath, !basePath.isEmpty else {
            // `plume wt` puts a bare layout's worktrees directly in its folder.
            if ProjectRoot.isBareLayoutRepository(repository) {
                return URL(fileURLWithPath: project).appending(path: directoryName).path
            }
            return URL(fileURLWithPath: project)
                .appending(path: plumeDirectoryName)
                .appending(path: "worktrees")
                .appending(path: directoryName)
                .path
        }
        let expanded = (basePath as NSString).expandingTildeInPath
        let repositoryURL = URL(fileURLWithPath: project).standardizedFileURL
        let base = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded).standardizedFileURL
            : repositoryURL.appending(path: expanded).standardizedFileURL
        guard !isInside(base.path, repositoryURL.path) else {
            return base.appending(path: directoryName).path
        }
        return base
            .appending(path: namespace(for: repository))
            .appending(path: directoryName)
            .path
    }

    /// The folder worktree locations resolve against: the one holding a bare
    /// repository, else the repository itself.
    private static func placementFolder(for repository: String) -> String {
        ProjectRoot.isBareLayoutRepository(repository) ? BareRepository.worktreesFolder(of: repository) : repository
    }

    /// The folder name that keeps one repository's worktrees apart from
    /// another's under a shared base path. Two bare repositories in one
    /// folder share a placement folder, so it can't be that folder's name.
    private static func namespace(for repository: String) -> String {
        guard ProjectRoot.isBareLayoutRepository(repository) else {
            return URL(fileURLWithPath: repository).standardizedFileURL.lastPathComponent
        }
        let name = (BareRepository.projectRoot(of: repository) as NSString).lastPathComponent
        return name.hasSuffix(".git") && name.count > 4 ? String(name.dropLast(4)) : name
    }

    private static func isInside(_ path: String, _ directory: String) -> Bool {
        path == directory || path.hasPrefix(directory + "/")
    }

    /// Keeps a worktree folder inside the repository out of its
    /// `git status` through `info/exclude`, which lives in the git directory
    /// rather than the user's tree.
    static func ensureExcluded(path: String, in repository: String) throws {
        let repositoryPath = URL(fileURLWithPath: repository).standardizedFileURL.path
        let parent = URL(fileURLWithPath: path).standardizedFileURL.deletingLastPathComponent().path
        guard parent.hasPrefix(repositoryPath + "/") else { return }
        let pattern = "/" + parent.dropFirst(repositoryPath.count + 1) + "/"

        let excludePath = try GitRunner.run(["rev-parse", "--git-path", "info/exclude"], in: repository)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let excludeURL = excludePath.hasPrefix("/")
            ? URL(fileURLWithPath: excludePath)
            : URL(fileURLWithPath: repository).appending(path: excludePath)
        let existing = (try? String(contentsOf: excludeURL, encoding: .utf8)) ?? ""
        guard !existing.split(separator: "\n").contains(Substring(pattern)) else { return }
        try FileManager.default.createDirectory(
            at: excludeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let separator = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
        try (existing + separator + pattern + "\n").write(to: excludeURL, atomically: true, encoding: .utf8)
    }

    /// Creates `<repo>/.plume/.gitignore` containing `*` so the worktrees the
    /// app creates never show up in the user's `git status`.
    static func ensurePlumeDirectoryIgnored(in repository: String) throws {
        let plumeDirectory = URL(fileURLWithPath: repository).appending(path: plumeDirectoryName)
        try FileManager.default.createDirectory(at: plumeDirectory, withIntermediateDirectories: true)

        let gitignore = plumeDirectory.appending(path: ".gitignore")
        guard !FileManager.default.fileExists(atPath: gitignore.path) else { return }
        try "*\n".write(to: gitignore, atomically: true, encoding: .utf8)
    }

    /// Whether `path` lands inside `<repository>/.plume`, which is what
    /// decides whether the ignore file is this call's business. An explicit
    /// location may be either inside the repo or outside it, so the answer
    /// comes from the resolved path rather than from which override produced
    /// it.
    static func isInsidePlumeDirectory(path: String, repository: String) -> Bool {
        let plumeDirectory = URL(fileURLWithPath: repository)
            .appending(path: plumeDirectoryName)
            .standardizedFileURL.path
        return URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(plumeDirectory + "/")
    }

    /// Creates a branch and its worktree, returning the worktree path.
    /// Base ref is the repository's current HEAD. `basePath` overrides the
    /// default in-repo location (Settings' worktree base path override), and
    /// `explicitPath` overrides both with a location the user typed.
    @discardableResult
    static func createWorktree(
        repository: String,
        branch: String,
        basePath: String? = nil,
        strippingPrefix: Bool = false,
        explicitPath: String? = nil,
        startPoint: String? = nil
    ) throws -> String {
        let path = worktreePath(
            repository: repository,
            branch: branch,
            basePath: basePath,
            strippingPrefix: strippingPrefix,
            explicitPath: explicitPath
        )
        let project = placementFolder(for: repository)
        if isInsidePlumeDirectory(path: path, repository: project) {
            try ensurePlumeDirectoryIgnored(in: project)
        } else {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try ensureExcluded(path: path, in: repository)
        }
        let branchExisted = (try? GitRunner.run(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], in: repository)) != nil
        // git-lfs and other filters run from the checkout, so git needs the login PATH.
        let loginPath = LoginShellPath.merged(
            loginDirectories: LoginShellPath.cachedDirectories,
            inherited: ProcessInfo.processInfo.environment["PATH"]
        )
        do {
            try GitRunner.run(
                ["worktree", "add", "-b", branch, path] + (startPoint.map { [$0] } ?? []),
                in: repository,
                environment: ["PATH": loginPath]
            )
        } catch {
            if !branchExisted { _ = try? GitRunner.run(["branch", "-D", branch], in: repository) }
            throw error
        }
        return path
    }

    /// Uncommitted work in a worktree, as `git status --porcelain` lines.
    ///
    /// Empty for a clean tree, and for one dirtied only by ignored files —
    /// build output is not work worth warning about, and plain porcelain
    /// leaves it out for the same reason `git worktree remove` does not count
    /// it as dirty.
    static func uncommittedChanges(in path: String) -> [String] {
        guard let output = try? GitRunner.run(["status", "--porcelain"], in: path) else { return [] }
        return output.split(separator: "\n").map(String.init)
    }

    /// Removes a worktree, and optionally its branch. Used by the delete flow,
    /// which always asks first.
    ///
    /// `--force` is what lets this proceed at all once the tree is dirty:
    /// without it git refuses. The caller is expected to have asked about
    /// anything `uncommittedChanges(in:)` reports, since nothing here can be
    /// recovered afterwards. Throws `BranchDeletionError` when only the
    /// branch is left.
    static func removeWorktree(repository: String, path: String, branch: String?, deleteBranch: Bool) throws {
        let gitDirectory = ProjectRoot.repositoryDirectory(forRoot: repository)
        try GitRunner.run(["worktree", "remove", "--force", path], in: gitDirectory)
        if deleteBranch, let branch {
            do {
                try GitRunner.run(["branch", "-D", branch], in: gitDirectory)
            } catch {
                throw BranchDeletionError(branch: branch, reason: error.localizedDescription)
            }
        }
    }

    /// The worktree is gone, but git kept its branch.
    nonisolated struct BranchDeletionError: LocalizedError {
        let branch: String
        let reason: String

        var errorDescription: String? {
            "Plume removed the worktree, but couldn’t remove its branch “\(branch)”.\n\n\(reason)"
        }
    }
}
