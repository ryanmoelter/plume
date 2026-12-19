import Foundation
import Synchronization

nonisolated struct GitError: LocalizedError {
    let command: String
    let status: Int32
    let stderr: String
    var timedOut = false

    var errorDescription: String? {
        if timedOut { return "\(command) timed out" }
        return stderr.isEmpty ? "\(command) failed (exit \(status))" : stderr
    }
}

/// Runs `git` as a subprocess, surfacing stderr so failures can be shown.
///
/// Every call blocks its thread until `git` exits. Reach it through
/// `GitService`, never directly — the actor is what keeps that wait off the
/// main thread. Tests call it synchronously, which is fine; they have no
/// window to freeze. `FileMentionIndex` and the review (`GitDiffEngine`)
/// call it from detached tasks, so their listings never queue behind the
/// serial `GitService`.
nonisolated enum GitRunner {
    @discardableResult
    static func run(
        _ arguments: [String],
        in directory: String? = nil,
        timeout: Duration? = nil,
        trimsOutput: Bool = true,
        environment: [String: String] = [:],
        successStatuses: Set<Int32> = [0],
        input: Data? = nil,
        scheduler: any TimeoutScheduler = DispatchTimeoutScheduler(queue: BlockingWork.timers)
    ) throws -> String {
        let outputData = try runData(
            arguments,
            in: directory,
            timeout: timeout,
            environment: environment,
            successStatuses: successStatuses,
            input: input,
            scheduler: scheduler
        )
        let rawOutput = String(decoding: outputData, as: UTF8.self)
        return trimsOutput ? rawOutput.trimmingCharacters(in: .whitespacesAndNewlines) : rawOutput
    }

    /// `run`, returning stdout's bytes undecoded.
    static func runData(
        _ arguments: [String],
        in directory: String? = nil,
        timeout: Duration? = nil,
        environment: [String: String] = [:],
        successStatuses: Set<Int32> = [0],
        input: Data? = nil,
        scheduler: any TimeoutScheduler = DispatchTimeoutScheduler(queue: BlockingWork.timers)
    ) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        if let directory {
            process.currentDirectoryURL = URL(fileURLWithPath: directory)
        }
        // Never take the optional index lock: `status` would otherwise rewrite
        // `.git/index` and re-fire the `.git` watcher that asked for it.
        process.environment = ProcessInfo.processInfo.environment
            .merging(["GIT_OPTIONAL_LOCKS": "0"]) { _, override in override }
            .merging(environment) { _, override in override }

        let output = Pipe.closeOnExec()
        let error = Pipe.closeOnExec()
        process.standardOutput = output
        process.standardError = error
        let inputPipe = input.map { _ in Pipe.closeOnExec() }
        if let inputPipe {
            process.standardInput = inputPipe
            // A git that exits without reading would otherwise kill this
            // process with SIGPIPE.
            _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }

        try process.run()

        if let input, let inputPipe {
            // Written from its own thread: git may fill stdout before it has
            // read all of stdin.
            Thread {
                try? inputPipe.fileHandleForWriting.write(contentsOf: input)
                try? inputPipe.fileHandleForWriting.close()
            }.start()
        }

        let timedOut = Mutex(false)
        let cancelTimeout = timeout.map { timeout in
            scheduler.schedule(after: timeout) { [processIdentifier = process.processIdentifier] in
                timedOut.withLock { $0 = true }
                // A git shim can leave its child holding both pipes open.
                if kill(-processIdentifier, SIGKILL) == -1 {
                    kill(processIdentifier, SIGKILL)
                }
            }
        }
        defer { cancelTimeout?() }

        // Read before waiting: a pipe that fills up would deadlock the child.
        // stderr drains on its own thread, since git blocks on whichever pipe
        // fills first while this one waits for the other's EOF.
        let errorReader = PipeDrain(error.fileHandleForReading)
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorReader.wait()
        process.waitUntilExit()

        if timedOut.withLock({ $0 }) {
            throw GitError(
                command: "git " + arguments.joined(separator: " "),
                status: process.terminationStatus,
                stderr: "",
                timedOut: true
            )
        }

        guard successStatuses.contains(process.terminationStatus) else {
            throw GitError(
                command: "git " + arguments.joined(separator: " "),
                status: process.terminationStatus,
                stderr: String(decoding: errorData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return outputData
    }

    /// Absolute path of the repository containing `path`, or nil if untracked.
    static func repositoryRoot(containing path: String) -> String? {
        try? run(["rev-parse", "--show-toplevel"], in: path)
    }

    static func currentBranch(in repository: String) -> String? {
        try? run(["rev-parse", "--abbrev-ref", "HEAD"], in: repository)
    }

    /// The directory git actually writes refs and the index to. In a linked
    /// worktree that is `<repository>/.git/worktrees/<name>`, not the
    /// worktree's own `.git`, which is a pointer file nothing ever rewrites.
    static func gitDirectory(containing path: String) -> String? {
        try? run(["rev-parse", "--absolute-git-dir"], in: path)
    }
}

/// Reads a pipe to EOF on a thread of its own. Not a dispatch queue: callers
/// already block pool threads, and enough of them would starve the reader.
private nonisolated final class PipeDrain: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    // Written once before `done` signals, read only after `wait()`.
    private var data = Data()

    init(_ handle: FileHandle) {
        Thread { [self] in
            data = handle.readDataToEndOfFile()
            done.signal()
        }.start()
    }

    func wait() -> Data {
        done.wait()
        return data
    }
}

/// One entry from `git worktree list` — the repository's own checkout plus
/// every worktree added to it.
/// Which project a checkout belongs to, and whether it is a linked worktree
/// of it.
///
/// The sidebar labels a row with the project rather than the folder: several
/// worktrees of one repository all live in differently-named directories, and
/// showing those names says nothing about which project the task is in.
nonisolated struct CheckoutFacts: Sendable, Equatable {
    /// The original clone's working directory — the same value for every
    /// worktree of a repository. For a bare repository, `BareRepository`'s
    /// project root.
    let projectRoot: String
    /// This checkout's own directory.
    let checkoutRoot: String
    /// Nil unless the repository is bare.
    var bareRepository: String? = nil

    var isWorktree: Bool { projectRoot != checkoutRoot }

    /// Where git runs repository-wide commands: what a tab records as its
    /// `repoPath`.
    var repositoryDirectory: String { bareRepository ?? projectRoot }

    var projectName: String? {
        let name = URL(fileURLWithPath: projectRoot).lastPathComponent
        return name.isEmpty ? nil : name
    }

    /// Parses `rev-parse --path-format=absolute --git-common-dir --show-toplevel`.
    ///
    /// `--git-common-dir` is the original clone's `.git` from inside any
    /// worktree, which is what makes one call answer both questions. A bare
    /// repository has no toplevel and yields nothing, though its worktrees do.
    static func parsing(_ output: String) -> CheckoutFacts? {
        let lines = output.split(separator: "\n").map(String.init)
        guard lines.count >= 2 else { return nil }
        let commonDirectory = URL(fileURLWithPath: lines[0]).standardizedFileURL
        let checkoutRoot = URL(fileURLWithPath: lines[1]).standardizedFileURL
        if BareRepository.isBareLayout(commonDirectory.path) {
            return CheckoutFacts(
                projectRoot: BareRepository.projectRoot(of: commonDirectory.path),
                checkoutRoot: checkoutRoot.path,
                bareRepository: commonDirectory.path
            )
        }
        return CheckoutFacts(
            projectRoot: commonDirectory.deletingLastPathComponent().path,
            checkoutRoot: checkoutRoot.path
        )
    }
}

nonisolated extension GitRunner {
    static func checkoutFacts(containing path: String) -> CheckoutFacts? {
        guard let output = try? run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir", "--show-toplevel"],
            in: path
        ) else { return nil }
        return CheckoutFacts.parsing(output)
    }
}

nonisolated struct GitWorktree: Hashable, Sendable {
    let path: String
    /// nil when the worktree has a detached HEAD.
    let branch: String?
    /// The repository's own checkout, which `git` always lists first. A bare
    /// repository has none, so none of its worktrees is main.
    let isMain: Bool
}

nonisolated extension GitRunner {
    static func worktrees(in repository: String) -> [GitWorktree] {
        guard let output = try? run(["worktree", "list", "--porcelain"], in: repository) else {
            return []
        }
        return parseWorktreeList(output)
    }

    /// Parses `git worktree list --porcelain`. The first record is main
    /// unless it is bare; a bare record has no files to work in, so it is
    /// dropped.
    static func parseWorktreeList(_ output: String) -> [GitWorktree] {
        output.components(separatedBy: "\n\n").enumerated().compactMap { index, record in
            var path: String?
            var branch: String?
            var isBare = false
            for line in record.split(separator: "\n") {
                if let value = line.dropPrefix("worktree ") {
                    path = value
                } else if let value = line.dropPrefix("branch refs/heads/") {
                    branch = value
                } else if line == "bare" {
                    isBare = true
                }
            }
            guard let path, !isBare else { return nil }
            return GitWorktree(path: path, branch: branch, isMain: index == 0)
        }
    }
}

private nonisolated extension Substring {
    func dropPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}

/// What a repository's forge column needs to know about the repository
/// itself, as opposed to any one branch.
nonisolated struct RepositoryFacts: Sendable, Equatable {
    let originURL: String?
    /// The branch `origin/HEAD` points at, which is the trunk no row should
    /// show a pull request for.
    let defaultBranch: String?
}

nonisolated extension GitRunner {
    static func originURL(in repository: String) -> String? {
        try? run(["remote", "get-url", "origin"], in: repository)
    }

    /// `origin/HEAD` is only set once someone has fetched or cloned with it,
    /// so a repository that never got one falls back to whichever of
    /// `main`/`master` exists as a remote branch.
    static func defaultBranch(in repository: String) -> String? {
        if let ref = try? run(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: repository),
           let name = ref.split(separator: "/").last, !name.isEmpty {
            return String(name)
        }
        for candidate in ["main", "master"] {
            if (try? run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(candidate)"], in: repository)) != nil {
                return candidate
            }
        }
        return nil
    }

    static func repositoryFacts(in repository: String) -> RepositoryFacts {
        RepositoryFacts(originURL: originURL(in: repository), defaultBranch: defaultBranch(in: repository))
    }
}
