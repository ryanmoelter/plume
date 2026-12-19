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
        var effort: AgentEffort
        var model: AgentModel?
        var followsClaudeCode = false

        /// Reads the app's settings and, through them, the CLI's own.
        @MainActor
        static func resolved(task: WorkTask?) -> Defaults {
            let settings = AppSettings.shared
            return Defaults(
                permissionMode: AgentLauncher.resolvedPermissionMode(
                    tab: nil,
                    task: task?.permissionMode,
                    appDefault: settings.resolvedDefaultPermissionMode
                ),
                effort: settings.defaultEffort,
                model: settings.resolvedDefaultModel,
                followsClaudeCode: settings.defaultClaudeModel == .followClaudeCode
            )
        }
    }

    private let session: (any AgentSession)?
    private let tab: TaskTab
    private let defaults: Defaults

    init(session: (any AgentSession)?, tab: TaskTab, defaults: Defaults) {
        self.session = session
        self.tab = tab
        self.defaults = defaults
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
        guard provider == .codex else { return selected ?? defaults.effort }
        if let selected, efforts.contains(selected) { return selected }
        return CodexCatalogStore.shared.defaultEffort(for: tab.id, modelID: model?.id)
            ?? selected ?? .medium
    }
    var permissionMode: PermissionMode? {
        session.map(\.permissionMode) ?? tab.permissionMode ?? defaults.permissionMode
    }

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
        if provider == .codex { return CodexCatalogStore.shared.models(for: tab.id) }
        return claudeCatalog?.models ?? provider.models
    }

    private var workingDirectory: String? { TabDirectoryStore.shared.directory(for: tab) }
    private var claudeCatalog: ClaudeModelCatalog? {
        (session as? HeadlessSession)?.modelCatalog
            ?? ClaudeModelCatalogStore.shared.catalog(in: workingDirectory)
    }

    func refreshModels(installed: Set<AgentProviderKind>) async {
        let providers = installed.intersection(canChangeProvider ? [.claudeCode, .codex] : [provider])
        async let claude: Void = refreshClaudeModels(ifInstalled: providers.contains(.claudeCode))
        async let codex: Void = refreshCodexModels(ifInstalled: providers.contains(.codex))
        _ = await (claude, codex)
    }

    private func refreshClaudeModels(ifInstalled installed: Bool) async {
        guard installed, (session as? HeadlessSession)?.modelCatalog == nil,
              let workingDirectory else { return }
        await ClaudeModelCatalogStore.shared.refresh(in: workingDirectory)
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
    var efforts: [AgentEffort] {
        provider == .codex
            ? CodexCatalogStore.shared.efforts(for: tab.id, modelID: model?.id)
            : provider.efforts
    }
    var permissionPresets: [AgentPermissionPreset] {
        if provider == .codex {
            return AgentPermissionPreset.offeredCodexProfiles(CodexCatalogStore.shared.profiles(for: tab.id),
                showsFullAccess: AppSettings.shared.showsCodexFullAccess)
        }
        return PermissionMode.offered(showsBypassPermissions: AppSettings.shared.showsBypassPermissions)
            .map { AgentPermissionPreset(id: $0.rawValue, label: $0.label) }
    }
    var permissionPreset: AgentPermissionPreset? {
        if provider == .claudeCode {
            return permissionMode.map { .init(id: $0.rawValue, label: $0.label) }
        }
        return CodexCatalogStore.shared.resolvedProfile(
            for: tab.id,
            requestedID: tab.permissionModeRaw
        )
    }

    /// Nil outside plan mode, and when plan mode runs `model` itself.
    var planModel: AgentModel? {
        guard provider == .claudeCode, permissionMode == .plan, let model else { return nil }
        let headless = session as? HeadlessSession
        return PlanModeModel.differing(
            runs: model,
            requestedID: headless?.requestedModelID ?? tab.model?.id ?? defaultModel?.id,
            observed: headless?.observedPlanModel
        )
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
        if provider == .codex { return CodexCatalogStore.shared.defaultModel(for: tab.id) }
        if defaults.followsClaudeCode, let model = claudeCatalog?.defaultModel { return model }
        return defaults.model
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
        guard let next = ModelCycle.nextModel(in: ModelCycle.topLevel(models), after: model, resolvedIDs: resolvedIDs)
        else { return false }
        setModel(next)
        return true
    }

    /// Moves to the next installed provider, on its default model. Only
    /// before the conversation starts, like the menu.
    @discardableResult
    func cycleProvider(installed: Set<AgentProviderKind>) -> Bool {
        guard canChangeProvider else { return false }
        let offered = [AgentProviderKind.claudeCode, .codex].filter { installed.contains($0) }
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

        if AgentSessionManager.shared.existingSession(for: tab.id)?.hasExited == true {
            AgentSessionManager.shared.closeSession(for: tab.id)
        }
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
            headless.setDefaultModel()
        } else if let session, let fallback = defaultModel {
            session.setModel(fallback)
        }
    }

    func setEffort(_ effort: AgentEffort) {
        tab.effort = effort
        tab.isEffortUserChosen = true
        session?.setEffort(effort)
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
        }
    }
}
