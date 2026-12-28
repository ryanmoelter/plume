import Foundation
import os

nonisolated enum AppPaths {
    /// `Plume.debug` for the debug build, whose bundle ID carries that
    /// suffix, and `Plume` otherwise — so a debug run never writes the store,
    /// hooks and events the installed app reads. A debug build from a
    /// worktree appends the worktree's name, so concurrent worktrees don't
    /// share a store.
    static let debugBundleSuffix = ".debug"

    static func directoryName(
        forBundleID bundleID: String?,
        sourceRoot: String? = nil,
        isPrimaryCheckout: Bool = true
    ) -> String {
        guard let bundleID, bundleID.hasSuffix(debugBundleSuffix) else { return "Plume" }
        guard !isPrimaryCheckout, let sourceRoot else { return "Plume.debug" }
        let name = URL(fileURLWithPath: sourceRoot).lastPathComponent
        return name.isEmpty || name == "/" ? "Plume.debug" : "Plume.debug-\(name)"
    }

    static var directoryName: String {
        #if DEBUG
        directoryName(
            forBundleID: Bundle.main.bundleIdentifier,
            sourceRoot: BuildInfo.sourceRoot?.path,
            isPrimaryCheckout: BuildInfo.isPrimaryCheckout
        )
        #else
        directoryName(forBundleID: Bundle.main.bundleIdentifier)
        #endif
    }

    static var applicationSupport: URL {
        applicationSupport(environment: ProcessInfo.processInfo.environment)
    }

    /// `PLUME_APP_SUPPORT` (`#if DEBUG` only) replaces the whole directory
    /// rather than nesting under it, so a scratch instance's data lands
    /// exactly where the agent pointed it — no `Plume.debug*` subfolder to
    /// also account for. Takes `environment` as a parameter, not read
    /// directly, so a test can exercise both branches without mutating
    /// process-global state that other tests read concurrently.
    static func applicationSupport(environment: [String: String]) -> URL {
        #if DEBUG
        if let override = environment["PLUME_APP_SUPPORT"], !override.isEmpty {
            return applicationSupportOverride(path: override)
        }
        #endif
        return URL.applicationSupportDirectory.appending(path: directoryName)
    }

    #if DEBUG
    /// A path that can't be created or written fails loudly: silently
    /// falling back to the real store is the bug this override exists to
    /// prevent.
    private static func applicationSupportOverride(path: String) -> URL {
        let url = URL(filePath: path, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            guard FileManager.default.isWritableFile(atPath: url.path) else {
                Log.app.fault("PLUME_APP_SUPPORT=\(path, privacy: .public) is not writable")
                fatalError("PLUME_APP_SUPPORT=\(path) is not writable")
            }
        } catch {
            Log.app.fault("PLUME_APP_SUPPORT=\(path, privacy: .public) could not be created: \(error, privacy: .public)")
            fatalError("PLUME_APP_SUPPORT=\(path) could not be created: \(error)")
        }
        return url
    }
    #endif

    /// SwiftData's persistent store.
    static var storeFile: URL {
        applicationSupport.appending(path: "Plume.store")
    }

    /// Generated `settings.json` passed to `claude --settings`.
    static var hooksDirectory: URL {
        applicationSupport.appending(path: "hooks")
    }

    static var hookSettingsFile: URL {
        hooksDirectory.appending(path: "settings.json")
    }

    /// Hook events land here as `<taskID>/<tabID>.jsonl`.
    static var eventsDirectory: URL {
        applicationSupport.appending(path: "events")
    }

    static func eventsFile(taskID: UUID, tabID: UUID) -> URL {
        eventsDirectory
            .appending(path: taskID.uuidString)
            .appending(path: "\(tabID.uuidString).jsonl")
    }

    /// `TurnInFlightMarkers` keeps a file per running headless Claude turn here.
    static var turnsInFlightDirectory: URL {
        applicationSupport.appending(path: "turns-in-flight")
    }

    /// Notes a parent session and the sessions it started share, outside
    /// any repository. `docs/child-sessions.md` is the reference.
    static func sideSessionNotesDirectory(parentTabID: UUID) -> URL {
        applicationSupport
            .appending(path: "side-session-notes")
            .appending(path: parentTabID.uuidString)
    }

    /// The search index over every tab's transcript. `docs/search.md` is the
    /// reference.
    static var searchIndexFile: URL {
        applicationSupport.appending(path: "search-index").appending(path: "index.sqlite")
    }

    /// Terminal tabs' saved output. `TerminalHistoryDisk` owns the files.
    static var terminalHistoryDirectory: URL {
        applicationSupport.appending(path: "terminal-history", directoryHint: .isDirectory)
    }

    /// The debug control server's sockets, one per running instance.
    static var controlDirectory: URL {
        applicationSupport.appending(path: "control")
    }

    static func controlSocket(pid: Int32) -> URL {
        controlDirectory.appending(path: "\(pid).sock")
    }

    /// `sun_path` holds 104 bytes including the terminator, and a scratch
    /// instance launched with a long `PLUME_APP_SUPPORT` override can push
    /// the preferred path past it, so such an instance binds under `/tmp`
    /// instead.
    static let maxSocketPathLength = 103

    static func controlSocketPath(
        pid: Int32,
        preferred: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let override = environment["PLUME_CONTROL_SOCKET"], !override.isEmpty { return override }
        let preferred = preferred ?? controlSocket(pid: pid).path(percentEncoded: false)
        if preferred.utf8.count <= maxSocketPathLength { return preferred }
        return "/tmp/plume-control-\(pid).sock"
    }

    /// The `plume` tool's socket. `CLISocket.path` owns the long-path rule.
    static var cliSocketPath: String {
        CLISocket.path(applicationSupport: applicationSupport.path(percentEncoded: false))
    }

    static func createDirectories() throws {
        for directory in [applicationSupport, hooksDirectory, eventsDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}
