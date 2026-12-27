import Foundation
import Testing
@testable import Plume

/// The composer controls' handoff: the tab's own values before a session
/// exists — which is what `AgentLauncher` launches from — and the session's
/// once one does.
@MainActor
struct ComposerSettingsTests {
    private func makeTab() -> TaskTab {
        TaskTab(kind: .agent, orderIndex: 0)
    }

    private func makeSession() -> HeadlessSession {
        HeadlessSession(tabID: UUID(), taskID: UUID())
    }

    /// Fixed rather than resolved from the real `~/.claude`, so the tests
    /// assert Plume's fallback order and not this machine's configuration.
    private let defaults = ComposerSettings.Defaults(
        permissionMode: .auto,
        effort: .medium,
        model: .fable
    )

    private func makeSettings(session: HeadlessSession?, tab: TaskTab) -> ComposerSettings {
        ComposerSettings(session: session, tab: tab, defaults: defaults)
    }

    @Test func readsTheTabBeforeASessionExists() {
        let tab = makeTab()
        tab.model = .opus
        tab.effort = .high
        tab.isEffortUserChosen = true
        tab.permissionMode = .plan
        let state = makeSettings(session: nil, tab: tab)

        #expect(state.isPreLaunch)
        #expect(state.model == .opus)
        #expect(state.effort == .high)
        #expect(state.permissionMode == .plan)
    }

    /// Pre-launch writes have to land on the tab: they are the only thing the
    /// launch reads, so a write that stayed in the view would be dropped.
    @Test func writesReachTheTabBeforeLaunch() {
        let tab = makeTab()
        let state = makeSettings(session: nil, tab: tab)

        state.setModel(.sonnet)
        state.setEffort(.max)
        state.setPermissionMode(.acceptEdits)

        #expect(tab.model == .sonnet)
        #expect(tab.effort == .max)
        #expect(tab.permissionMode == .acceptEdits)
    }

    @Test func readsTheSessionOnceOneExists() {
        let tab = makeTab()
        tab.model = .opus
        tab.permissionMode = .plan
        let session = makeSession()
        session.setModel(.sonnet)
        session.setPermissionMode(.bypassPermissions)
        let state = makeSettings(session: session, tab: tab)

        #expect(!state.isPreLaunch)
        #expect(state.model == .sonnet)
        #expect(state.permissionMode == .bypassPermissions)
    }

    @Test func modeAndModelReadAsUnconfirmedUntilInitReports() {
        let tab = makeTab()
        let session = makeSession()
        session.setPermissionMode(.plan)
        let state = makeSettings(session: session, tab: tab)

        #expect(state.isModeAndModelUnconfirmed)

        session.handle(.initialized(SessionInit(
            sessionID: "session-1",
            cwd: nil,
            model: "claude-opus-5",
            permissionMode: "acceptEdits",
            tools: [],
            slashCommands: []
        )))

        #expect(!state.isModeAndModelUnconfirmed)
    }

    /// A tab that never launched has nothing to confirm, so the pre-launch
    /// values read as the guess they are.
    @Test func preLaunchValuesAreUnconfirmed() {
        let state = makeSettings(session: nil, tab: makeTab())

        #expect(state.isModeAndModelUnconfirmed)
    }

    /// An untouched tab still launches on something, so every control names
    /// the value the launch will resolve to rather than going blank.
    @Test func unsetControlsShowTheResolvedDefaults() {
        let state = makeSettings(session: nil, tab: makeTab())

        #expect(state.model == .fable)
        #expect(state.effort == .medium)
        #expect(state.permissionMode == .auto)
        #expect(state.isModelDefaulted)
    }

    @Test func theTabBeatsTheDefault() {
        let tab = makeTab()
        tab.model = .sonnet
        tab.effort = .max
        tab.isEffortUserChosen = true
        tab.permissionMode = .plan
        let state = makeSettings(session: nil, tab: tab)

        #expect(state.model == .sonnet)
        #expect(state.effort == .max)
        #expect(state.permissionMode == .plan)
        #expect(!state.isModelDefaulted)
    }

    /// Displaying a default must not write one: the tab staying unset is what
    /// keeps `--model` off the command line.
    @Test func showingADefaultModelLeavesTheTabUnset() {
        let tab = makeTab()
        _ = makeSettings(session: nil, tab: tab).model

        #expect(tab.model == nil)
        #expect(!tab.isModelUserChosen)
    }

    /// Only a pick may pass `--model` to a resume.
    @Test func pickingAModelMarksItUserChosen() {
        let tab = makeTab()
        makeSettings(session: nil, tab: tab).setModel(.sonnet)

        #expect(tab.model == .sonnet)
        #expect(tab.isModelUserChosen)
    }

    /// The menu's Default item has to undo a pick completely — a leftover
    /// `isModelUserChosen` would keep `--model` on the command line.
    @Test func choosingDefaultUnpinsTheTab() {
        let tab = makeTab()
        let state = makeSettings(session: nil, tab: tab)
        state.setModel(.sonnet)

        state.clearModel()

        #expect(tab.model == nil)
        #expect(tab.modelRaw == nil)
        #expect(!tab.isModelUserChosen)
        #expect(state.model == defaults.model)
        #expect(state.isModelDefaulted)
    }

    /// A running conversation is already on some model, so Default switches it
    /// to the resolved one rather than leaving it wherever the pick left it.
    @Test func choosingDefaultMovesARunningSessionToTheResolvedModel() {
        let session = makeSession()
        session.setModel(.sonnet)
        let state = makeSettings(session: session, tab: makeTab())

        state.clearModel()

        #expect(session.model == defaults.model)
    }

    /// Tabs stored before the model list carried IDs hold a bare alias.
    @Test func aTabStoringABareAliasKeepsItsPlainModel() throws {
        let tab = makeTab()
        tab.modelRaw = "opus"

        #expect(try #require(tab.model).id == "claude-opus-5-6")
    }

    /// Round-tripping a pick through the store must not change which model it
    /// names, suffix included.
    @Test func aPickedModelSurvivesTheStore() throws {
        let tab = makeTab()
        tab.model = .opus

        #expect(tab.modelRaw == "opus[1m]")
        #expect(tab.model == .opus)
    }

    /// The Default menu item names the model the launch will resolve to.
    @Test func theDefaultModelIsTheResolvedOne() {
        #expect(makeSettings(session: nil, tab: makeTab()).defaultModel == defaults.model)
        let codexTab = makeTab()
        codexTab.provider = .codex
        #expect(makeSettings(session: nil, tab: codexTab).defaultModel(for: .claudeCode) == defaults.model)
    }

    @Test func providerCanChangeOnlyBeforeConversationStateExists() {
        let tab = makeTab()
        #expect(makeSettings(session: nil, tab: tab).canChangeProvider)

        tab.agentSessionID = "conversation"
        #expect(!makeSettings(session: nil, tab: tab).canChangeProvider)

        tab.agentSessionID = nil
        tab.sessionJSONLPath = "/tmp/conversation.jsonl"
        #expect(!makeSettings(session: nil, tab: tab).canChangeProvider)

        tab.sessionJSONLPath = nil
        #expect(!makeSettings(session: makeSession(), tab: tab).canChangeProvider)
    }

    @Test func providerSwitchClearsProviderSpecificChoices() {
        let tab = makeTab()
        tab.model = .opus
        tab.isModelUserChosen = true
        tab.effort = .max
        tab.isEffortUserChosen = true
        tab.permissionMode = .plan
        tab.codexCollaborationMode = .plan
        let state = makeSettings(session: nil, tab: tab)

        #expect(state.setProvider(.codex))

        #expect(tab.provider == .codex)
        #expect(tab.modelRaw == nil)
        #expect(!tab.isModelUserChosen)
        #expect(tab.effortRaw == nil)
        #expect(!tab.isEffortUserChosen)
        #expect(tab.permissionModeRaw == nil)
        #expect(tab.codexCollaborationMode == .default)
    }

    @Test func crossProviderModelPickChangesProviderAndPinsModel() {
        let tab = makeTab()
        let codexModel = AgentModel.codexSelectable[0]

        #expect(makeSettings(session: nil, tab: tab).setModel(codexModel, provider: .codex))

        #expect(tab.provider == .codex)
        #expect(tab.model == codexModel)
        #expect(tab.isModelUserChosen)

        let antigravityModel = AgentModel.antigravitySelectable[0]
        #expect(makeSettings(session: nil, tab: tab).setModel(antigravityModel, provider: .antigravity))

        #expect(tab.provider == .antigravity)
        #expect(tab.model == antigravityModel)
        #expect(tab.isModelUserChosen)
    }

    @Test func persistedConversationRejectsCrossProviderModelPick() {
        let tab = makeTab()
        tab.agentSessionID = "conversation"

        #expect(!makeSettings(session: nil, tab: tab).setModel(.codexSelectable[0], provider: .codex))
        #expect(!makeSettings(session: nil, tab: tab).setModel(.antigravitySelectable[0], provider: .antigravity))
        #expect(tab.provider == .claudeCode)
        #expect(tab.modelRaw == nil)
    }

    @Test func providerAwarePickStillChangesALiveModelWithinItsProvider() {
        let tab = makeTab()
        tab.agentSessionID = "conversation"
        let session = makeSession()
        let state = makeSettings(session: session, tab: tab)

        #expect(state.setModel(.sonnet, provider: .claudeCode))

        #expect(session.model == .sonnet)
        #expect(tab.model == .sonnet)
        #expect(tab.provider == .claudeCode)
    }

    /// A model the CLI reports that this build has no preset for still has to
    /// display, or the control would silently name the wrong model.
    @Test func anUnknownReportedModelDisplaysAsItsOwnID() throws {
        let session = makeSession()
        session.handle(.initialized(SessionInit(
            sessionID: "session-1",
            cwd: nil,
            model: "claude-next-7",
            permissionMode: "acceptEdits",
            tools: [],
            slashCommands: []
        )))
        let state = makeSettings(session: session, tab: makeTab())

        #expect(try #require(state.model).id == "claude-next-7")
    }

    @Test func antigravityPreLaunchEffortMatchesResolvedProviderDefault() {
        let tab = makeTab()
        tab.provider = .antigravity
        let xhighDefaults = ComposerSettings.Defaults(
            permissionMode: .auto,
            effort: .xhigh,
            model: .fable
        )
        let xhighState = ComposerSettings(session: nil, tab: tab, defaults: xhighDefaults)

        #expect(xhighState.effort == .xhigh)
        #expect(xhighState.effort == AppSettings.resolvedEffort(.xhigh, for: .antigravity))

        let maxDefaults = ComposerSettings.Defaults(
            permissionMode: .auto,
            effort: .max,
            model: .fable
        )
        let maxState = ComposerSettings(session: nil, tab: tab, defaults: maxDefaults)

        #expect(maxState.effort == .xhigh)
        #expect(maxState.effort == AppSettings.resolvedEffort(.max, for: .antigravity))
    }

    @Test func antigravityPreLaunchModeUsesAppSettingAndYieldsToExplicitTabOverride() {
        let suite = "ComposerSettingsTests.antigravityMode.\(UUID().uuidString)"
        let userDefaults = ScratchDefaults.make(suiteName: suite)!
        let appSettings = AppSettings(defaults: userDefaults, domainName: "", initialAccentPaletteSlot: { nil })
        appSettings.defaultAntigravityModeRaw = AgentPermissionPreset.antigravityPlan.id

        let dir = "/tmp/composer-antigravity-mode-\(UUID().uuidString)"
        let tab = makeTab()
        tab.provider = .antigravity
        TabDirectoryStore.shared.setDirectory(dir, forTab: tab.id)
        defer { TabDirectoryStore.shared.forget(tabID: tab.id) }

        let catalogStore = AntigravityCatalogStore()
        catalogStore.replace(
            tabID: tab.id,
            workingDirectory: dir,
            configuration: ACPRPC.SessionConfiguration(json: .object([
                "configOptions": .array([
                    .object([
                        "id": .string("mode"),
                        "category": .string("mode"),
                        "currentValue": .string("default"),
                        "options": .array([
                            .object(["value": .string("default"), "name": .string("Default")]),
                            .object(["value": .string("accept-edits"), "name": .string("Accept Edits")]),
                            .object(["value": .string("plan"), "name": .string("Plan Mode")])
                        ])
                    ])
                ])
            ]))
        )

        let state = ComposerSettings(
            session: nil,
            tab: tab,
            defaults: .resolved(task: nil, settings: appSettings),
            antigravityCatalogs: catalogStore
        )
        // Matched against catalog presets so catalog labels are preserved, winning over catalog's "default".
        #expect(state.permissionPreset == AgentPermissionPreset(id: "plan", label: "Plan Mode"))

        // Explicit user override on the tab beats the app setting.
        state.setPermissionPreset(.antigravityAcceptEdits)
        #expect(state.permissionPreset == .antigravityAcceptEdits)

        // Switching provider to Antigravity clears permissionModeRaw so the setting default applies.
        let switchedTab = makeTab()
        switchedTab.provider = .claudeCode
        switchedTab.permissionMode = .acceptEdits
        let switchedState = ComposerSettings(
            session: nil,
            tab: switchedTab,
            defaults: .resolved(task: nil, settings: appSettings)
        )
        #expect(switchedState.setProvider(.antigravity))
        #expect(switchedTab.permissionModeRaw == nil)
        #expect(switchedState.permissionPreset == .antigravityPlan)
    }

    @Test func antigravityDormantResumedAndChildTabsIgnoreNewTabModeDefault() {
        let suite = "ComposerSettingsTests.antigravityModeGate.\(UUID().uuidString)"
        let userDefaults = ScratchDefaults.make(suiteName: suite)!
        let appSettings = AppSettings(defaults: userDefaults, domainName: "", initialAccentPaletteSlot: { nil })
        appSettings.defaultAntigravityModeRaw = AgentPermissionPreset.antigravityPlan.id

        // Dormant resumed tab with no stored mode ignores the new-tab default.
        let resumedTab = makeTab()
        resumedTab.provider = .antigravity
        resumedTab.agentSessionID = "sess_existing"
        let resumedState = ComposerSettings(
            session: nil,
            tab: resumedTab,
            defaults: .resolved(task: nil, settings: appSettings)
        )
        #expect(resumedState.permissionPreset == .antigravityDefault)

        // Child tab with no stored mode ignores the new-tab default (matches AgentLauncher).
        let childTab = makeTab()
        childTab.provider = .antigravity
        childTab.parentTabID = UUID()
        let childState = ComposerSettings(
            session: nil,
            tab: childTab,
            defaults: .resolved(task: nil, settings: appSettings)
        )
        #expect(childState.permissionPreset == .antigravityDefault)
    }

    @Test func cycleProviderIncludesAntigravity() {
        let tab = makeTab()
        let state = makeSettings(session: nil, tab: tab)

        let allInstalled: Set<AgentProviderKind> = [.claudeCode, .codex, .antigravity]
        #expect(state.cycleProvider(installed: allInstalled))
        #expect(tab.provider == .codex)
        #expect(state.cycleProvider(installed: allInstalled))
        #expect(tab.provider == .antigravity)
        #expect(state.cycleProvider(installed: allInstalled))
        #expect(tab.provider == .claudeCode)

        let withoutCodex: Set<AgentProviderKind> = [.claudeCode, .antigravity]
        #expect(state.cycleProvider(installed: withoutCodex))
        #expect(tab.provider == .antigravity)
        #expect(state.cycleProvider(installed: withoutCodex))
        #expect(tab.provider == .claudeCode)
    }
}
