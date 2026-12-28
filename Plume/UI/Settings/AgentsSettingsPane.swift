import SwiftUI

struct AgentsSettingsPane: View {
    @State private var settings = AppSettings.shared
    @State private var agentUpdates = AgentCLIUpdates.shared

    private var readsClaudeUsage: Binding<Bool> {
        Binding(
            get: { settings.readsClaudeUsage },
            set: { ClaudeUsagePoller.shared.setEnabled($0) }
        )
    }

    private var defaultEffortBinding: Binding<AgentEffort> {
        Binding(
            get: { settings.resolvedDefaultEffort(for: settings.defaultProvider) },
            set: { settings.defaultEffort = $0 }
        )
    }

    private var displayedProviders: Set<AgentProviderKind>? {
        AgentCLIAvailability.shared.providers.map { AgentCLIInstallation.displayedProviders($0) }
    }

    var body: some View {
        Form {
            Section("Agent accounts") {
                ForEach(AgentProviderKind.allCases) { provider in
                    agentAccountRow(for: provider)
                }
                Button(
                    agentUpdates.isChecking ? "Checking for Updates…" : "Check for Updates",
                    action: agentUpdates.refresh
                )
                .plumeID("settings-agent-cli-refresh", invoke: agentUpdates.refresh)
                .disabled(agentUpdates.isChecking)
            }

            Section("Defaults") {
                Picker("New agent tabs run", selection: $settings.defaultProvider) {
                    ForEach(AgentProviderKind.allCases) { provider in
                        Label {
                            Text(provider.menuDisplayName)
                        } icon: {
                            AgentProviderIcon(provider: provider)
                        }
                        .tag(provider)
                    }
                }
                .plumeID(
                    AccessibilityID.settingsDefaultProviderPicker,
                    value: settings.defaultProvider.rawValue,
                    setValue: { raw in
                        guard let provider = AgentProviderKind(rawValue: raw) else { return }
                        settings.defaultProvider = provider
                    }
                )

                if settings.defaultProvider.supportedTransports.count > 1 {
                    Picker("New agent tabs use", selection: $settings.defaultAgentTransport) {
                        Text("Pretty").tag(AgentTransport.headless)
                        Text("Terminal (TUI)").tag(AgentTransport.terminal)
                    }
                    .pickerStyle(.radioGroup)
                }

                Picker("New agent tabs think at", selection: defaultEffortBinding) {
                    ForEach(settings.defaultProvider.efforts) { effort in
                        Text(effort.label).tag(effort)
                    }
                }
            }

            if isInstalled(.claudeCode) {
                Section(AgentProviderKind.claudeCode.displayName) {
                    Picker("New tabs start in", selection: $settings.defaultPermissionMode) {
                        ForEach(PermissionModeDefault.offered(showsBypassPermissions: settings.showsBypassPermissions)) { mode in
                            Text(label(for: mode)).tag(mode)
                        }
                    }
                    Picker("New tabs use", selection: $settings.defaultClaudeModel) {
                        ForEach(ClaudeModelDefault.offered(including: settings.defaultClaudeModel)) { option in
                            Text(label(for: option)).tag(option)
                        }
                    }
                    .plumeID(
                        AccessibilityID.settingsDefaultClaudeModelPicker,
                        label: label(for: settings.defaultClaudeModel),
                        value: settings.defaultClaudeModel.rawValue,
                        setValue: { settings.defaultClaudeModel = ClaudeModelDefault(rawValue: $0) }
                    )
                    .task { await ClaudeModelCatalogStore.shared.refreshUserLevel() }
                    Toggle("Show bypass permissions", isOn: $settings.showsBypassPermissions)
                    Picker("Deliver queued messages", selection: $settings.queuedMessageDelivery) {
                        Text("At the end of the turn").tag(QueuedMessageDelivery.endOfTurn)
                        Text("After the current tool call (sooner)").tag(QueuedMessageDelivery.afterToolCall)
                    }
                    .plumeID(
                        AccessibilityID.queuedMessageDeliveryPicker,
                        value: settings.queuedMessageDelivery.rawValue,
                        setValue: { raw in
                            guard let delivery = QueuedMessageDelivery(rawValue: raw) else { return }
                            settings.queuedMessageDelivery = delivery
                        }
                    )
                    Picker("Remote Control for new sessions", selection: $settings.newSessionRemoteControl) {
                        Text(followClaudeCodeRemoteControlLabel).tag(NewSessionRemoteControl.followClaudeCode)
                        Text("On").tag(NewSessionRemoteControl.on)
                        Text("Off").tag(NewSessionRemoteControl.off)
                    }
                    .plumeID(
                        AccessibilityID.settingsRemoteControlForNewSessionsPicker,
                        value: settings.newSessionRemoteControl.rawValue,
                        setValue: { raw in
                            guard let choice = NewSessionRemoteControl(rawValue: raw) else { return }
                            settings.newSessionRemoteControl = choice
                        }
                    )
                    Toggle(isOn: $settings.autoContinuesStoppedReplies) {
                        Text("Continue replies that stop early")
                        Text("Claude continues the reply after a few seconds, without waiting for you. If Plume quit mid-reply, this applies only to a reply active in the last 30 minutes.")
                    }
                    .plumeID(
                        AccessibilityID.settingsAutoContinuesStoppedRepliesToggle,
                        value: settings.autoContinuesStoppedReplies ? "on" : "off",
                        invoke: { settings.autoContinuesStoppedReplies.toggle() }
                    )
                    Toggle("Always show credit and Fable quota", isOn: $settings.alwaysShowsCreditAndFableQuota)
                        .plumeID(
                            AccessibilityID.settingsAlwaysShowsCreditAndFableQuotaToggle,
                            value: settings.alwaysShowsCreditAndFableQuota ? "on" : "off",
                            invoke: { settings.alwaysShowsCreditAndFableQuota.toggle() }
                        )
                        .disabled(!settings.readsClaudeUsage)
                    Toggle("Check credit and Fable usage with Claude Code", isOn: readsClaudeUsage)
                        .plumeID(
                            AccessibilityID.settingsReadsClaudeUsageToggle,
                            value: settings.readsClaudeUsage ? "on" : "off",
                            invoke: { readsClaudeUsage.wrappedValue.toggle() }
                        )
                    TranscriptRetentionRow()
                }
            }

            if isInstalled(.claudeCode) {
                BundledSkillsSection()
            }

            if isInstalled(.codex) {
                Section("Codex") {
                    Picker("New tabs start in", selection: $settings.defaultCodexCollaborationMode) {
                        ForEach(CodexCollaborationMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    Picker("Permissions", selection: $settings.defaultCodexPermissionProfileRaw) {
                        ForEach(AgentPermissionPreset.offeredCodexProfiles(AgentPermissionPreset.codexPresets, showsFullAccess: settings.showsCodexFullAccess)) { profile in
                            Text(profile.label).tag(profile.id)
                        }
                    }
                    Toggle("Show full access", isOn: $settings.showsCodexFullAccess)
                }
            }

            if isInstalled(.antigravity) {
                Section {
                    Picker("New tabs start in", selection: $settings.defaultAntigravityModeRaw) {
                        ForEach(AgentPermissionPreset.antigravityPresets) { mode in
                            Text(mode.label).tag(mode.id)
                        }
                    }
                    .plumeID(
                        AccessibilityID.settingsDefaultAntigravityModePicker,
                        value: settings.defaultAntigravityModeRaw,
                        setValue: { raw in
                            guard AgentPermissionPreset.antigravityPresets.contains(where: { $0.id == raw }) else { return }
                            settings.defaultAntigravityModeRaw = raw
                        }
                    )
                    LabeledContent("Auto-compact limit") {
                        TextField(
                            "Auto-compact limit",
                            text: $settings.antigravityAutoCompactOverride,
                            prompt: Text("Default (e.g. 300K or 80%)")
                        )
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .frame(width: 220)
                        .plumeID(
                            AccessibilityID.settingsAntigravityAutoCompactField,
                            value: settings.antigravityAutoCompactOverride,
                            setValue: { settings.antigravityAutoCompactOverride = $0 }
                        )
                    }
                } header: {
                    Text(AgentProviderKind.antigravity.sectionHeaderTitle)
                } footer: {
                    if isAntigravityAutoCompactInvalid {
                        Text("Use a token count like 300K, 0.5M, 700000, or a percentage like 80%.")
                            .foregroundStyle(.red)
                    } else {
                        Text("Sets AGY_CLI_AUTO_COMPACT_OVERRIDE for new Antigravity sessions. Takes effect on next session start.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { agentUpdates.start() }
    }

    @ViewBuilder
    private func agentAccountRow(for provider: AgentProviderKind) -> some View {
        if agentUpdates.usesFakeBackend || isInstalled(provider) {
            AgentCLIUpdateRow(
                provider: provider,
                title: provider.menuDisplayName,
                state: agentUpdates.states[provider],
                idPrefix: "settings-agent-cli",
                onUpdate: { agentUpdates.update(provider) }
            )
        } else {
            LabeledContent {
                if displayedProviders == nil {
                    Text("Checking…")
                        .foregroundStyle(.secondary)
                } else {
                    Link(destination: AgentCLIInstallation.downloadURL(for: provider)) {
                        HStack(spacing: Spacing.xxs) {
                            Text("Install")
                            Image(systemName: "arrow.up.right.square")
                        }
                    }
                    .buttonStyle(.bordered)
                    .plumeID("settings-install-cli", label: provider.rawValue)
                }
            } label: {
                Label {
                    Text(provider.menuDisplayName)
                } icon: {
                    AgentProviderIcon(provider: provider)
                }
            }
        }
    }

    /// Names the CLI's own default beside the follow option, so the user can
    /// see what following it means.
    private func label(for option: ClaudeModelDefault) -> String {
        switch option {
        case .followClaudeCode:
            return ClaudeStartingModel.resolve(
                catalog: ClaudeModelCatalogStore.shared.userLevelCatalog,
                configuredID: ClaudeCodeSettingsResolver.configuredModelID()
            )
            .map { "Follow Claude Code (\($0.model.label))" } ?? "Follow Claude Code"
        case .model(let model):
            return model.label
        }
    }

    private var followClaudeCodeRemoteControlLabel: String {
        switch ClaudeRemoteControlDefault.shared.autoEnable {
        case true?: "Follow Claude Code (On)"
        case false?: "Follow Claude Code (Off)"
        case nil: "Follow Claude Code"
        }
    }

    private func label(for mode: PermissionModeDefault) -> String {
        guard mode == .followClaudeCode,
              let resolved = ClaudeCodeSettingsResolver.resolvedDefaultPermissionMode()
        else { return mode.label }
        return "Follow Claude Code (\(resolved.label))"
    }

    private var isAntigravityAutoCompactInvalid: Bool {
        !settings.antigravityAutoCompactOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && settings.validatedAntigravityAutoCompactOverride == nil
    }

    private func isInstalled(_ provider: AgentProviderKind) -> Bool {
        displayedProviders?.contains(provider) ?? false
    }
}
