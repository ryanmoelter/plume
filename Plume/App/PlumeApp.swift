import os
import SwiftUI
import SwiftData

struct PlumeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    let modelContainer: ModelContainer = makeModelContainer()

    init() {
        LoginShellCommand.dropInheritedInstanceKeys()
        do {
            try TabWorkspaceMigration.run(in: modelContainer.mainContext)
        } catch {
            Log.app.error("Could not move workspaces onto tabs: \(error, privacy: .public)")
        }
        do {
            try TaskIntegrationsMigration.run(in: modelContainer.mainContext)
        } catch {
            Log.app.error("Could not move links onto tabs: \(error, privacy: .public)")
        }
        #if DEBUG
        do {
            try SeededProviderRecovery.recover(in: modelContainer.mainContext)
        } catch {
            Log.app.error("Could not repair seeded providers: \(error, privacy: .public)")
        }
        #endif
        ChildSessionIndex.shared.rebuild(in: modelContainer.mainContext)
        BundledFonts.registerIfNeeded()

        // Xcode Previews launch this app as their host, and libghostty
        // startup stalls under the preview agent until the launch times out.
        // No preview needs a live terminal runtime, so skip it there.
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }

        GhosttyRuntime.shared.start()
        PullRequestStore.shared.forgeOverride = { repository in
            let root = ProjectRoot.root(forRepositoryDirectory: repository)
            return AppSettings.shared.projectsConfiguration.settings(forRepository: root).forge
        }
        PullRequestStore.shared.resolveIgnoredPendingChecks = { repository in
            let configuration = await MainActor.run { AppSettings.shared.projectsConfiguration }
            return await GitService.shared.ignoredPendingChecks(in: repository, configuration: configuration)
        }
        // A test host must never reach the real Keychain or Linear, nor take
        // the CLI socket from a debug app launched while tests run.
        if NSClassFromString("XCTestCase") == nil {
            // Before the main window reads its saved frame.
            StaleDefaultsCleanup.runOnce()
            LinearStore.shared.start()
            // Before any view exists: a tab's environment names this socket
            // when it is built, and keeps that environment for life.
            CLIServer.shared.startIfEnabled()
            CLICommandHandler.shared.modelContext = modelContainer.mainContext
            QuotaWatchCoordinator.shared.start(in: modelContainer.mainContext)
            GitConfigSettingsImport.runOnce(modelContext: modelContainer.mainContext)
            RemoteReservationLedger.sweepAtLaunch()
            // Before any view: the sweep empties the replay copies a tab's
            // view makes.
            TerminalHistoryStore.shared.start(keeping: Self.allTabIDs(in: modelContainer.mainContext))
            if let socket = CLIServer.shared.socketPath {
                let tabs = Self.liveTabs(in: modelContainer.mainContext)
                DeviceLeaseCoordinator.shared.start(
                    appSocket: socket,
                    liveTabIDs: Set(tabs.map(\.id)),
                    deviceTabIDs: Set(tabs.filter { $0.kind == .device }.map(\.id))
                )
            }
            let context = modelContainer.mainContext
            VMManager.shared.isLiveVMTab = { TaskStore.isLiveVMTab($0, in: context) }
            VMManager.shared.isEnabled = { AppSettings.shared.labsVMsEnabled }
            VMManager.shared.maxVMs = { AppSettings.shared.maxConcurrentVMs }
            VMManager.shared.admitAcrossKinds = { key, claimID, slots in
                try await DeviceLeaseCoordinator.shared.admitVMBoot(key: key, claimID: claimID, slots: slots)
            }
            VMManager.shared.releaseBoot = { key, claimID in
                await DeviceLeaseCoordinator.shared.finishVMBoot(key: key, claimID: claimID)
            }
        }
    }

    /// Tabs of tasks that aren't archived, which are the only ones that can hold a device lease.
    private static func liveTabs(in context: ModelContext) -> [TaskTab] {
        let tasks = (try? context.fetch(FetchDescriptor<WorkTask>())) ?? []
        return tasks.filter { !$0.isArchived }.flatMap(\.tabs)
    }

    /// Every tab, archived ones included, or nil when the store can't vouch
    /// for that: one moved aside, which a user can still put back, has others.
    private static func allTabIDs(in context: ModelContext) -> Set<UUID>? {
        guard !wasMovedAsideRecently(AppPaths.storeFile), let tabs = try? context.fetch(FetchDescriptor<TaskTab>()) else { return nil }
        return Set(tabs.map(\.id))
    }

    /// Whether `archiveStore` left a copy beside `store` within the age limit
    /// of the output its tabs saved.
    static func wasMovedAsideRecently(_ store: URL, now: Date = .now) -> Bool {
        let siblings = (try? FileManager.default.contentsOfDirectory(atPath: store.deletingLastPathComponent().path)) ?? []
        let prefix = store.lastPathComponent + "."
        return siblings.contains { name in
            guard name.hasPrefix(prefix), name.hasSuffix(".bak"),
                  let moved = TimeInterval(name.dropFirst(prefix.count).dropLast(4))
            else { return false }
            return now.timeIntervalSince1970 - moved < TerminalHistoryDisk.maxAge
        }
    }

    /// Opens the store, and on failure moves it aside and starts empty rather
    /// than leaving an installed app that cannot launch. Losing the data beats
    /// having no way in; the moved-aside file keeps it recoverable by hand.
    static func makeModelContainer(at store: URL = AppPaths.storeFile) -> ModelContainer {
        let schema = Schema([TaskGroup.self, WorkTask.self, TaskTab.self])
        let configuration = ModelConfiguration(schema: schema, url: store)

        do {
            try AppPaths.createDirectories()
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            Log.app.error("Could not open store, moving it aside: \(error, privacy: .public)")
        }

        archiveStore(store)

        do {
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            fatalError("Could not create ModelContainer with an empty store: \(error)")
        }
    }

    /// SQLite keeps its write-ahead log and shared memory beside the store, so
    /// leaving them behind would corrupt the fresh one.
    private static func archiveStore(_ store: URL) {
        let suffix = ".\(Int(Date.now.timeIntervalSince1970)).bak"

        for path in [store.path, store.path + "-shm", store.path + "-wal"] {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            do {
                try FileManager.default.moveItem(atPath: path, toPath: path + suffix)
            } catch {
                Log.app.error("Could not move \(path, privacy: .public) aside: \(error, privacy: .public)")
            }
        }
    }

    var body: some Scene {
        // Without an id, SwiftUI names the window's saved frames after its
        // content's type, which spells a private modifier by its address, so
        // every build writes a new pair of keys to user defaults.
        WindowGroup(id: "main") {
            MainWindow()
                .plumeAccentTint()
        }
        .modelContainer(modelContainer)
        .defaultSize(width: 1180, height: 760)
        .commands {
            PlumeCommands()
        }

        Settings {
            SettingsView()
                .plumeAccentTint()
        }
        .modelContainer(modelContainer)
        .defaultSize(width: 796, height: 492)
    }
}
