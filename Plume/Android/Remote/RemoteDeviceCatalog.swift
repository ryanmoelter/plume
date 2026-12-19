import AppKit
import Foundation
import GhosttyTerminal
import Observation
import os
import SwiftData

/// What Device Streaming offers this Mac: whether the `android` tool is installed and signed in,
/// its projects and its models. Shared by the device picker and Settings ▸ Integrations.
@MainActor
@Observable
final class RemoteDeviceCatalog {
    static let shared = RemoteDeviceCatalog()

    enum Availability: Equatable {
        case loading
        case cliMissing
        case signedOut
        case signedIn(account: String)
        case failed(String)
        /// Signed in, but the project list couldn't be read.
        case projectsFailed(account: String, message: String)
    }

    private(set) var availability: Availability = .loading
    private(set) var cliPath: String?
    private(set) var projects: [String] = []
    private(set) var models: [RemoteDeviceModel] = []
    private(set) var isLoadingModels = false
    private(set) var modelsError: String?

    @ObservationIgnored private let cli: AndroidCLIRunning
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let locate: (_ refresh: Bool) async -> URL?
    @ObservationIgnored private var modelsProject: String?
    /// The picker asks both when it appears and when the project resolves, which is one load.
    @ObservationIgnored private var loadingModelsProject: String?
    /// Only the latest `loadModels` may publish, so a slow load for a project no longer chosen
    /// can't overwrite the current one.
    @ObservationIgnored private var modelsLoad = 0
    @ObservationIgnored private var hasLoaded = false
    /// Only the latest `load` may publish, so a slow check can't overwrite a newer one.
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var isLoading = false

    init(cli: AndroidCLI = .shared) {
        self.cli = cli
        settings = .shared
        locate = { await cli.locate(refresh: $0) }
    }

    init(cli: AndroidCLIRunning, settings: AppSettings, locate: @escaping (_ refresh: Bool) async -> URL?) {
        self.cli = cli
        self.settings = settings
        self.locate = locate
    }

    var isSignedIn: Bool {
        if case .signedIn = availability { return true }
        return false
    }

    /// The remembered project when it is still ready, else the first one.
    var selectedProject: String? {
        get {
            let remembered = settings.remoteDeviceProjectID
            return projects.contains { $0 == remembered } ? remembered : projects.first
        }
        set {
            guard newValue != selectedProject else { return }
            settings.remoteDeviceProjectID = newValue
            clearModels()
        }
    }

    /// Loads once while signed in; otherwise checks again, since the user may have signed in since.
    func loadIfNeeded() async {
        guard !hasLoaded || !isSignedIn else { return }
        await load(refresh: false)
    }

    func load(refresh: Bool) async {
        guard refresh || !isLoading else { return }
        hasLoaded = true
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        availability = .loading
        defer { if generation == loadGeneration { isLoading = false } }
        guard let path = await locate(refresh), generation == loadGeneration else {
            guard generation == loadGeneration else { return }
            cliPath = nil
            availability = .cliMissing
            return
        }
        cliPath = path.path
        do {
            let status = try await cli.run(["auth", "status"])
            guard generation == loadGeneration else { return }
            guard let account = RemoteDeviceParsers.signedInAccount(status.output) else {
                availability = status.succeeded ? .signedOut : .failed(status.failureMessage)
                projects = []
                return
            }
            let listing = try await cli.run(["device", "remote", "projects"])
            guard generation == loadGeneration else { return }
            guard listing.succeeded else {
                availability = .projectsFailed(account: account, message: listing.failureMessage)
                projects = []
                return
            }
            projects = RemoteDeviceParsers.projects(listing.stdout)
            availability = .signedIn(account: account)
        } catch {
            guard generation == loadGeneration else { return }
            availability = .failed(error.localizedDescription)
            projects = []
        }
    }

    func loadModels(refresh: Bool = false) async {
        guard let project = selectedProject else { return }
        guard refresh || modelsProject != project || models.isEmpty else { return }
        guard refresh || loadingModelsProject != project else { return }
        modelsLoad += 1
        let load = modelsLoad
        isLoadingModels = true
        loadingModelsProject = project
        // Unstructured so the picker disappearing can't cancel it: a later call for this project
        // is turned away while it runs, and would otherwise be left with nothing to show.
        let outcome = await Task { [cli] in
            try await cli.run(["device", "remote", "models", "--project=\(project)"])
        }.result
        guard load == modelsLoad else { return }
        isLoadingModels = false
        loadingModelsProject = nil
        guard project == selectedProject else { return }
        switch outcome {
        case .success(let result) where result.succeeded:
            modelsError = nil
            models = RemoteDeviceParsers.models(result.stdout)
            modelsProject = project
        case .success(let result):
            modelsError = result.failureMessage
        case .failure(let error):
            modelsError = error.localizedDescription
        }
    }

    func signOut() async {
        _ = try? await cli.run(["auth", "logout"])
        clearModels()
        await load(refresh: false)
    }

    private func clearModels() {
        modelsLoad += 1
        models = []
        modelsProject = nil
        modelsError = nil
        isLoadingModels = false
        loadingModelsProject = nil
    }

    /// `auth login` may open a browser and wait on the terminal, so it runs in a terminal task.
    /// The account is checked again once it exits, and the task goes away if that finds it
    /// signed in. A failed login keeps the task so its error stays readable.
    func signIn() {
        guard let cliPath else { return }
        let commands = CLICommandHandler.shared
        if let earlier = settings.remoteDeviceSignInTaskID {
            commands.deleteTask(earlier)
            settings.remoteDeviceSignInTaskID = nil
        }
        guard let opened = openCommandTask(
            title: "Sign in to Device Streaming",
            command: "\(shellQuoted(cliPath)) auth login"
        ) else {
            Log.app.error("Couldn't sign in to Device Streaming: no Plume window is open")
            return
        }
        settings.remoteDeviceSignInTaskID = opened.taskID
        reloadWhenExited(opened.session, taskID: opened.taskID)
    }

    /// Opens a new task in the frontmost window whose terminal runs `command` from the home
    /// folder, then brings that window forward. Nil when no main window is open.
    private func openCommandTask(title: String, command: String) -> (taskID: UUID, session: TerminalSession)? {
        guard let registration = CLICommandHandler.shared.frontmostWindow else { return nil }
        let context = registration.context
        let ungrouped = TaskStore.listed(((try? context.fetch(FetchDescriptor<WorkTask>())) ?? []).filter { !$0.isArchived && $0.group == nil })
        let home = NSHomeDirectory()
        let (task, tab) = TaskStore.createTerminalTask(in: context, title: title, directory: home, siblings: ungrouped)
        // Created before the tab mounts, so the tab hosts this command instead of a bare shell.
        let session = SurfaceManager.shared.session(
            for: tab.id,
            options: TerminalSurfaceOptions(
                workingDirectory: home,
                envVars: LoginShellCommand.plumeEnvironment(taskID: task.id, tabID: tab.id),
                command: LoginShellCommand.wrap(command)
            )
        )
        registration.reveal(task.id)
        NSApp.activate()
        registration.window()?.makeKeyAndOrderFront(nil)
        return (task.id, session)
    }

    /// Also reloads when the tab closes before `auth login` exits, which never marks it exited.
    private func reloadWhenExited(_ session: TerminalSession, taskID: UUID) {
        let tabID = session.id
        withObservationTracking {
            _ = session.hasExited
            _ = SurfaceManager.shared.existingSession(for: tabID)
        } onChange: { [weak self, weak session] in
            Task { @MainActor [weak self, weak session] in
                guard let self else { return }
                let isOpen = session.map { SurfaceManager.shared.existingSession(for: tabID) === $0 } ?? false
                if let session, isOpen, !session.hasExited {
                    reloadWhenExited(session, taskID: taskID)
                    return
                }
                await load(refresh: true)
                guard isOpen, isSignedIn, settings.remoteDeviceSignInTaskID == taskID else { return }
                settings.remoteDeviceSignInTaskID = nil
                CLICommandHandler.shared.deleteTask(taskID)
            }
        }
    }
}
