import Foundation

/// Where the composer's model / effort / permission-mode controls read and
/// write, on either side of a tab's first message.
///
/// A tab has no session until `AgentLauncher` starts one, and the launch reads
/// `tab.model` / `tab.effort` / `tab.permissionMode`. So before launch the
/// controls are the tab's, and the value they write is what the launch uses;
/// after launch they are the session's, which owns the live conversation and
/// is corrected from the stream.
///
/// A tab that has chosen nothing still runs on *something*, so an unset
/// control displays the value the launch will resolve to rather than a blank.
/// Displaying a default never writes one: the tab stays unset until the user
/// picks, which is what keeps `--model` off the command line.
@MainActor
struct ComposerSettings {
    /// What each control falls back to when neither the session nor the tab
    /// has a value — the same resolution the launch performs.
    struct Defaults {
        var permissionMode: PermissionMode?
        var terminalPermissionMode: PermissionMode?
        var effort: AgentEffort
        var model: AgentModel?
        var followsClaudeCode = false
        /// The user's own `model` setting for Claude Code, as written.
        var claudeConfiguredModelID: String?
        var antigravityMode: AgentPermissionPreset?

        /// Reads the app's settings and, through them, the CLI's own.
        @MainActor
        static func resolved(task: WorkTask?, settings: AppSettings = .shared) -> Defaults {
            let pinned = settings.defaultClaudeModel.pinnedModel
            let configuredID = pinned == nil ? ClaudeCodeSettingsResolver.configuredModelID() : nil
            return Defaults(
                permissionMode: AgentLauncher.resolvedPermissionMode(
                    tab: nil,
                    task: task?.permissionMode,
                    appDefault: settings.resolvedDefaultPermissionMode
                ),
                terminalPermissionMode: AgentLauncher.resolvedPermissionMode(
                    tab: nil,
                    task: task?.permissionMode,
                    appDefault: settings.terminalDefaultPermissionMode
                ),
                effort: settings.defaultEffort,
                model: pinned ?? configuredID.flatMap(AgentModel.recognizing),
                followsClaudeCode: pinned == nil,
                claudeConfiguredModelID: configuredID,
                antigravityMode: settings.defaultAntigravityModePreset
            )
        }
    }

    private let session: (any AgentSession)?
    private let tab: TaskTab
    private let defaults: Defaults
    private let antigravityCatalogs: AntigravityCatalogStore
    private let claudeCatalogs: ClaudeModelCatalogStore

    init(
        session: (any AgentSession)?,
        tab: TaskTab,
        defaults: Defaults,
        antigravityCatalogs: AntigravityCatalogStore = .shared,
        claudeCatalogs: ClaudeModelCatalogStore = .shared
    ) {
        self.session = session
        self.tab = tab
        self.defaults = defaults
        self.antigravityCatalogs = antigravityCatalogs
        self.claudeCatalogs = claudeCatalogs
    }

    /// True while the displayed values are the tab's stored guess rather than
    /// a running conversation's own state.
    var isPreLaunch: Bool { session == nil }

    /// A provider defines the conversation protocol and can only be chosen
    /// before anything has started or been persisted for this tab.
    var canChangeProvider: Bool {
        session?.hasExited != false
            && AgentSessionManager.shared.existingSession(for: tab.id)?.hasExited != false
            && SurfaceManager.shared.existingSession(for: tab.id) == nil
            && !CodexTerminalMonitor.shared.isLaunching(tabID: tab.id)
            && tab.agentSessionID?.isEmpty != false
            && tab.sessionJSONLPath?.isEmpty != false
    }

    var model: AgentModel? {
        session?.model ?? models.first { $0.id == tab.modelRaw } ?? tab.model ?? defaultModel
    }
    var effort: AgentEffort {
        let selected = session?.effort ?? tab.effort
        switch provider {
        case .claudeCode:
            let running = session?.hasExited == false ? session?.effort : nil
            let shown = running ?? claudeLaunchEffort
            return shown.closest(in: claudeEffortLevels) ?? shown
        case .codex:
            if let selected, efforts.contains(selected) { return selected }
            return CodexCatalogStore.shared.defaultEffort(for: tab.id, modelID: model?.id)
                ?? selected ?? .medium
        case .antigravity:
            if let selected, efforts.contains(selected) { return selected }
            let fallback = AppSettings.resolvedEffort(defaults.effort, for: .antigravity)
            if efforts.contains(fallback) { return fallback }
            if let catalogDefault = (session as? AntigravitySession)?.catalogStore
                .defaultEffort(for: tab.id, workingDirectory: antigravityWorkingDirectory)
                ?? antigravityCatalogs.defaultEffort(for: tab.id, workingDirectory: antigravityWorkingDirectory),
               efforts.contains(catalogDefault) {
                return catalogDefault
            }
            if efforts.contains(.medium) { return .medium }
            return efforts.first ?? selected ?? .medium
        }
    }

    /// What a Claude Code launch passes as `--effort`, whatever the model
    /// takes. The CLI lowers it per model and applies the original again after
    /// a switch, while a level lowered here would stay lowered.
    ///
    /// An effort nobody picked only records what the last session ran at, so
    /// the tab follows the default instead.
    var claudeLaunchEffort: AgentEffort {
        (tab.isEffortUserChosen ? tab.effort : nil)
            ?? AppSettings.resolvedEffort(defaults.effort, for: .claudeCode)
    }

    private var claudeEffortLevels: [AgentEffort] {
        guard let model else { return provider.efforts }
        return claudeCatalog?.effortLevels(for: model) ?? model.presumedClaudeEfforts
    }

    var permissionMode: PermissionMode? {
        session.map(\.permissionMode) ?? tab.permissionMode
            ?? (tab.transport == .terminal ? defaults.terminalPermissionMode : defaults.permissionMode)
    }

    var tabID: UUID { tab.id }
    var provider: AgentProviderKind { tab.provider }
    var collaborationMode: CodexCollaborationMode {
        (session as? CodexSession)?.collaborationMode ?? tab.codexCollaborationMode
    }

    func setCollaborationMode(_ mode: CodexCollaborationMode) {
        tab.codexCollaborationMode = mode
        (session as? CodexSession)?.setCollaborationMode(mode)
    }
    var models: [AgentModel] {
        models(for: provider)
    }
    func models(for provider: AgentProviderKind) -> [AgentModel] {
        switch provider {
        case .claudeCode:
            return claudeCatalog?.models ?? provider.models
        case .codex:
            return CodexCatalogStore.shared.models(for: tab.id)
        case .antigravity:
            return (session as? AntigravitySession)?.availableModels
                ?? antigravityCatalogs.models(for: tab.id, workingDirectory: antigravityWorkingDirectory)
        }
    }

    /// The models the menu lists before "More", which the cycle covers too.
    func topLevelModels(for provider: AgentProviderKind) -> [AgentModel] {
        if provider == .claudeCode, let claudeCatalog { return claudeCatalog.currentModels }
        return ModelCycle.topLevel(models(for: provider))
    }

    private var workingDirectory: String? { TabDirectoryStore.shared.directory(for: tab) }
    private var antigravityWorkingDirectory: String {
        workingDirectory
            ?? tab.task.flatMap { TabDirectoryStore.shared.startingDirectory(for: tab, in: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
    }
    private var claudeCatalog: ClaudeModelCatalog? {
        (session as? HeadlessSession)?.modelCatalog
            ?? claudeCatalogs.catalogOrUserLevel(in: workingDirectory)
    }

    /// Read from the directory's catalog even while a session runs: a
    /// session's own settings reply names the model it is on, not the default.
    private var claudeStartingModel: ClaudeStartingModel? {
        ClaudeStartingModel.resolve(
            catalog: claudeCatalogs.catalogOrUserLevel(in: workingDirectory) ?? claudeCatalog,
            configuredID: defaults.claudeConfiguredModelID
        )
    }

    func refreshModels(installed: Set<AgentProviderKind>) async {
        let candidates = canChangeProvider ? Set(AgentProviderKind.allCases) : [provider]
        let providers = installed.intersection(candidates)
        async let claude: Void = refreshClaudeModels(ifInstalled: providers.contains(.claudeCode))
        async let codex: Void = refreshCodexModels(ifInstalled: providers.contains(.codex))
        async let antigravity: Void = refreshAntigravityModels(ifInstalled: providers.contains(.antigravity))
        _ = await (claude, codex, antigravity)
    }

    private func refreshClaudeModels(ifInstalled installed: Bool) async {
        guard installed else { return }
        if let workingDirectory {
            let listsOwnModels = (session as? HeadlessSession)?.modelCatalog != nil
            await claudeCatalogs.refresh(in: workingDirectory, maximumAge: listsOwnModels ? .seconds(60) : .zero)
        }
        if claudeCatalogs.catalog(in: workingDirectory) == nil {
            await claudeCatalogs.refreshUserLevel(maximumAge: .seconds(60))
        }
    }

    private func refreshCodexModels(ifInstalled installed: Bool) async {
        guard installed, !(session is CodexSession) else { return }
        let directory = workingDirectory
        let values = await CodexCatalogStore.shared.discoverModels(workingDirectory: directory)
        guard directory == workingDirectory,
              AgentSessionManager.shared.existingSession(for: tab.id)?.hasExited != false else { return }
        CodexCatalogStore.shared.forgetModels(tabID: tab.id)
        if let values { CodexCatalogStore.shared.replaceModels(tabID: tab.id, values: values) }
    }

    private func refreshAntigravityModels(ifInstalled installed: Bool) async {
        guard installed, !(session is AntigravitySession) else { return }
        await antigravityCatalogs.refresh(in: antigravityWorkingDirectory)
    }
    /// False for a Claude model that has no effort levels.
    var takesEffort: Bool { provider != .claudeCode || !claudeEffortLevels.isEmpty }

    var efforts: [AgentEffort] {
        switch provider {
        case .claudeCode:
            return claudeEffortLevels
        case .codex:
            return CodexCatalogStore.shared.efforts(for: tab.id, modelID: model?.id)
        case .antigravity:
            return (session as? AntigravitySession)?.availableEfforts
                ?? antigravityCatalogs.efforts(for: tab.id, workingDirectory: antigravityWorkingDirectory)
        }
    }
    var permissionPresets: [AgentPermissionPreset] {
        switch provider {
        case .claudeCode:
            return PermissionMode.offered(showsBypassPermissions: AppSettings.shared.showsBypassPermissions)
                .map { AgentPermissionPreset(id: $0.rawValue, label: $0.label) }
        case .codex:
            return AgentPermissionPreset.offeredCodexProfiles(
                CodexCatalogStore.shared.profiles(for: tab.id),
                showsFullAccess: AppSettings.shared.showsCodexFullAccess
            )
        case .antigravity:
            return (session as? AntigravitySession)?.availableModes
                ?? antigravityCatalogs.modes(for: tab.id, workingDirectory: antigravityWorkingDirectory)
        }
    }
    var permissionPreset: AgentPermissionPreset? {
        switch provider {
        case .claudeCode:
            return permissionMode.map { .init(id: $0.rawValue, label: $0.label) }
        case .codex:
            return CodexCatalogStore.shared.resolvedProfile(
                for: tab.id,
                requestedID: tab.permissionModeRaw
            )
        case .antigravity:
            if let live = (session as? AntigravitySession)?.currentModePreset {
                return live
            }
            if let raw = tab.permissionModeRaw, !raw.isEmpty {
                return permissionPresets.first(where: { $0.id == raw })
                    ?? AgentPermissionPreset(id: raw, label: raw)
            }
            let hasResumeID = tab.agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            if !tab.isChildSession, !hasResumeID, let configured = defaults.antigravityMode {
                return permissionPresets.first(where: { $0.id == configured.id })
                    ?? configured
            }
            let catalogDefault = (session as? AntigravitySession)?.catalogStore
                .defaultMode(for: tab.id, workingDirectory: antigravityWorkingDirectory)
                ?? antigravityCatalogs.defaultMode(for: tab.id, workingDirectory: antigravityWorkingDirectory)
            return catalogDefault ?? permissionPresets.first ?? .antigravityDefault
        }
    }

    /// Nil outside plan mode, and when plan mode runs `model` itself.
    var planModel: AgentModel? {
        guard provider == .claudeCode, permissionMode == .plan, let model else { return nil }
        let headless = session as? HeadlessSession
        return PlanModeModel.differing(
            runs: model,
            requestedID: headless?.requestedModelID ?? tab.model?.id ?? defaultRequestedID,
            observed: headless?.observedPlanModel
        )
    }

    private var defaultRequestedID: String? {
        defaults.followsClaudeCode ? claudeStartingModel?.token : defaultModel?.id
    }

    /// True when the displayed value is a resolved default rather than a
    /// choice, so a control can label it as one.
    var isModelDefaulted: Bool { session?.model == nil && tab.model == nil }

    /// What a launch passing no `--model` lands on, for the menu's Default
    /// item to name.
    var defaultModel: AgentModel? {
        defaultModel(for: provider)
    }
    func defaultModel(for provider: AgentProviderKind) -> AgentModel? {
        switch provider {
        case .claudeCode:
            if defaults.followsClaudeCode, let model = claudeStartingModel?.model { return model }
            return defaults.model.map { claudeCatalog?.labeled($0) ?? $0 }
        case .codex:
            return CodexCatalogStore.shared.defaultModel(for: tab.id)
        case .antigravity:
            if let session = session as? AntigravitySession {
                if session.catalogStore.catalog(for: tab.id, workingDirectory: antigravityWorkingDirectory) != nil {
                    return session.catalogStore.defaultModel(for: tab.id, workingDirectory: antigravityWorkingDirectory)
                        ?? session.availableModels.first
                }
                if antigravityCatalogs.catalog(for: tab.id, workingDirectory: antigravityWorkingDirectory) != nil {
                    return antigravityCatalogs.defaultModel(for: tab.id, workingDirectory: antigravityWorkingDirectory)
                        ?? session.availableModels.first
                }
                return session.availableModels.first
                    ?? antigravityCatalogs.defaultModel(for: tab.id, workingDirectory: antigravityWorkingDirectory)
            }
            return antigravityCatalogs.defaultModel(for: tab.id, workingDirectory: antigravityWorkingDirectory)
        }
    }

    /// Mode and model are both corrected by the `init` event, so until it
    /// lands the displayed pair is a guess: the tab's snapshot before launch,
    /// and the value the launch asked for until the CLI answers. Effort is
    /// excluded — nothing ever reports it back, so it would never confirm.
    ///
    /// Surfaced only in the controls' help. Dimming them read as disabled,
    /// and a resumed session reports nothing until its first turn.
    var isModeAndModelUnconfirmed: Bool {
        session?.hasReportedModeAndModel != true
    }

    func modeAndModelHelp(_ label: String) -> String {
        isModeAndModelUnconfirmed ? "\(label) (not yet confirmed by \(provider.displayName))" : label
    }

    func setModel(_ model: AgentModel) {
        tab.model = model
        tab.isModelUserChosen = true
        session?.setModel(model)
    }

    /// Moves to the next top-level model of the current provider, in the menu's order.
    /// From a model under "More", goes to the first top-level model.
    @discardableResult
    func cycleModel() -> Bool {
        let resolvedIDs = provider == .codex ? [:] : claudeCatalog?.resolvedIDs ?? [:]
        guard let next = ModelCycle.nextModel(in: topLevelModels(for: provider), after: model, resolvedIDs: resolvedIDs)
        else { return false }
        setModel(next)
        return true
    }

    /// Moves to the next installed provider, on its default model. Only
    /// before the conversation starts, like the menu.
    @discardableResult
    func cycleProvider(installed: Set<AgentProviderKind>) -> Bool {
        guard canChangeProvider else { return false }
        let offered = AgentProviderKind.allCases.filter { installed.contains($0) }
        guard let next = ModelCycle.nextProvider(in: offered, after: provider) else { return false }
        return clearModel(for: next)
    }

    /// Selects a model and its provider as one pre-launch choice.
    @discardableResult
    func setModel(_ model: AgentModel, provider: AgentProviderKind) -> Bool {
        let changesProvider = provider != tab.provider
        guard setProvider(provider) else { return false }
        if changesProvider {
            tab.model = model
            tab.isModelUserChosen = true
        } else {
            setModel(model)
        }
        return true
    }

    /// Changes the protocol used for a conversation that has not started.
    /// Provider-specific launch settings cannot safely cross that boundary.
    @discardableResult
    func setProvider(_ provider: AgentProviderKind) -> Bool {
        guard provider != tab.provider else { return true }
        guard canChangeProvider else { return false }

        if let session = AgentSessionManager.shared.existingSession(for: tab.id) {
            // Before the provider changes: what the old one never answered goes
            // back in the composer, for the user to send to the new one.
            if session.queuedMessages.isEmpty, (session as? HeadlessSession)?.unansweredMessages.isEmpty != false {
                AgentSessionManager.shared.closeSession(for: tab.id)
            } else {
                TaskStore.startNewChat(tab)
            }
        }
        antigravityCatalogs.forget(tabID: tab.id)
        // Another provider has its own quota.
        QuotaWatchCoordinator.shared.unwatch(tab)
        tab.provider = provider
        tab.transport = provider.resolvedTransport(preferring: tab.transport)
        tab.model = nil
        tab.isModelUserChosen = false
        tab.effort = nil
        tab.isEffortUserChosen = false
        tab.permissionModeRaw = nil
        tab.codexCollaborationMode = provider == .codex ? AppSettings.shared.defaultCodexCollaborationMode : .default
        UntrustedDirectoryStore.shared.clear(tabID: tab.id)
        return true
    }

    /// Chooses this provider while leaving model resolution to its CLI.
    @discardableResult
    func clearModel(for provider: AgentProviderKind) -> Bool {
        let changesProvider = provider != tab.provider
        guard setProvider(provider) else { return false }
        if changesProvider {
            tab.model = nil
            tab.isModelUserChosen = false
        } else {
            clearModel()
        }
        return true
    }

    /// Returns the tab to running on whatever the CLI resolves for itself, so
    /// no `--model` reaches the command line. A running session cannot be
    /// un-pinned — it is already on some model — so it is switched to the
    /// resolved default instead.
    func clearModel() {
        tab.model = nil
        tab.isModelUserChosen = false
        if defaults.followsClaudeCode, let headless = session as? HeadlessSession {
            headless.setDefaultModel(token: claudeStartingModel?.token ?? "default")
        } else if let session, let fallback = defaultModel {
            if let headless = session as? HeadlessSession {
                headless.setModel(fallback, isUserChosen: false)
            } else {
                session.setModel(fallback)
            }
        }
    }

    func setEffort(_ effort: AgentEffort) {
        tab.effort = effort
        tab.isEffortUserChosen = true
        session?.setEffort(effort)
    }

    /// Picks the level a typed `/effort <level>` names, so a relaunch passes
    /// it. False for any other text, and for a tab that isn't headless Claude
    /// Code, which the caller sends as typed.
    func runEffortCommand(_ text: String) -> Bool {
        guard provider == .claudeCode, tab.transport == .headless,
              let effort = ModelEffortCommand.claudeEffort(in: text) else { return false }
        setEffort(effort)
        return true
    }

    func setPermissionMode(_ mode: PermissionMode) {
        tab.permissionMode = mode
        session?.setPermissionMode(mode)
    }

    func setPermissionPreset(_ preset: AgentPermissionPreset) {
        LastNonPlanModeStore.shared.remember(preset, forTab: tab.id)
        tab.permissionPreset = preset
        if provider == .claudeCode, let mode = PermissionMode(rawValue: preset.id) {
            session?.setPermissionMode(mode)
        } else if let session = session as? CodexSession {
            session.setPermissionProfile(preset)
        } else if let session = session as? AntigravitySession {
            session.setPermissionPreset(preset)
        }
    }
}
