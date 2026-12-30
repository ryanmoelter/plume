import Foundation
import Observation

/// Models, thought levels, and modes advertised by an `agy acp` server.
nonisolated struct AntigravityCatalog: Sendable, Equatable {
    let models: [AgentModel]
    let defaultModel: AgentModel?
    let efforts: [AgentEffort]
    let defaultEffort: AgentEffort?
    let modes: [AgentPermissionPreset]
    let defaultMode: AgentPermissionPreset?

    init(
        models: [AgentModel],
        defaultModel: AgentModel?,
        efforts: [AgentEffort],
        defaultEffort: AgentEffort?,
        modes: [AgentPermissionPreset],
        defaultMode: AgentPermissionPreset?
    ) {
        self.models = models
        self.defaultModel = defaultModel
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.modes = modes
        self.defaultMode = defaultMode
    }

    init?(configuration: ACPRPC.SessionConfiguration, capturesDefaults: Bool = true) {
        var parsedModels: [AgentModel] = []
        var parsedDefaultModel: AgentModel?
        if let modelOption = configuration.configOption(category: "model", fallbackIDs: ["model"]) {
            parsedModels = modelOption.options
                .filter { !$0.value.isEmpty }
                .map { AgentModel(id: $0.value, label: $0.name) }
            if capturesDefaults, let current = modelOption.currentValue {
                parsedDefaultModel = parsedModels.first(where: { $0.id == current })
                    ?? AgentModel.recognizing(current, provider: .antigravity)
            }
        } else if let modelsState = configuration.models {
            parsedModels = modelsState.availableModels.map { AgentModel(id: $0.modelID, label: $0.name) }
            if capturesDefaults, let current = modelsState.currentModelID {
                parsedDefaultModel = parsedModels.first(where: { $0.id == current })
                    ?? AgentModel.recognizing(current, provider: .antigravity)
            }
        }

        var parsedEfforts: [AgentEffort] = []
        var parsedDefaultEffort: AgentEffort?
        if let effortOption = configuration.configOption(
            category: "thought_level",
            fallbackIDs: ["thought_level", "effort", "reasoning_effort"]
        ) {
            parsedEfforts = effortOption.options.compactMap { AgentEffort.recognizing($0.value) }
            if capturesDefaults, let current = effortOption.currentValue {
                parsedDefaultEffort = parsedEfforts.first(where: { $0.rawValue == current })
                    ?? AgentEffort.recognizing(current)
            }
        }

        var parsedModes: [AgentPermissionPreset] = []
        var parsedDefaultMode: AgentPermissionPreset?
        if let modeOption = configuration.configOption(category: "mode", fallbackIDs: ["mode"]) {
            parsedModes = modeOption.options
                .filter { !$0.value.isEmpty }
                .map { AgentPermissionPreset(id: $0.value, label: $0.name) }
            if capturesDefaults,
               let current = modeOption.currentValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !current.isEmpty {
                parsedDefaultMode = parsedModes.first(where: { $0.id == current })
                    ?? AgentPermissionPreset(id: current, label: current)
            }
        } else if let modesState = configuration.modes {
            parsedModes = modesState.availableModes.map { AgentPermissionPreset(id: $0.id, label: $0.name) }
            if capturesDefaults,
               let current = modesState.currentModeID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !current.isEmpty {
                parsedDefaultMode = parsedModes.first(where: { $0.id == current })
                    ?? AgentPermissionPreset(id: current, label: current)
            }
        }

        guard !parsedModels.isEmpty || parsedDefaultModel != nil
            || !parsedEfforts.isEmpty || parsedDefaultEffort != nil
            || !parsedModes.isEmpty || parsedDefaultMode != nil
        else {
            return nil
        }

        self.models = parsedModels
        self.defaultModel = parsedDefaultModel
        self.efforts = parsedEfforts
        self.defaultEffort = parsedDefaultEffort
        self.modes = parsedModes
        self.defaultMode = parsedDefaultMode
    }

    fileprivate func mergingMissingCategories(from existing: AntigravityCatalog?) -> AntigravityCatalog {
        guard let existing else { return self }
        let resolvedDefaultModel = defaultModel ?? existing.defaultModel.flatMap { def in
            models.isEmpty || models.contains(where: { $0.id == def.id }) ? def : nil
        }
        let resolvedDefaultEffort = defaultEffort ?? existing.defaultEffort.flatMap { def in
            efforts.isEmpty || efforts.contains(def) ? def : nil
        }
        let resolvedDefaultMode = defaultMode ?? existing.defaultMode.flatMap { def in
            modes.isEmpty || modes.contains(where: { $0.id == def.id }) ? def : nil
        }
        return AntigravityCatalog(
            models: !models.isEmpty ? models : existing.models,
            defaultModel: resolvedDefaultModel,
            efforts: !efforts.isEmpty ? efforts : existing.efforts,
            defaultEffort: resolvedDefaultEffort,
            modes: !modes.isEmpty ? modes : existing.modes,
            defaultMode: resolvedDefaultMode
        )
    }
}

/// Caches live per-tab and pre-launch per-directory Antigravity catalogs so the
/// composer can offer `agy acp`'s real models, efforts, and modes before a tab
/// sends its first message.
@MainActor
@Observable
final class AntigravityCatalogStore {
    static let shared = AntigravityCatalogStore()

    private var tabCatalogs: [UUID: AntigravityCatalog] = [:]
    private var directoryCatalogs: [String: AntigravityCatalog] = [:]
    @ObservationIgnored private var pending: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var failedProbes: [String: Date] = [:]
    @ObservationIgnored private let clientFactory: @MainActor () -> ACPClient?
    @ObservationIgnored private let probeDeadline: @MainActor () async throws -> Void
    @ObservationIgnored private let failureCooldown: TimeInterval
    @ObservationIgnored private let now: () -> Date

    init(
        clientFactory: @escaping @MainActor () -> ACPClient? = { .makeProbeClient() },
        probeDeadline: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(3)) },
        failureCooldown: TimeInterval = 45,
        now: @escaping () -> Date = Date.init
    ) {
        self.clientFactory = clientFactory
        self.probeDeadline = probeDeadline
        self.failureCooldown = failureCooldown
        self.now = now
    }

    func catalog(for tabID: UUID, workingDirectory: String? = nil) -> AntigravityCatalog? {
        tabCatalogs[tabID] ?? workingDirectory.flatMap { directoryCatalogs[$0] }
    }

    func models(for tabID: UUID, workingDirectory: String? = nil) -> [AgentModel] {
        if let models = tabCatalogs[tabID]?.models, !models.isEmpty {
            return models
        }
        if let workingDirectory, let models = directoryCatalogs[workingDirectory]?.models, !models.isEmpty {
            return models
        }
        return AgentModel.antigravitySelectable
    }

    func defaultModel(for tabID: UUID, workingDirectory: String? = nil) -> AgentModel? {
        if let tabCatalog = tabCatalogs[tabID] {
            if let defaultModel = tabCatalog.defaultModel {
                return defaultModel
            }
            if let workingDirectory,
               let dirDefault = directoryCatalogs[workingDirectory]?.defaultModel,
               tabCatalog.models.isEmpty || tabCatalog.models.contains(where: { $0.id == dirDefault.id }) {
                return dirDefault
            }
            if !tabCatalog.models.isEmpty {
                return tabCatalog.models.first
            }
        }
        if let workingDirectory,
           let dirCatalog = directoryCatalogs[workingDirectory],
           !dirCatalog.models.isEmpty || dirCatalog.defaultModel != nil {
            return dirCatalog.defaultModel ?? dirCatalog.models.first
        }
        return models(for: tabID, workingDirectory: workingDirectory).first
    }

    func efforts(for tabID: UUID, workingDirectory: String? = nil) -> [AgentEffort] {
        if let efforts = tabCatalogs[tabID]?.efforts, !efforts.isEmpty {
            return efforts
        }
        if let workingDirectory, let efforts = directoryCatalogs[workingDirectory]?.efforts, !efforts.isEmpty {
            return efforts
        }
        return AgentProviderKind.antigravity.efforts
    }

    func defaultEffort(for tabID: UUID, workingDirectory: String? = nil) -> AgentEffort? {
        if let tabCatalog = tabCatalogs[tabID] {
            if let defaultEffort = tabCatalog.defaultEffort {
                return defaultEffort
            }
            if let workingDirectory,
               let dirDefault = directoryCatalogs[workingDirectory]?.defaultEffort,
               tabCatalog.efforts.isEmpty || tabCatalog.efforts.contains(dirDefault) {
                return dirDefault
            }
            if !tabCatalog.efforts.isEmpty {
                return nil
            }
        }
        if let workingDirectory,
           let dirCatalog = directoryCatalogs[workingDirectory],
           !dirCatalog.efforts.isEmpty || dirCatalog.defaultEffort != nil {
            return dirCatalog.defaultEffort
        }
        return nil
    }

    func modes(for tabID: UUID, workingDirectory: String? = nil) -> [AgentPermissionPreset] {
        if let modes = tabCatalogs[tabID]?.modes, !modes.isEmpty {
            return modes
        }
        if let workingDirectory, let modes = directoryCatalogs[workingDirectory]?.modes, !modes.isEmpty {
            return modes
        }
        return AgentProviderKind.antigravity.permissionPresets
    }

    func defaultMode(for tabID: UUID, workingDirectory: String? = nil) -> AgentPermissionPreset? {
        if let tabCatalog = tabCatalogs[tabID] {
            if let defaultMode = tabCatalog.defaultMode {
                return defaultMode
            }
            if let workingDirectory,
               let dirDefault = directoryCatalogs[workingDirectory]?.defaultMode,
               tabCatalog.modes.isEmpty || tabCatalog.modes.contains(where: { $0.id == dirDefault.id }) {
                return dirDefault
            }
            if !tabCatalog.modes.isEmpty {
                return nil
            }
        }
        if let workingDirectory,
           let dirCatalog = directoryCatalogs[workingDirectory],
           !dirCatalog.modes.isEmpty || dirCatalog.defaultMode != nil {
            return dirCatalog.defaultMode
        }
        return nil
    }

    func model(for tabID: UUID, workingDirectory: String? = nil, id: String) -> AgentModel? {
        models(for: tabID, workingDirectory: workingDirectory).first {
            $0.id.caseInsensitiveCompare(id) == .orderedSame
        }
    }

    func replace(
        tabID: UUID,
        workingDirectory: String? = nil,
        configuration: ACPRPC.SessionConfiguration,
        capturesDefaults: Bool = true
    ) {
        guard let incoming = AntigravityCatalog(
            configuration: configuration,
            capturesDefaults: capturesDefaults
        ) else { return }
        let existingTab = tabCatalogs[tabID]
            ?? workingDirectory.flatMap { !$0.isEmpty ? directoryCatalogs[$0] : nil }
        tabCatalogs[tabID] = incoming.mergingMissingCategories(from: existingTab)
        if let workingDirectory, !workingDirectory.isEmpty {
            directoryCatalogs[workingDirectory] = incoming.mergingMissingCategories(
                from: directoryCatalogs[workingDirectory]
            )
            failedProbes.removeValue(forKey: workingDirectory)
        }
    }

    func refresh(in directory: String, force: Bool = false) async {
        guard !directory.isEmpty else { return }
        if let existing = pending[directory] {
            await existing.value
            return
        }
        if !force {
            if directoryCatalogs[directory] != nil {
                return
            }
            if let failedAt = failedProbes[directory],
               now().timeIntervalSince(failedAt) < failureCooldown {
                return
            }
        }
        let task = Task {
            defer { pending[directory] = nil }
            if let discovered = await probeCatalog(in: directory) {
                directoryCatalogs[directory] = discovered
                failedProbes.removeValue(forKey: directory)
            } else {
                failedProbes[directory] = now()
            }
        }
        pending[directory] = task
        await task.value
    }

    func forget(tabID: UUID) {
        tabCatalogs[tabID] = nil
    }

    private func probeCatalog(in directory: String) async -> AntigravityCatalog? {
        guard let client = clientFactory() else { return nil }
        let timeoutTask = Task { @MainActor [probeDeadline] in
            do {
                try await probeDeadline()
                client.stop()
            } catch {}
        }
        defer {
            timeoutTask.cancel()
            client.stop()
        }
        do {
            try client.start(
                workingDirectory: directory,
                environment: LoginShellCommand.sharedPlumeEnvironment()
            )
            _ = try await client.request(
                "initialize",
                params: ACPRPC.initializeParams(
                    clientName: "plume",
                    clientTitle: AppIdentity.displayName
                )
            )
            let sessionResult = try await client.request(
                "session/new",
                params: ACPRPC.sessionNewParams(cwd: directory)
            )
            return AntigravityCatalog(configuration: ACPRPC.SessionConfiguration(json: sessionResult))
        } catch {
            return nil
        }
    }
}
