import Foundation

/// User-configurable preferences, persisted to `UserDefaults`.
///
/// This is the seam WP4.2 asks for: a worktree base path override (read by
/// `WorkspaceProvisioner`) and a provider choice (read by `AgentLauncher`).
/// Provider-specific defaults stay separate so one CLI never interprets the
/// other's persisted vocabulary.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    private enum Key {
        static let worktreeBasePath = "worktreeBasePath"
        static let providerID = "providerID"
        static let dismissedMissingProviders = "dismissedMissingProviders"
        static let chatFontSize = "chatFontSize"
        static let codeFontSizeMultiplier = "codeFontSizeMultiplier"
        static let confirmQuitWhileWorking = "confirmQuitWhileWorking"
        static let confirmSystemInitiatedQuit = "confirmSystemInitiatedQuit"
        static let composerSendKeyRaw = "composerSendKeyRaw"
        static let escapeInterruptsTurn = "escapeInterruptsTurn"
        static let autoContinuesStoppedReplies = "autoContinuesStoppedReplies"
        static let summarizesTaskTitles = "summarizesTaskTitles"
        static let restoresTerminalOutput = "restoresTerminalOutput"
        static let keepsPlumeShortcutsOnMac = "keepsPlumeShortcutsOnMac"
        static let recentRemoteDeviceModels = "recentRemoteDeviceModels"
        static let queuedMessageDeliveryRaw = "queuedMessageDeliveryRaw"
        static let artifactLinkOpeningRaw = "artifactLinkOpeningRaw"
        static let opensImageLinksInSplit = "opensImageLinksInSplit"
        static let opensMarkdownLinksInSplit = "opensMarkdownLinksInSplit"
        static let defaultAgentTransportRaw = "defaultAgentTransportRaw"
        static let defaultPermissionModeRaw = "defaultPermissionModeRaw"
        static let defaultClaudeModelRaw = "defaultClaudeModelRaw"
        static let defaultCodexPermissionProfileRaw = "defaultCodexPermissionProfileRaw"
        static let defaultEffortRaw = "defaultEffortRaw"
        /// Stored under its original name, from when the setting covered
        /// only row heights, so an existing preference still reads.
        static let animateChatMotion = "animateRowHeight"
        static let animateTypedText = "animateTypedText"
        static let animateCharacterReveal = "animateCharacterReveal"
        static let collapsesFinishedTurns = "collapsesFinishedTurns"
        #if DEBUG
        static let showsCodexProgressInInfoPane = "showsCodexProgressInInfoPane"
        #endif
        /// Written alongside `accentTintRaw` for older builds, which read only
        /// this key. It wins over `accentTintRaw` unless it still holds
        /// `extendedAccentSentinel`, since an older build may have changed it.
        static let accentPaletteSlot = "accentPaletteSlot"
        static let accentTintRaw = "accentTintRaw"
        static let usesExtendedPalette = "usesExtendedPalette"
        static let showsPullRequestStatus = "showsPullRequestStatus"
        static let showsLinearIssues = "showsLinearIssues"
        static let showsBareIssueIDsAsChips = "showsBareIssueIDsAsChips"
        static let linearStateColorsRaw = "linearStateColorsRaw"
        static let didMigrateToExtendedPalette = "didMigrateToExtendedPalette"
        static let sidebarShowsTaskColorBar = "sidebarShowsTaskColorBar"
        static let sidebarColorsTaskNames = "sidebarColorsTaskNames"
        static let sidebarBoldTaskNames = "sidebarBoldTaskNames"
        static let sidebarBoldsAgentsNeedingAttention = "sidebarBoldsAgentsNeedingAttention"
        static let alwaysShowsCreditAndFableQuota = "alwaysShowsCreditAndFableQuota"
        static let newSessionRemoteControlRaw = "newSessionRemoteControlRaw"
        static let readsClaudeUsage = "checksClaudeUsage"
        /// Earlier builds of the usage reader wrote these; nothing reads them.
        static let retiredClaudeUsageKeys = ["readsClaudeUsage", "claudeUsageKeychainCancels", "dismissedClaudeUsageOffer"]
        static let sidebarColorsTaskIcons = "sidebarColorsTaskIcons"
        static let sidebarSuggestsFilledIcons = "sidebarSuggestsFilledIcons"
        static let sidebarTwoToneIcons = "sidebarTwoToneIcons"
        static let recentSidebarIcons = "recentSidebarIcons"
        static let infoPaneStateRaw = "infoPaneStateRaw"
        static let infoPaneWidth = "infoPaneWidth"
        static let infoPaneSubagentsExpanded = "infoPaneSubagentsExpanded"
        static let infoPaneWorkflowsExpanded = "infoPaneWorkflowsExpanded"
        static let infoPaneLinearExpanded = "infoPaneLinearExpanded"
        static let infoPaneLinksExpanded = "infoPaneLinksExpanded"
        static let infoPaneBackgroundTasksExpanded = "infoPaneBackgroundTasksExpanded"
        static let infoPaneArtifactsExpanded = "infoPaneArtifactsExpanded"
        static let infoPaneSessionsExpanded = "infoPaneSessionsExpanded"
        static let infoPaneParentSessionExpanded = "infoPaneParentSessionExpanded"
        static let infoPaneLinkedPullRequestsExpanded = "infoPaneLinkedPullRequestsExpanded"
        static let infoPaneFoldersExpanded = "infoPaneFoldersExpanded"
        static let infoPaneStackExpanded = "infoPaneStackExpanded"
        static let infoPaneOtherWorkExpanded = "infoPaneOtherWorkExpanded"
        static let openedStackFolds = "openedStackFolds"
        /// The retired Settings ▸ Integrations list, read only to migrate it.
        static let legacyIgnoredPendingChecks = "ignoredPendingChecks"
        static let notifiesOnTurnEnd = "notifiesOnTurnEnd"
        static let notifiesWhenNeeded = "notifiesWhenNeeded"
        static let keepAwakeModeRaw = "keepAwakeModeRaw"
        static let reviewDiffLayoutRaw = "reviewDiffLayoutRaw"
        static let reviewShowsFileList = "reviewShowsFileList"
        static let keepsAwakeOnBattery = "keepsAwakeOnBattery"
        static let keepAwakeBatteryCutoffPercent = "keepAwakeBatteryCutoffPercent"
        static let keepsAwakeWithLidClosed = "keepsAwakeWithLidClosed"
        static let labsVMsEnabled = "labsVMsEnabled"
        static let labsReviewEnabled = "labsReviewEnabled"
        static let labsWebTabsEnabled = "labsWebTabsEnabled"
        static let turnSummaryMode = "PlumeTurnSummaryMode"
        static let labsIssuesEnabled = "labsIssuesEnabled"
        static let keepsAwakeForRemoteControl = "keepsAwakeForRemoteControl"
        static let keepsAwakeForRemoteControlOnBattery = "keepsAwakeForRemoteControlOnBattery"
        static let showsKeepAwakeDebugReadout = "showsKeepAwakeDebugReadout"
        static let lidClosedThermalCutoffRaw = "lidClosedThermalCutoffRaw"
        static let showsBypassPermissions = "showsBypassPermissions"
        static let showsCodexFullAccess = "showsCodexFullAccess"
        static let defaultCodexCollaborationModeRaw = "defaultCodexCollaborationModeRaw"
        static let defaultAntigravityModeRaw = "defaultAntigravityModeRaw"
        static let antigravityAutoCompactOverride = "antigravityAutoCompactOverride"
        static let shortcutBindings = "shortcutBindings"
        static let hasPromptedForFullDiskAccess = "hasPromptedForFullDiskAccess"
        static let bundledSkillsPromptDismissed = "bundledSkillsPromptDismissed"
        static let transcriptRetentionOfferDismissed = "transcriptRetentionOfferDismissed"
        static let automaticallyChecksForUpdates = "automaticallyChecksForUpdates"
        static let updateChannelRaw = "updateChannelRaw"
        static let pullRequestDestinationRaw = "pullRequestDestinationRaw"
        static let remoteDeviceProjectID = "remoteDeviceProjectID"
        static let remoteDeviceSignInTaskID = "remoteDeviceSignInTaskID"
    }

    /// Effort a tab starts at when it has never chosen one. The CLI reports
    /// effort back nowhere and documents no default, so this is Plume's own
    /// choice: the middle of the five levels, and settable.
    nonisolated static let defaultEffort: AgentEffort = .medium

    /// 125% of the system `.body` size (13pt on macOS).
    nonisolated static let defaultChatFontSize: Double = 16
    nonisolated static let chatFontSizeRange: ClosedRange<Double> = 11...28

    /// Applied on top of `chatFontSize` for code spans and blocks, to match
    /// x-heights between the code face and the prose face at the same
    /// nominal size. 1.0 means no adjustment.
    nonisolated static let defaultCodeFontSizeMultiplier: Double = 1.0
    nonisolated static let codeFontSizeMultiplierRange: ClosedRange<Double> = 0.7...1.3

    /// Battery percentage below which keep-awake stops holding on battery.
    nonisolated static let defaultKeepAwakeBatteryCutoffPercent = 20

    private let defaults: UserDefaults
    private let claudeSettingsPath: String

    /// `defaults`' own persistent domain, so `resolveComposerSendKey` can look
    /// it up before this initializer writes anything into it. `UserDefaults`
    /// exposes no way to ask an instance its own suite name, so callers pass
    /// it: the app passes its bundle identifier, a test its scratch suite
    /// name.
    init(
        defaults: UserDefaults = .standard,
        domainName: String = Bundle.main.bundleIdentifier ?? "",
        claudeSettingsPath: String = ClaudeCodeSettingsResolver.defaultSettingsPath,
        initialAccentPaletteSlot: @MainActor () -> Int? = SystemAccent.paletteSlot
    ) {
        self.defaults = defaults
        self.claudeSettingsPath = claudeSettingsPath
        self.dismissedMissingProviders = Set((defaults.stringArray(forKey: Key.dismissedMissingProviders) ?? []).compactMap(AgentProviderKind.init(rawValue:)))
        self.worktreeBasePath = defaults.string(forKey: Key.worktreeBasePath)
        let initialProvider = defaults.string(forKey: Key.providerID)
            .flatMap(AgentProviderKind.init(rawValue:)) ?? .claudeCode
        self.defaultProvider = initialProvider

        // `double(forKey:)` returns 0 for an unset key, so 0 (and anything
        // outside the clamped range) falls back to the default.
        let storedFontSize = defaults.double(forKey: Key.chatFontSize)
        self.chatFontSize = Self.chatFontSizeRange.contains(storedFontSize)
            ? storedFontSize
            : Self.defaultChatFontSize

        // `double(forKey:)` returns 0 for an unset key, which is outside the
        // clamped range, so an unset key correctly falls back to the default.
        let storedCodeFontSizeMultiplier = defaults.double(forKey: Key.codeFontSizeMultiplier)
        self.codeFontSizeMultiplier = Self.codeFontSizeMultiplierRange.contains(storedCodeFontSizeMultiplier)
            ? storedCodeFontSizeMultiplier
            : Self.defaultCodeFontSizeMultiplier

        // `bool(forKey:)` returns false for an unset key, which would silently
        // flip the default to off — an unset key must read as true.
        self.confirmQuitWhileWorking = defaults.object(forKey: Key.confirmQuitWhileWorking) == nil
            ? true
            : defaults.bool(forKey: Key.confirmQuitWhileWorking)

        // Unset reads as false: an unattended OS-initiated restart or
        // shutdown should never stall on a modal nobody is there to dismiss.
        self.confirmSystemInitiatedQuit = defaults.bool(forKey: Key.confirmSystemInitiatedQuit)

        self.composerSendKey = Self.resolveComposerSendKey(defaults: defaults, domainName: domainName)
        self.escapeInterruptsTurn = defaults.object(forKey: Key.escapeInterruptsTurn) == nil
            ? true
            : defaults.bool(forKey: Key.escapeInterruptsTurn)
        self.autoContinuesStoppedReplies = defaults.bool(forKey: Key.autoContinuesStoppedReplies)
        self.summarizesTaskTitles = defaults.object(forKey: Key.summarizesTaskTitles) == nil
            ? true
            : defaults.bool(forKey: Key.summarizesTaskTitles)
        self.restoresTerminalOutput = defaults.object(forKey: Key.restoresTerminalOutput) == nil
            ? true
            : defaults.bool(forKey: Key.restoresTerminalOutput)
        self.keepsPlumeShortcutsOnMac = defaults.object(forKey: Key.keepsPlumeShortcutsOnMac) == nil
            ? true
            : defaults.bool(forKey: Key.keepsPlumeShortcutsOnMac)
        self.recentRemoteDeviceModels = defaults.stringArray(forKey: Key.recentRemoteDeviceModels) ?? []
        self.queuedMessageDelivery = defaults.string(forKey: Key.queuedMessageDeliveryRaw)
            .flatMap(QueuedMessageDelivery.init(rawValue:)) ?? .endOfTurn
        self.artifactLinkOpening = defaults.string(forKey: Key.artifactLinkOpeningRaw)
            .flatMap(ArtifactLinkOpening.init(rawValue:)) ?? .besideChat
        self.opensImageLinksInSplit = defaults.object(forKey: Key.opensImageLinksInSplit) == nil
            ? true
            : defaults.bool(forKey: Key.opensImageLinksInSplit)
        self.opensMarkdownLinksInSplit = defaults.object(forKey: Key.opensMarkdownLinksInSplit) == nil
            ? true
            : defaults.bool(forKey: Key.opensMarkdownLinksInSplit)

        self.defaultAgentTransport = defaults.string(forKey: Key.defaultAgentTransportRaw)
            .flatMap(AgentTransport.init(rawValue:)) ?? .headless

        self.defaultPermissionMode = defaults.string(forKey: Key.defaultPermissionModeRaw)
            .flatMap(PermissionModeDefault.init(rawValue:)) ?? .followClaudeCode

        self.defaultClaudeModel = defaults.string(forKey: Key.defaultClaudeModelRaw)
            .map(ClaudeModelDefault.init(rawValue:)) ?? .followClaudeCode

        self.defaultCodexPermissionProfileRaw = defaults.string(
            forKey: Key.defaultCodexPermissionProfileRaw
        ) ?? AgentPermissionPreset.codexWorkspace.id

        self.defaultCodexCollaborationMode = defaults.string(forKey: Key.defaultCodexCollaborationModeRaw)
            .flatMap(CodexCollaborationMode.init(rawValue:)) ?? .default

        let storedAntigravityMode = defaults.string(forKey: Key.defaultAntigravityModeRaw)
        self.defaultAntigravityModeRaw = AgentPermissionPreset.antigravityPresets
            .first { $0.id == storedAntigravityMode }?.id
            ?? AgentPermissionPreset.antigravityDefault.id

        self.antigravityAutoCompactOverride = defaults.string(forKey: Key.antigravityAutoCompactOverride) ?? ""

        let storedEffort = defaults.string(forKey: Key.defaultEffortRaw)
            .flatMap { raw in AgentEffort.allCases.first { $0.rawValue == raw } } ?? Self.defaultEffort
        self.defaultEffort = Self.resolvedEffort(storedEffort, for: initialProvider)

        // Unset must read as true, which `bool(forKey:)` cannot express.
        let animateChatMotion = defaults.object(forKey: Key.animateChatMotion) == nil
            ? true
            : defaults.bool(forKey: Key.animateChatMotion)
        self.animateChatMotion = animateChatMotion
        // Stored, so a later change to `animateChatMotion` leaves it alone.
        if defaults.object(forKey: Key.animateTypedText) == nil {
            defaults.set(animateChatMotion, forKey: Key.animateTypedText)
        }
        self.animateTypedText = defaults.bool(forKey: Key.animateTypedText)
        self.animateCharacterReveal = defaults.object(forKey: Key.animateCharacterReveal) == nil
            ? true
            : defaults.bool(forKey: Key.animateCharacterReveal)
        #if DEBUG
        self.showsCodexProgressInInfoPane = defaults.bool(forKey: Key.showsCodexProgressInInfoPane)
        #endif
        self.collapsesFinishedTurns = defaults.object(forKey: Key.collapsesFinishedTurns) == nil
            ? true
            : defaults.bool(forKey: Key.collapsesFinishedTurns)
        let storedTint = defaults.string(forKey: Key.accentTintRaw).map(Self.accentTint(rawValue:))
        let storedSlot = defaults.object(forKey: Key.accentPaletteSlot) as? Int
        if let storedTint, storedTint?.isExtended == true, storedSlot == Self.extendedAccentSentinel {
            self.accentTint = storedTint
        } else if let storedSlot {
            self.accentTint = Self.accentPaletteSlotRange.contains(storedSlot) ? .palette(slot: storedSlot) : nil
        } else if let storedTint {
            self.accentTint = storedTint
        } else {
            let initial = initialAccentPaletteSlot()
            self.accentTint = initial.map { .palette(slot: $0) }
            defaults.set(initial ?? Self.systemAccentSentinel, forKey: Key.accentPaletteSlot)
        }
        Self.migrateToExtendedPalette(defaults)
        self.usesExtendedPalette = defaults.object(forKey: Key.usesExtendedPalette) as? Bool ?? true

        self.remoteDeviceProjectID = defaults.string(forKey: Key.remoteDeviceProjectID)
        self.remoteDeviceSignInTaskID = defaults.string(forKey: Key.remoteDeviceSignInTaskID).flatMap(UUID.init(uuidString:))
        // Unset must read as true: the feature is opt-out, not opt-in.
        self.showsPullRequestStatus = defaults.object(forKey: Key.showsPullRequestStatus) == nil
            ? true
            : defaults.bool(forKey: Key.showsPullRequestStatus)
        self.linearStateColors = defaults.string(forKey: Key.linearStateColorsRaw)
            .flatMap(LinearStateColorStrategy.init(rawValue:)) ?? .themePalette
        self.showsLinearIssues = defaults.object(forKey: Key.showsLinearIssues) == nil
            ? true
            : defaults.bool(forKey: Key.showsLinearIssues)
        self.showsBareIssueIDsAsChips = defaults.object(forKey: Key.showsBareIssueIDsAsChips) as? Bool ?? true

        self.sidebarShowsTaskColorBar = defaults.object(forKey: Key.sidebarShowsTaskColorBar) == nil
            ? true
            : defaults.bool(forKey: Key.sidebarShowsTaskColorBar)
        self.sidebarColorsTaskNames = defaults.bool(forKey: Key.sidebarColorsTaskNames)
        self.sidebarBoldTaskNames = defaults.bool(forKey: Key.sidebarBoldTaskNames)
        self.sidebarBoldsAgentsNeedingAttention = defaults.bool(forKey: Key.sidebarBoldsAgentsNeedingAttention)
        self.alwaysShowsCreditAndFableQuota = defaults.bool(forKey: Key.alwaysShowsCreditAndFableQuota)
        self.newSessionRemoteControl = defaults.string(forKey: Key.newSessionRemoteControlRaw)
            .flatMap(NewSessionRemoteControl.init(rawValue:)) ?? .followClaudeCode
        for key in Key.retiredClaudeUsageKeys { defaults.removeObject(forKey: key) }
        self.readsClaudeUsage = defaults.object(forKey: Key.readsClaudeUsage) == nil
            ? true
            : defaults.bool(forKey: Key.readsClaudeUsage)
        self.sidebarColorsTaskIcons = defaults.object(forKey: Key.sidebarColorsTaskIcons) == nil
            ? true
            : defaults.bool(forKey: Key.sidebarColorsTaskIcons)
        self.sidebarSuggestsFilledIcons = defaults.bool(forKey: Key.sidebarSuggestsFilledIcons)
        self.sidebarTwoToneIcons = defaults.bool(forKey: Key.sidebarTwoToneIcons)
        self.recentSidebarIcons = defaults.stringArray(forKey: Key.recentSidebarIcons) ?? []

        self.infoPaneState = defaults.string(forKey: Key.infoPaneStateRaw)
            .flatMap(InfoPaneState.init(rawValue:)) ?? .expanded
        self.infoPaneWidth = (defaults.object(forKey: Key.infoPaneWidth) as? Double)
            .map { CGFloat($0) } ?? InfoPaneLayout.defaultPaneWidth
        self.infoPaneSubagentsExpanded = defaults.object(forKey: Key.infoPaneSubagentsExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneSubagentsExpanded)
        self.infoPaneWorkflowsExpanded = defaults.object(forKey: Key.infoPaneWorkflowsExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneWorkflowsExpanded)
        self.infoPaneLinearExpanded = defaults.object(forKey: Key.infoPaneLinearExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneLinearExpanded)
        self.infoPaneLinksExpanded = defaults.object(forKey: Key.infoPaneLinksExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneLinksExpanded)
        self.infoPaneBackgroundTasksExpanded = defaults.object(forKey: Key.infoPaneBackgroundTasksExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneBackgroundTasksExpanded)
        self.infoPaneArtifactsExpanded = defaults.object(forKey: Key.infoPaneArtifactsExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneArtifactsExpanded)
        self.infoPaneSessionsExpanded = defaults.object(forKey: Key.infoPaneSessionsExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneSessionsExpanded)
        self.infoPaneParentSessionExpanded = defaults.object(forKey: Key.infoPaneParentSessionExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneParentSessionExpanded)
        self.infoPaneLinkedPullRequestsExpanded = defaults.object(forKey: Key.infoPaneLinkedPullRequestsExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneLinkedPullRequestsExpanded)
        self.infoPaneFoldersExpanded = defaults.object(forKey: Key.infoPaneFoldersExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneFoldersExpanded)
        self.infoPaneStackExpanded = defaults.object(forKey: Key.infoPaneStackExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneStackExpanded)
        self.infoPaneOtherWorkExpanded = defaults.object(forKey: Key.infoPaneOtherWorkExpanded) == nil
            ? true
            : defaults.bool(forKey: Key.infoPaneOtherWorkExpanded)
        self.openedStackFolds = (defaults.array(forKey: Key.openedStackFolds) as? [[String: String]] ?? [])
            .compactMap(OpenedStackFold.init(plist:))

        // Unset reads as false, which is the wanted default.
        self.notifiesOnTurnEnd = defaults.bool(forKey: Key.notifiesOnTurnEnd)
        self.notifiesWhenNeeded = defaults.object(forKey: Key.notifiesWhenNeeded) == nil
            ? true
            : defaults.bool(forKey: Key.notifiesWhenNeeded)

        self.keepAwakeMode = defaults.string(forKey: Key.keepAwakeModeRaw)
            .flatMap(KeepAwakeMode.init(rawValue:)) ?? .auto
        self.reviewDiffLayout = defaults.string(forKey: Key.reviewDiffLayoutRaw)
            .flatMap(ReviewDiffLayout.init(rawValue:)) ?? .unified
        self.reviewShowsFileList = defaults.object(forKey: Key.reviewShowsFileList) == nil || defaults.bool(forKey: Key.reviewShowsFileList)

        // Unset reads as false: holding a Mac awake on battery drains it,
        // so it is the direction to ask for rather than inherit.
        self.keepsAwakeOnBattery = defaults.bool(forKey: Key.keepsAwakeOnBattery)

        // `integer(forKey:)` returns 0 for an unset key, which collides with
        // 0 meaning "no cutoff" — an unset key must read as the default.
        self.keepAwakeBatteryCutoffPercent = defaults.object(forKey: Key.keepAwakeBatteryCutoffPercent) == nil
            ? Self.defaultKeepAwakeBatteryCutoffPercent
            : defaults.integer(forKey: Key.keepAwakeBatteryCutoffPercent)

        // Unset reads as false: turning this on installs a privileged helper
        // and asks for admin approval, which has to be the user's move.
        self.keepsAwakeWithLidClosed = defaults.bool(forKey: Key.keepsAwakeWithLidClosed)
        self.labsVMsEnabled = defaults.bool(forKey: Key.labsVMsEnabled)
        self.labsReviewEnabled = defaults.bool(forKey: Key.labsReviewEnabled)
        self.labsIssuesEnabled = defaults.bool(forKey: Key.labsIssuesEnabled)
        self.labsWebTabsEnabled = defaults.bool(forKey: Key.labsWebTabsEnabled)
        #if DEBUG
        // Set in init, so the forced value never reaches the defaults.
        if ProcessInfo.processInfo.environment["PLUME_LABS_ISSUES"] == "1" { self.labsIssuesEnabled = true }
        if ProcessInfo.processInfo.environment["PLUME_LABS_REVIEW"] == "1" { self.labsReviewEnabled = true }
        if ProcessInfo.processInfo.environment["PLUME_LABS_WEB_TABS"] == "1" { self.labsWebTabsEnabled = true }
        #endif
        self.turnSummaryMode = defaults.string(forKey: Key.turnSummaryMode).flatMap(TurnSummaryMode.init(rawValue:)) ?? .oneLine
        #if DEBUG
        if let forced = ProcessInfo.processInfo.environment["PLUME_TURN_SUMMARY"].flatMap(TurnSummaryMode.init(rawValue:)) {
            self.turnSummaryMode = forced
        }
        #endif
        self.maxConcurrentSimulators = DeviceLimits.storedMaxSimulators(in: defaults)
        self.maxConcurrentEmulators = DeviceLimits.storedMaxEmulators(in: defaults)
        self.maxConcurrentVMs = DeviceLimits.storedMaxVMs(in: defaults)
        self.maxBootedDevices = DeviceLimits.storedMaxBootedDevices(in: defaults)

        // Unset reads as on: a remotely driven session that sleeps mid-turn
        // strands whoever is driving it, with no way to wake it from away.
        self.keepsAwakeForRemoteControl = defaults.object(forKey: Key.keepsAwakeForRemoteControl) == nil
            ? true
            : defaults.bool(forKey: Key.keepsAwakeForRemoteControl)
        self.keepsAwakeForRemoteControlOnBattery = defaults.object(forKey: Key.keepsAwakeForRemoteControlOnBattery) == nil
            ? true
            : defaults.bool(forKey: Key.keepsAwakeForRemoteControlOnBattery)
        self.showsKeepAwakeDebugReadout = defaults.bool(forKey: Key.showsKeepAwakeDebugReadout)
        self.lidClosedThermalCutoff = defaults.string(forKey: Key.lidClosedThermalCutoffRaw)
            .flatMap(ThermalCutoffLevel.init(rawValue:)) ?? .serious

        // Unset reads as false: bypassing every permission check is worth
        // opting into, not stumbling onto.
        self.showsBypassPermissions = defaults.bool(forKey: Key.showsBypassPermissions)
        // Unset inherits the bypass setting, so someone who already opted
        // into bypass keeps seeing full access. Written back so the two stop
        // tracking each other from here on.
        if defaults.object(forKey: Key.showsCodexFullAccess) == nil {
            defaults.set(defaults.bool(forKey: Key.showsBypassPermissions), forKey: Key.showsCodexFullAccess)
        }
        self.showsCodexFullAccess = defaults.bool(forKey: Key.showsCodexFullAccess)

        // A binding blob that no longer decodes falls back to the defaults
        // rather than failing the launch.
        self.shortcutBindings = defaults.data(forKey: Key.shortcutBindings)
            .flatMap { try? JSONDecoder().decode(ShortcutBindings.self, from: $0) }
            ?? ShortcutBindings()

        self.hasPromptedForFullDiskAccess = defaults.bool(forKey: Key.hasPromptedForFullDiskAccess)
        self.bundledSkillsPromptDismissed = defaults.bool(forKey: Key.bundledSkillsPromptDismissed)
        self.transcriptRetentionOfferDismissed = defaults.bool(forKey: Key.transcriptRetentionOfferDismissed)

        var projectsConfiguration = defaults.data(forKey: ProjectsConfiguration.userDefaultsKey)
            .flatMap { try? JSONDecoder().decode(ProjectsConfiguration.self, from: $0) }
            ?? ProjectsConfiguration()
        if let legacy = defaults.string(forKey: Key.pullRequestDestinationRaw) {
            projectsConfiguration = Self.migratingPullRequestDestination(legacy: legacy, into: projectsConfiguration)
            defaults.set(try? JSONEncoder().encode(projectsConfiguration), forKey: ProjectsConfiguration.userDefaultsKey)
            defaults.removeObject(forKey: Key.pullRequestDestinationRaw)
        }
        self.projectsConfiguration = projectsConfiguration

        let storedNerdFontMode = defaults.string(forKey: NerdFontMode.userDefaultsKey)
        let legacyNerdFontMode = projectsConfiguration.defaults.nerdFont
        self.nerdFontMode = NerdFontMode.global(stored: storedNerdFontMode, legacyDefault: legacyNerdFontMode)
        if storedNerdFontMode == nil, let legacyNerdFontMode {
            defaults.set(legacyNerdFontMode.rawValue, forKey: NerdFontMode.userDefaultsKey)
        }

        self.automaticallyChecksForUpdates = defaults.object(forKey: Key.automaticallyChecksForUpdates) == nil
            ? true
            : defaults.bool(forKey: Key.automaticallyChecksForUpdates)
        self.updateChannel = defaults.string(forKey: Key.updateChannelRaw).flatMap(UpdateChannel.init(rawValue:)) ?? .stable
    }

    /// Overrides where worktrees are created. Nil (the default) means
    /// `<repo>/.plume/worktrees`.
    var worktreeBasePath: String? {
        didSet {
            defaults.set(worktreeBasePath, forKey: Key.worktreeBasePath)
        }
    }

    /// Hide install offers in the model menu, but always retain them in Settings.
    private(set) var dismissedMissingProviders: Set<AgentProviderKind> {
        didSet { defaults.set(dismissedMissingProviders.map(\.rawValue).sorted(), forKey: Key.dismissedMissingProviders) }
    }

    func dismissMissingProvider(_ provider: AgentProviderKind) {
        dismissedMissingProviders.insert(provider)
    }

    #if DEBUG
    func resetMissingProviderDismissal(_ provider: AgentProviderKind) {
        dismissedMissingProviders.remove(provider)
    }
    #endif

    func reconcileInstalledProviders(_ installed: Set<AgentProviderKind>) {
        dismissedMissingProviders.subtract(installed)
    }

    /// Which CLI a new agent tab runs. A tab records its own provider at
    /// creation, so changing this never moves an existing conversation.
    var defaultProvider: AgentProviderKind {
        didSet {
            defaults.set(defaultProvider.rawValue, forKey: Key.providerID)
            let validEffort = Self.resolvedEffort(defaultEffort, for: defaultProvider)
            if validEffort != defaultEffort {
                defaultEffort = validEffort
            }
        }
    }


    /// Point size for chat prose (`MarkdownView` and its sibling chat rows).
    /// Clamped to `chatFontSizeRange`.
    var chatFontSize: Double {
        didSet {
            let clamped = min(max(chatFontSize, Self.chatFontSizeRange.lowerBound), Self.chatFontSizeRange.upperBound)
            if clamped != chatFontSize {
                chatFontSize = clamped
                return
            }
            defaults.set(chatFontSize, forKey: Key.chatFontSize)
        }
    }

    /// Multiplier on `chatFontSize` for code spans and blocks. Clamped to
    /// `codeFontSizeMultiplierRange`.
    var codeFontSizeMultiplier: Double {
        didSet {
            let clamped = min(
                max(codeFontSizeMultiplier, Self.codeFontSizeMultiplierRange.lowerBound),
                Self.codeFontSizeMultiplierRange.upperBound
            )
            if clamped != codeFontSizeMultiplier {
                codeFontSizeMultiplier = clamped
                return
            }
            defaults.set(codeFontSizeMultiplier, forKey: Key.codeFontSizeMultiplier)
        }
    }

    /// Whether a user-initiated quit (⌘Q, Quit menu item) while a tab is
    /// `.working` or waiting on the user shows a confirmation alert.
    var confirmQuitWhileWorking: Bool {
        didSet {
            defaults.set(confirmQuitWhileWorking, forKey: Key.confirmQuitWhileWorking)
        }
    }

    /// Whether a system-initiated quit (logout, restart, shutdown) while a
    /// tab is `.working` or waiting on the user also shows the alert. Off by
    /// default: a modal during an OS-initiated shutdown blocks that shutdown
    /// until someone dismisses it, and nobody may be there to do so.
    var confirmSystemInitiatedQuit: Bool {
        didSet {
            defaults.set(confirmSystemInitiatedQuit, forKey: Key.confirmSystemInitiatedQuit)
        }
    }

    /// Which key sends a chat message; the other key (with Shift) inserts a
    /// newline instead. See `ChatComposer`'s doc comment for the reasoning
    /// behind the default.
    var composerSendKey: ComposerSendKey {
        didSet {
            defaults.set(composerSendKey.rawValue, forKey: Key.composerSendKeyRaw)
        }
    }

    /// Whether Esc in the chat composer interrupts a running turn, as it does
    /// in Claude Code's own TUI.
    var escapeInterruptsTurn: Bool {
        didSet {
            defaults.set(escapeInterruptsTurn, forKey: Key.escapeInterruptsTurn)
        }
    }

    /// Whether a Claude reply that stops early continues on its own, rather
    /// than waiting for the banner's Continue. `TurnRecovery` owns the rule.
    var autoContinuesStoppedReplies: Bool {
        didSet {
            defaults.set(autoContinuesStoppedReplies, forKey: Key.autoContinuesStoppedReplies)
        }
    }

    /// Whether a task with several top-level chats takes a summary of their
    /// titles as its title (`TaskTitleSummarizer`).
    var summarizesTaskTitles: Bool {
        didSet {
            defaults.set(summarizesTaskTitles, forKey: Key.summarizesTaskTitles)
        }
    }

    /// Whether terminal tabs save their output and show it again after a
    /// relaunch (`TerminalHistoryStore`).
    var restoresTerminalOutput: Bool {
        didSet {
            defaults.set(restoresTerminalOutput, forKey: Key.restoresTerminalOutput)
        }
    }

    /// Whether Plume's own shortcuts work while a physical device tab has focus. Off sends every ⌘
    /// chord to the device.
    var keepsPlumeShortcutsOnMac: Bool {
        didSet {
            defaults.set(keepsPlumeShortcutsOnMac, forKey: Key.keepsPlumeShortcutsOnMac)
        }
    }

    /// `codename/api` of the remote models this user reserved, newest first.
    private(set) var recentRemoteDeviceModels: [String] {
        didSet {
            defaults.set(recentRemoteDeviceModels, forKey: Key.recentRemoteDeviceModels)
        }
    }

    static let recentRemoteDeviceModelLimit = 5

    func recordRemoteDeviceReservation(_ modelID: String) {
        var recents = recentRemoteDeviceModels.filter { $0 != modelID }
        recents.insert(modelID, at: 0)
        recentRemoteDeviceModels = Array(recents.prefix(Self.recentRemoteDeviceModelLimit))
    }

    func removeRecentRemoteDeviceModel(_ modelID: String) {
        recentRemoteDeviceModels.removeAll { $0 == modelID }
    }

    /// When a message sent during a Claude Code chat tab's running turn
    /// reaches the agent. Codex and terminal tabs ignore it.
    var queuedMessageDelivery: QueuedMessageDelivery {
        didSet {
            defaults.set(queuedMessageDelivery.rawValue, forKey: Key.queuedMessageDeliveryRaw)
        }
    }

    /// `composerSendKey`'s startup value: an explicit stored choice always
    /// wins. Otherwise a fresh install defaults to plain Return, but an
    /// install that predates that default keeps ⌘Return — detected by the
    /// domain already holding *any* key, which any past launch of any past
    /// version leaves behind. `showsCodexFullAccess` alone (the previous
    /// signal) only exists from 0.13.0 on, so an older install read as fresh
    /// and silently lost its ⌘Return. Must run before `init` writes its own
    /// migration keys (`showsCodexFullAccess` among them), or a fresh install
    /// would read as existing. The fallback is persisted so the decision
    /// sticks even if the domain is later cleared some other way.
    static func resolveComposerSendKey(defaults: UserDefaults, domainName: String) -> ComposerSendKey {
        if let stored = defaults.string(forKey: Key.composerSendKeyRaw).flatMap(ComposerSendKey.init(rawValue:)) {
            return stored
        }
        // `dictionaryRepresentation()` also includes the global domain, so it
        // reads non-empty even for a domain nothing has ever written to.
        let isExistingInstall = !(defaults.persistentDomain(forName: domainName)?.isEmpty ?? true)
        let resolved: ComposerSendKey = isExistingInstall ? .commandReturn : .returnKey
        defaults.set(resolved.rawValue, forKey: Key.composerSendKeyRaw)
        return resolved
    }

    var artifactLinkOpening: ArtifactLinkOpening {
        didSet {
            defaults.set(artifactLinkOpening.rawValue, forKey: Key.artifactLinkOpeningRaw)
        }
    }

    /// Covers video too.
    var opensImageLinksInSplit: Bool {
        didSet {
            defaults.set(opensImageLinksInSplit, forKey: Key.opensImageLinksInSplit)
        }
    }

    var opensMarkdownLinksInSplit: Bool {
        didSet {
            defaults.set(opensMarkdownLinksInSplit, forKey: Key.opensMarkdownLinksInSplit)
        }
    }

    /// Transport a new agent tab starts with. The TUI stays reachable as an
    /// escape hatch by flipping this, or per-tab via the tab menu.
    var defaultAgentTransport: AgentTransport {
        didSet {
            defaults.set(defaultAgentTransport.rawValue, forKey: Key.defaultAgentTransportRaw)
        }
    }

    /// Permission mode a new agent tab starts in. Defaults to following
    /// whatever the user already configured for the Claude Code CLI itself.
    var defaultPermissionMode: PermissionModeDefault {
        didSet {
            defaults.set(defaultPermissionMode.rawValue, forKey: Key.defaultPermissionModeRaw)
        }
    }

    /// Model a new Claude tab starts on. Defaults to whatever the Claude Code
    /// CLI itself resolves.
    var defaultClaudeModel: ClaudeModelDefault {
        didSet {
            defaults.set(defaultClaudeModel.rawValue, forKey: Key.defaultClaudeModelRaw)
        }
    }

    var defaultCodexPermissionProfileRaw: String {
        didSet {
            defaults.set(defaultCodexPermissionProfileRaw, forKey: Key.defaultCodexPermissionProfileRaw)
        }
    }

    var defaultCodexCollaborationMode: CodexCollaborationMode {
        didSet {
            defaults.set(defaultCodexCollaborationMode.rawValue, forKey: Key.defaultCodexCollaborationModeRaw)
        }
    }

    var defaultAntigravityModeRaw: String {
        didSet {
            defaults.set(defaultAntigravityModeRaw, forKey: Key.defaultAntigravityModeRaw)
        }
    }

    var defaultAntigravityModePreset: AgentPermissionPreset {
        AgentPermissionPreset.antigravityPresets.first { $0.id == defaultAntigravityModeRaw }
            ?? .antigravityDefault
    }

    /// Optional override for `agy`'s `AGY_CLI_AUTO_COMPACT_OVERRIDE` environment
    /// variable (e.g. `"300K"`, `"0.5M"`, `"700000"`, or `"80%"`). Empty leaves
    /// `agy`'s default untouched; takes effect on the next session start.
    var antigravityAutoCompactOverride: String {
        didSet {
            defaults.set(antigravityAutoCompactOverride, forKey: Key.antigravityAutoCompactOverride)
        }
    }

    /// Validated `antigravityAutoCompactOverride` accepted by `agy`, or `nil`
    /// when blank or invalid.
    var validatedAntigravityAutoCompactOverride: String? {
        ACPCommand.validatedAutoCompactOverride(antigravityAutoCompactOverride)
    }

    var defaultCodexPermissionProfile: AgentPermissionPreset {
        AgentPermissionPreset.codexPresets.first { $0.id == defaultCodexPermissionProfileRaw }
            ?? .codexWorkspace
    }

    /// The effort a tab runs at when its user hasn't picked one.
    var defaultEffort: AgentEffort {
        didSet {
            defaults.set(defaultEffort.rawValue, forKey: Key.defaultEffortRaw)
        }
    }

    /// Resolves an effort into one supported by `provider`, clamping to the
    /// closest supported level in `AgentEffort.allCases` order when `effort`
    /// is outside `provider.efforts`.
    nonisolated static func resolvedEffort(_ effort: AgentEffort, for provider: AgentProviderKind) -> AgentEffort {
        let supported = provider.efforts
        if supported.contains(effort) { return effort }
        if let targetIndex = AgentEffort.allCases.firstIndex(of: effort) {
            let closest = supported.min { lhs, rhs in
                let lhsDistance = abs((AgentEffort.allCases.firstIndex(of: lhs) ?? 0) - targetIndex)
                let rhsDistance = abs((AgentEffort.allCases.firstIndex(of: rhs) ?? 0) - targetIndex)
                return lhsDistance < rhsDistance
            }
            if let closest { return closest }
        }
        if supported.contains(.medium) { return .medium }
        return supported.first ?? Self.defaultEffort
    }

    /// The app's default effort projected into `provider`'s supported levels.
    func resolvedDefaultEffort(for provider: AgentProviderKind) -> AgentEffort {
        Self.resolvedEffort(defaultEffort, for: provider)
    }

    /// Whether the chat list moves rather than jumps: a row easing between
    /// heights as its content changes, and a newly arrived one growing into
    /// place.
    /// Separate from `animateCharacterReveal`: both are size changes the
    /// list's bottom anchor reacts to, so they carry the higher risk of the
    /// two and have to be killable on their own.
    var animateChatMotion: Bool {
        didSet {
            defaults.set(animateChatMotion, forKey: Key.animateChatMotion)
        }
    }

    /// Whether an edit animates what it moves in the composer and Markdown
    /// tabs: lines, their marks, chips, and the composer's height. Starts as
    /// `animateChatMotion` was, since that once covered these.
    var animateTypedText: Bool {
        didSet {
            defaults.set(animateTypedText, forKey: Key.animateTypedText)
        }
    }

    /// Whether streamed text arrives a character at a time rather than a
    /// delta at a time.
    var animateCharacterReveal: Bool {
        didSet {
            defaults.set(animateCharacterReveal, forKey: Key.animateCharacterReveal)
        }
    }

    /// Whether every turn, live or finished, starts with its work folded
    /// behind its toggle row. Off, every turn starts expanded, and its row
    /// still folds it by hand.
    var collapsesFinishedTurns: Bool {
        didSet {
            defaults.set(collapsesFinishedTurns, forKey: Key.collapsesFinishedTurns)
        }
    }

    #if DEBUG
    var showsCodexProgressInInfoPane: Bool {
        didSet { defaults.set(showsCodexProgressInInfoPane, forKey: Key.showsCodexProgressInInfoPane) }
    }
    #else
    let showsCodexProgressInInfoPane = false
    #endif

    static let accentPaletteSlotRange = ThemeChrome.paletteSlots
    /// Stored for the system accent, so an absent key still means first launch.
    private static let systemAccentSentinel = -1
    /// Stored for an extended accent. Out of range, so an older build shows
    /// the system accent.
    private static let extendedAccentSentinel = -2

    private static let systemAccentRaw = "system"

    /// The palette color the accent comes from, or nil for the system accent.
    /// A palette color rather than a resolved one, so a light/dark theme pair
    /// gives each appearance its own palette's version of it. First launch
    /// picks the slot closest to the system accent.
    var accentTint: SidebarTint? {
        didSet {
            if accentTint == .text { accentTint = nil }
            defaults.set(accentTint?.rawValue ?? Self.systemAccentRaw, forKey: Key.accentTintRaw)
            switch accentTint {
            case nil: defaults.set(Self.systemAccentSentinel, forKey: Key.accentPaletteSlot)
            case .palette(let slot): defaults.set(slot, forKey: Key.accentPaletteSlot)
            case .extended: defaults.set(Self.extendedAccentSentinel, forKey: Key.accentPaletteSlot)
            case .text: break
            }
        }
    }

    /// The theme's text color is no accent, so it reads as the system one.
    /// The setter applies the same rule.
    private static func accentTint(rawValue: String) -> SidebarTint? {
        switch SidebarTint(rawValue: rawValue) {
        case nil, .text: nil
        case let tint: tint
        }
    }

    /// Whether the pickers offer, and color matching considers, the extended palette.
    var usesExtendedPalette: Bool {
        didSet { defaults.set(usesExtendedPalette, forKey: Key.usesExtendedPalette) }
    }

    /// The Google Cloud project remote devices are reserved in, when more than one is ready.
    var remoteDeviceProjectID: String? {
        didSet {
            defaults.set(remoteDeviceProjectID, forKey: Key.remoteDeviceProjectID)
        }
    }

    /// The task Settings opened for `android auth login`, so the next Sign In replaces it.
    var remoteDeviceSignInTaskID: UUID? {
        didSet {
            defaults.set(remoteDeviceSignInTaskID?.uuidString, forKey: Key.remoteDeviceSignInTaskID)
        }
    }

    /// Master toggle for GitHub PR status in the sidebar. The feature makes
    /// network calls, so it must be opt-outable; on by default.
    var showsPullRequestStatus: Bool {
        didSet {
            defaults.set(showsPullRequestStatus, forKey: Key.showsPullRequestStatus)
        }
    }

    /// Master toggle for Linear issue lines. Like PR status it makes network
    /// calls, so it must be opt-outable; on by default.
    var showsLinearIssues: Bool {
        didSet {
            defaults.set(showsLinearIssues, forKey: Key.showsLinearIssues)
        }
    }

    var showsBareIssueIDsAsChips: Bool {
        didSet {
            defaults.set(showsBareIssueIDsAsChips, forKey: Key.showsBareIssueIDsAsChips)
        }
    }

    /// The team keys whose bare `PLUME-123` becomes a chip.
    func bareIssueTeamKeys(_ teamKeys: Set<String>) -> Set<String> {
        showsBareIssueIDsAsChips ? teamKeys : []
    }

    /// Runs once. The theme palette holds twice as many colors with the
    /// extended palette, so Linear matching moves onto it whatever was stored,
    /// and an extended-palette choice stored while testing it is cleared.
    private static func migrateToExtendedPalette(_ defaults: UserDefaults) {
        guard !defaults.bool(forKey: Key.didMigrateToExtendedPalette) else { return }
        defaults.set(LinearStateColorStrategy.themePalette.rawValue, forKey: Key.linearStateColorsRaw)
        defaults.removeObject(forKey: Key.usesExtendedPalette)
        defaults.set(true, forKey: Key.didMigrateToExtendedPalette)
    }

    var linearStateColors: LinearStateColorStrategy {
        didSet {
            defaults.set(linearStateColors.rawValue, forKey: Key.linearStateColorsRaw)
        }
    }

    /// Whether a colored task draws a bar of its color at its row's leading edge.
    var sidebarShowsTaskColorBar: Bool {
        didSet {
            defaults.set(sidebarShowsTaskColorBar, forKey: Key.sidebarShowsTaskColorBar)
        }
    }

    /// Whether a colored task's name is drawn in its color.
    var sidebarColorsTaskNames: Bool {
        didSet {
            defaults.set(sidebarColorsTaskNames, forKey: Key.sidebarColorsTaskNames)
        }
    }

    var sidebarBoldTaskNames: Bool {
        didSet {
            defaults.set(sidebarBoldTaskNames, forKey: Key.sidebarBoldTaskNames)
        }
    }

    /// Bolds an agent header's title in the sidebar while it needs the user.
    var sidebarBoldsAgentsNeedingAttention: Bool {
        didSet {
            defaults.set(sidebarBoldsAgentsNeedingAttention, forKey: Key.sidebarBoldsAgentsNeedingAttention)
        }
    }

    /// Shows the sidebar's credit and Fable readings even while they have
    /// nothing to report.
    var alwaysShowsCreditAndFableQuota: Bool {
        didSet {
            defaults.set(alwaysShowsCreditAndFableQuota, forKey: Key.alwaysShowsCreditAndFableQuota)
        }
    }

    /// Whether a Claude Code chat tab whose user never turned Remote Control
    /// on or off turns it on when it starts a new conversation, a fork or a
    /// child session included. A resume never takes it.
    var newSessionRemoteControl: NewSessionRemoteControl {
        didSet {
            defaults.set(newSessionRemoteControl.rawValue, forKey: Key.newSessionRemoteControlRaw)
        }
    }

    /// Whether `ClaudeUsagePoller` asks Claude Code for the credit spend and
    /// the Fable window.
    var readsClaudeUsage: Bool {
        didSet {
            defaults.set(readsClaudeUsage, forKey: Key.readsClaudeUsage)
        }
    }

    /// Whether a colored task's icon is drawn in its color.
    var sidebarColorsTaskIcons: Bool {
        didSet {
            defaults.set(sidebarColorsTaskIcons, forKey: Key.sidebarColorsTaskIcons)
        }
    }

    /// Whether the icon picker's Popular grid offers filled symbols.
    var sidebarSuggestsFilledIcons: Bool {
        didSet {
            defaults.set(sidebarSuggestsFilledIcons, forKey: Key.sidebarSuggestsFilledIcons)
        }
    }

    /// Whether sidebar icons render with a second, lighter tone.
    var sidebarTwoToneIcons: Bool {
        didSet {
            defaults.set(sidebarTwoToneIcons, forKey: Key.sidebarTwoToneIcons)
        }
    }

    /// Custom icons last chosen for a group or task, most recent first.
    var recentSidebarIcons: [String] {
        didSet {
            defaults.set(recentSidebarIcons, forKey: Key.recentSidebarIcons)
        }
    }

    /// Expanded pins the side pane beside the chat while the window has room
    /// for it (`InfoPaneLayout.showsBeside`). A narrower window opens it on
    /// demand instead, which this never records.
    var infoPaneState: InfoPaneState {
        didSet {
            defaults.set(infoPaneState.rawValue, forKey: Key.infoPaneStateRaw)
        }
    }

    /// One width for every chat's side pane, set by dragging its leading
    /// edge.
    var infoPaneWidth: CGFloat {
        didSet {
            defaults.set(Double(infoPaneWidth), forKey: Key.infoPaneWidth)
        }
    }

    /// Whether the info pane's subagent section lists titles and captions,
    /// rather than one status glyph per subagent.
    var infoPaneSubagentsExpanded: Bool {
        didSet {
            defaults.set(infoPaneSubagentsExpanded, forKey: Key.infoPaneSubagentsExpanded)
        }
    }

    /// Whether the info pane's Workflows section lists its runs, rather than
    /// one status glyph per run.
    var infoPaneWorkflowsExpanded: Bool {
        didSet {
            defaults.set(infoPaneWorkflowsExpanded, forKey: Key.infoPaneWorkflowsExpanded)
        }
    }

    var infoPaneLinearExpanded: Bool {
        didSet {
            defaults.set(infoPaneLinearExpanded, forKey: Key.infoPaneLinearExpanded)
        }
    }

    var infoPaneLinksExpanded: Bool {
        didSet {
            defaults.set(infoPaneLinksExpanded, forKey: Key.infoPaneLinksExpanded)
        }
    }

    /// Whether the info pane lists its background tasks when there is more
    /// than one; a single task always shows as its own row.
    var infoPaneBackgroundTasksExpanded: Bool {
        didSet {
            defaults.set(infoPaneBackgroundTasksExpanded, forKey: Key.infoPaneBackgroundTasksExpanded)
        }
    }

    var infoPaneArtifactsExpanded: Bool {
        didSet {
            defaults.set(infoPaneArtifactsExpanded, forKey: Key.infoPaneArtifactsExpanded)
        }
    }

    var infoPaneSessionsExpanded: Bool {
        didSet {
            defaults.set(infoPaneSessionsExpanded, forKey: Key.infoPaneSessionsExpanded)
        }
    }

    var infoPaneParentSessionExpanded: Bool {
        didSet {
            defaults.set(infoPaneParentSessionExpanded, forKey: Key.infoPaneParentSessionExpanded)
        }
    }

    var infoPaneLinkedPullRequestsExpanded: Bool {
        didSet {
            defaults.set(infoPaneLinkedPullRequestsExpanded, forKey: Key.infoPaneLinkedPullRequestsExpanded)
        }
    }

    var infoPaneFoldersExpanded: Bool {
        didSet {
            defaults.set(infoPaneFoldersExpanded, forKey: Key.infoPaneFoldersExpanded)
        }
    }

    var infoPaneStackExpanded: Bool {
        didSet {
            defaults.set(infoPaneStackExpanded, forKey: Key.infoPaneStackExpanded)
        }
    }

    /// The Work section's subsection for work beside the stack.
    var infoPaneOtherWorkExpanded: Bool {
        didSet {
            defaults.set(infoPaneOtherWorkExpanded, forKey: Key.infoPaneOtherWorkExpanded)
        }
    }

    nonisolated static let openedStackFoldLimit = 200

    /// Branches in stack folds the user opened, oldest first. One flat list,
    /// so the oldest across every repository goes first past the limit.
    private(set) var openedStackFolds: [OpenedStackFold] {
        didSet {
            defaults.set(openedStackFolds.map(\.plist), forKey: Key.openedStackFolds)
        }
    }

    func openedStackBranches(in commonDirectory: String) -> Set<String> {
        Set(openedStackFolds.filter { $0.commonDirectory == commonDirectory }.map(\.branch))
    }

    func openStackFold(_ branches: [String], in commonDirectory: String) {
        let added = branches.map { OpenedStackFold(commonDirectory: commonDirectory, branch: $0) }
        var folds = openedStackFolds.filter { !added.contains($0) } + added
        folds.removeFirst(max(0, folds.count - Self.openedStackFoldLimit))
        openedStackFolds = folds
    }

    func closeStackFold(_ branches: [String], in commonDirectory: String) {
        let removed = Set(branches)
        openedStackFolds.removeAll { $0.commonDirectory == commonDirectory && removed.contains($0.branch) }
    }

    /// How much say Plume has over system sleep. `auto` holds the Mac awake
    /// only while `KeepAwakeCoordinator` finds a reason.
    var keepAwakeMode: KeepAwakeMode {
        didSet {
            defaults.set(keepAwakeMode.rawValue, forKey: Key.keepAwakeModeRaw)
        }
    }

    /// Unified or side by side, for every review's diff.
    var reviewDiffLayout: ReviewDiffLayout {
        didSet {
            defaults.set(reviewDiffLayout.rawValue, forKey: Key.reviewDiffLayoutRaw)
        }
    }

    /// Whether every review shows its file list beside the diff.
    var reviewShowsFileList: Bool {
        didSet {
            defaults.set(reviewShowsFileList, forKey: Key.reviewShowsFileList)
        }
    }

    /// Whether keep-awake also applies on battery power. Off by default: the
    /// OS may ignore a sleep assertion on battery anyway, and draining a
    /// laptop the user walked away from is the worse failure.
    var keepsAwakeOnBattery: Bool {
        didSet {
            defaults.set(keepsAwakeOnBattery, forKey: Key.keepsAwakeOnBattery)
        }
    }

    /// Battery percentage at or below which keep-awake stops holding, even
    /// when `keepsAwakeOnBattery` is on. 0 means no cutoff.
    var keepAwakeBatteryCutoffPercent: Int {
        didSet {
            let clamped = min(max(keepAwakeBatteryCutoffPercent, 0), 100)
            if clamped != keepAwakeBatteryCutoffPercent {
                keepAwakeBatteryCutoffPercent = clamped
                return
            }
            defaults.set(keepAwakeBatteryCutoffPercent, forKey: Key.keepAwakeBatteryCutoffPercent)
        }
    }

    /// Whether a hold also keeps the Mac awake through a lid close, via the
    /// `PlumeSleepHelper` daemon. Rides on top of a hold, so on battery it
    /// also needs `keepsAwakeOnBattery`.
    var keepsAwakeWithLidClosed: Bool {
        didSet {
            defaults.set(keepsAwakeWithLidClosed, forKey: Key.keepsAwakeWithLidClosed)
        }
    }

    /// Labs: the macOS VM pool, in the device picker and over `plume devices --kind=vm`.
    var labsVMsEnabled: Bool {
        didSet {
            defaults.set(labsVMsEnabled, forKey: Key.labsVMsEnabled)
        }
    }

    var labsIssuesEnabled: Bool {
        didSet { defaults.set(labsIssuesEnabled, forKey: Key.labsIssuesEnabled) }
    }

    /// Labs: review tabs, for a task's changes and GitHub pull requests.
    var labsReviewEnabled: Bool {
        didSet {
            defaults.set(labsReviewEnabled, forKey: Key.labsReviewEnabled)
        }
    }

    /// Labs: web tabs, which show an artifact beside its chat. Off opens no
    /// new ones and leaves open ones alone.
    var labsWebTabsEnabled: Bool {
        didSet {
            defaults.set(labsWebTabsEnabled, forKey: Key.labsWebTabsEnabled)
        }
    }

    /// What the on-device model says about a collapsed turn.
    var turnSummaryMode: TurnSummaryMode {
        didSet {
            defaults.set(turnSummaryMode.rawValue, forKey: Key.turnSummaryMode)
        }
    }

    /// The most iOS Simulators booted at once, hand-booted ones included. `plume devices` reads
    /// it from this domain, so it applies with the app closed.
    var maxConcurrentSimulators: Int {
        didSet {
            // Assigning inside didSet doesn't run didSet again, so the write below must use the clamped value.
            let clamped = DeviceLimits.clampedMaxSimulators(maxConcurrentSimulators)
            if clamped != maxConcurrentSimulators { maxConcurrentSimulators = clamped }
            defaults.set(clamped, forKey: DeviceLimits.maxSimulatorsKey)
        }
    }

    var maxConcurrentEmulators: Int {
        didSet {
            let clamped = DeviceLimits.emulators.clamped(maxConcurrentEmulators)
            if clamped != maxConcurrentEmulators { maxConcurrentEmulators = clamped }
            defaults.set(clamped, forKey: DeviceLimits.emulators.key)
        }
    }

    var maxConcurrentVMs: Int {
        didSet {
            let clamped = DeviceLimits.vms.clamped(maxConcurrentVMs)
            if clamped != maxConcurrentVMs { maxConcurrentVMs = clamped }
            defaults.set(clamped, forKey: DeviceLimits.vms.key)
        }
    }

    var maxBootedDevices: Int {
        didSet {
            let clamped = DeviceLimits.total.clamped(maxBootedDevices)
            if clamped != maxBootedDevices { maxBootedDevices = clamped }
            defaults.set(clamped, forKey: DeviceLimits.total.key)
        }
    }

    /// Whether Remote Control on its own holds the Mac awake. Off, a tab is
    /// a reason only for work it is doing itself — being driven remotely
    /// stops counting, and stops promoting a waiting tab to a reason.
    var keepsAwakeForRemoteControl: Bool {
        didSet {
            defaults.set(keepsAwakeForRemoteControl, forKey: Key.keepsAwakeForRemoteControl)
        }
    }

    /// Whether Remote Control still holds the Mac awake on battery, when
    /// `keepsAwakeOnBattery` allows holds there. On by default, so enabling
    /// battery holds covers Remote Control too.
    var keepsAwakeForRemoteControlOnBattery: Bool {
        didSet {
            defaults.set(keepsAwakeForRemoteControlOnBattery, forKey: Key.keepsAwakeForRemoteControlOnBattery)
        }
    }

    /// Debug builds only: the live power readout at the bottom of the Keep
    /// Awake popover, which polls while shown.
    var showsKeepAwakeDebugReadout: Bool {
        didSet {
            defaults.set(showsKeepAwakeDebugReadout, forKey: Key.showsKeepAwakeDebugReadout)
        }
    }

    /// The thermal level at or above which the lid-closed override releases,
    /// leaving the plain sleep assertion in place.
    var lidClosedThermalCutoff: ThermalCutoffLevel {
        didSet {
            defaults.set(lidClosedThermalCutoff.rawValue, forKey: Key.lidClosedThermalCutoffRaw)
        }
    }

    /// Whether a tab finishing its turn posts a notification. Off by default:
    /// a turn ends every time the agent stops talking, so notifying on each
    /// one is far chattier than the states that actually need an answer.
    var notifiesOnTurnEnd: Bool {
        didSet {
            defaults.set(notifiesOnTurnEnd, forKey: Key.notifiesOnTurnEnd)
        }
    }

    /// Whether a tab that needs the user — a question, a permission, a plan
    /// to approve, an error — posts a notification. On by default.
    var notifiesWhenNeeded: Bool {
        didSet {
            defaults.set(notifiesWhenNeeded, forKey: Key.notifiesWhenNeeded)
        }
    }

    /// The user's chord for each rebindable menu command. Read by
    /// `PlumeShortcuts`, so a change here moves both the menu item and what
    /// `TerminalShortcutMonitor` claims back from a focused terminal.
    var shortcutBindings: ShortcutBindings {
        didSet {
            defaults.set(try? JSONEncoder().encode(shortcutBindings), forKey: Key.shortcutBindings)
            shortcutBindingsContinuation?.yield(shortcutBindings)
        }
    }

    private var shortcutBindingsContinuation: AsyncStream<ShortcutBindings>.Continuation?

    /// Settings ▸ Projects. The `plume wt` tool reads the same key from this
    /// app's domain (`UserDefaultsProjectSettingsSource`), so it is stored in
    /// the tool's own JSON shape.
    var projectsConfiguration: ProjectsConfiguration {
        didSet {
            defaults.set(try? JSONEncoder().encode(projectsConfiguration), forKey: ProjectsConfiguration.userDefaultsKey)
        }
    }

    /// Settings ▸ Command line. `plume wt` reads the same key from this app's
    /// domain (`UserDefaultsProjectSettingsSource`).
    var nerdFontMode: NerdFontMode {
        didSet { defaults.set(nerdFontMode.rawValue, forKey: NerdFontMode.userDefaultsKey) }
    }

    /// False until the mode is chosen, imported from git config, or migrated.
    var hasStoredNerdFontMode: Bool {
        defaults.object(forKey: NerdFontMode.userDefaultsKey) != nil
    }

    /// Moves the retired Settings ▸ Integrations ignored-checks list into
    /// Projects, then deletes it, so this runs once.
    func migrateLegacyIgnoredPendingChecks() {
        guard let legacy = defaults.stringArray(forKey: Key.legacyIgnoredPendingChecks) else { return }
        projectsConfiguration = Self.addingLegacyIgnoredPendingChecks(legacy, to: projectsConfiguration)
        defaults.removeObject(forKey: Key.legacyIgnoredPendingChecks)
    }

    /// The retired global destination becomes the defaults row's, unless the
    /// row already has one.
    nonisolated static func migratingPullRequestDestination(
        legacy: String,
        into configuration: ProjectsConfiguration
    ) -> ProjectsConfiguration {
        var updated = configuration
        if updated.defaults.pullRequestDestination == nil {
            updated.defaults.pullRequestDestination = PullRequestDestination(rawValue: legacy)
        }
        return updated
    }

    /// `names` appended to the defaults row's list and to every project
    /// row that sets its own, skipping blanks and names already there. The
    /// legacy list applied everywhere, and a project's list replaces the
    /// inherited one rather than adding to it.
    nonisolated static func addingLegacyIgnoredPendingChecks(
        _ names: [String],
        to configuration: ProjectsConfiguration
    ) -> ProjectsConfiguration {
        let additions = names.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !additions.isEmpty else { return configuration }
        func appending(to list: [String]) -> [String] {
            var list = list
            for name in additions where !list.contains(name) { list.append(name) }
            return list
        }
        var updated = configuration
        updated.defaults.ignoredPendingChecks = appending(to: configuration.defaults.ignoredPendingChecks ?? [])
        for (root, settings) in configuration.repositories {
            guard let own = settings.ignoredPendingChecks else { continue }
            updated.repositories[root]?.ignoredPendingChecks = appending(to: own)
        }
        return updated
    }

    /// The bindings now, then every later set. `AppDelegate` writes each onto
    /// the menu; observation alone cannot, because the menu is built from a
    /// `Commands` body that SwiftUI never re-evaluates.
    ///
    /// One consumer only — a second call replaces the first's continuation.
    var shortcutBindingsStream: AsyncStream<ShortcutBindings> {
        AsyncStream { continuation in
            continuation.yield(shortcutBindings)
            shortcutBindingsContinuation = continuation
        }
    }

    /// Whether the Full Disk Access explanation has been shown. Set once the
    /// sheet is dismissed, however it is dismissed — the point is to explain
    /// the permission before an agent trips it, not to nag until it is
    /// granted.
    var hasPromptedForFullDiskAccess: Bool {
        didSet {
            defaults.set(hasPromptedForFullDiskAccess, forKey: Key.hasPromptedForFullDiskAccess)
        }
    }

    /// Set by Not Now on Home's offer to install the bundled skills. Settings
    /// still offers them.
    var bundledSkillsPromptDismissed: Bool {
        didSet {
            defaults.set(bundledSkillsPromptDismissed, forKey: Key.bundledSkillsPromptDismissed)
        }
    }

    var transcriptRetentionOfferDismissed: Bool {
        didSet {
            defaults.set(transcriptRetentionOfferDismissed, forKey: Key.transcriptRetentionOfferDismissed)
        }
    }

    /// The model a new Claude tab runs on: the pinned default, else what the
    /// CLI's own settings configure. Nil when neither names one.
    var resolvedDefaultModel: AgentModel? {
        defaultClaudeModel.pinnedModel ?? ClaudeCodeSettingsResolver.resolvedDefaultModel()
    }

    /// Resolves `defaultPermissionMode` to an actual `PermissionMode`,
    /// consulting `~/.claude/settings.json` when following Claude Code.
    var resolvedDefaultPermissionMode: PermissionMode? {
        switch defaultPermissionMode {
        case .followClaudeCode:
            return ClaudeCodeSettingsResolver.resolvedDefaultPermissionMode(settingsPath: claudeSettingsPath)
        default:
            return defaultPermissionMode.permissionMode
        }
    }

    /// The default a terminal tab inherits, which can be left to the CLI.
    var terminalDefaultPermissionMode: PermissionMode? {
        switch defaultPermissionMode {
        case .followClaudeCode:
            return ClaudeCodeSettingsResolver.terminalDefaultPermissionMode(settingsPath: claudeSettingsPath)
        default:
            return defaultPermissionMode.permissionMode
        }
    }

    /// Whether the permission-mode pickers offer `bypassPermissions`. Off by
    /// default; a mode or default already stored as bypass still decodes and
    /// displays correctly regardless of this setting.
    var showsBypassPermissions: Bool {
        didSet {
            defaults.set(showsBypassPermissions, forKey: Key.showsBypassPermissions)
        }
    }

    /// Whether the Codex permission pickers offer full access.
    var showsCodexFullAccess: Bool {
        didSet {
            defaults.set(showsCodexFullAccess, forKey: Key.showsCodexFullAccess)
        }
    }

    var automaticallyChecksForUpdates: Bool {
        didSet {
            defaults.set(automaticallyChecksForUpdates, forKey: Key.automaticallyChecksForUpdates)
        }
    }

    var updateChannel: UpdateChannel {
        didSet {
            defaults.set(updateChannel.rawValue, forKey: Key.updateChannelRaw)
        }
    }

}

enum UpdateChannel: String, CaseIterable, Identifiable {
    case stable
    case beta

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .stable: "Stable (default)"
        case .beta: "Beta"
        }
    }

    /// The `<sparkle:channel>` names Sparkle may offer. An item with no
    /// channel tag is always allowed, which is every stable release.
    var sparkleChannels: Set<String> {
        switch self {
        case .stable: []
        case .beta: ["beta"]
        }
    }
}

enum ComposerSendKey: String {
    case returnKey
    case commandReturn
}

enum LinearStateColorStrategy: String, CaseIterable {
    /// The terminal palette hue nearest Linear's color.
    case themePalette
    /// Linear's own hue, with its lightness pulled between the background and
    /// the text color.
    case ensureContrast

    var label: String {
        switch self {
        case .themePalette: "Map to theme palette"
        case .ensureContrast: "Ensure contrast"
        }
    }
}

enum NewSessionRemoteControl: String, CaseIterable {
    /// Follows Claude Code's `remoteControlAtStartup`, which `claude -p`
    /// reports but never acts on.
    case followClaudeCode
    case on
    case off
}

enum QueuedMessageDelivery: String, CaseIterable {
    /// Plume holds the message and sends it as a new turn after `result`.
    case endOfTurn
    /// Written at once with `priority: "next"`, so the CLI folds it into the
    /// running turn at its next model request.
    case afterToolCall
}

nonisolated struct OpenedStackFold: Equatable, Sendable {
    let commonDirectory: String
    let branch: String

    var plist: [String: String] { ["commonDirectory": commonDirectory, "branch": branch] }

    init(commonDirectory: String, branch: String) {
        self.commonDirectory = commonDirectory
        self.branch = branch
    }

    init?(plist: [String: String]) {
        guard let commonDirectory = plist["commonDirectory"], let branch = plist["branch"] else { return nil }
        self.init(commonDirectory: commonDirectory, branch: branch)
    }
}
