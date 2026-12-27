import AppKit
import Testing
@testable import Plume

struct ClaudeModelCatalogTests {
    @Test func catalogUsesAdvertisedTokensAndLabels() {
        let catalog = ClaudeModelCatalog(payload: [
            "models": .array([
                .object(["value": .string("default"), "resolvedModel": .string("claude-opus-5-5")]),
                .object(["value": .string("sonnet"), "resolvedModel": .string("claude-sonnet-5-5"),
                         "displayName": .string("Sonnet")]),
                .object(["value": .string("claude-fable-5-2[1m]"), "resolvedModel": .string("claude-fable-5-2"),
                         "displayName": .string("Fable")]),
                .object(["value": .string("sonnet"), "displayName": .string("Duplicate")]),
                .object(["value": .string("custom/agent"), "displayName": .string("Custom Agent")]),
                .object(["value": .string("invalid\nmodel")]),
            ])
        ])

        #expect(catalog?.defaultModel == .opus5dot5)
        #expect(catalog?.models == [
            AgentModel(id: "sonnet", label: "Sonnet 5.5"),
            AgentModel(id: "claude-fable-5-2[1m]", label: "Fable 5.2"),
            AgentModel(id: "custom/agent", label: "Custom Agent"),
        ])
        #expect(catalog?.resolvedIDs == [
            "sonnet": "claude-sonnet-5-5",
            "claude-fable-5-2[1m]": "claude-fable-5-2",
            "custom/agent": "custom/agent",
        ])
    }

    @Test func onlyTheDefaultIsDistinctFromAnUnavailableCatalog() {
        #expect(ClaudeModelCatalog(payload: [:]) == nil)
        let catalog = ClaudeModelCatalog(payload: ["models": .array([.object(["value": .string("default")])])])
        #expect(catalog?.models == [])
    }

    @Test @MainActor func pinnedCatalogAliasKeepsItsLaunchToken() {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        tab.model = AgentModel(id: "sonnet", label: "Sonnet 5.5")
        tab.isModelUserChosen = true
        #expect(tab.model?.token == "sonnet")
    }

    // MARK: - Effort levels

    @Test func effortLevelsFollowWhatEachModelReports() throws {
        let levels = ["low", "medium", "high", "max"].map(JSONValue.string)
        let catalog = try #require(ClaudeModelCatalog(payload: ["models": .array([
            .object(["value": .string("opus"), "resolvedModel": .string("claude-opus-4-6"),
                     "supportsEffort": .bool(true), "supportedEffortLevels": .array(levels)]),
            .object(["value": .string("claude-haiku-4-5-20251001"),
                     "resolvedModel": .string("claude-haiku-4-5-20251001")]),
        ])]))

        #expect(catalog.effortLevels(for: .opus) == [.low, .medium, .high, .max])
        #expect(catalog.effortLevels(for: AgentModel(unrecognizedID: "claude-opus-4-6[1m]")) == [.low, .medium, .high, .max])
        #expect(catalog.effortLevels(for: .haiku4dot5At200K) == [])
        #expect(catalog.effortLevels(for: .sonnet5) == nil)
    }

    @Test func effortSupportWithoutLevelsAllowsThemAll() throws {
        let catalog = try #require(ClaudeModelCatalog(payload: ["models": .array([
            .object(["value": .string("claude-opus-4-6"), "supportsEffort": .bool(true)]),
        ])]))

        #expect(catalog.effortLevels(for: AgentModel(unrecognizedID: "claude-opus-4-6")) == AgentProviderKind.claudeCode.efforts)
    }

    @Test func aCatalogWithoutEffortSupportSaysNothing() throws {
        #expect(try Self.catalog().effortLevels(for: .opus5dot6) == nil)
    }

    // MARK: - Current models

    /// Claude Code 2.1.355's list, with previous versions beside the current
    /// ones and the account's recommendation behind the newest Opus.
    static func catalog(launch: ClaudeModelCatalog.LaunchSettings? = nil, extra: [(String, String)] = []) throws -> ClaudeModelCatalog {
        let entries = [
            ("default", "claude-opus-5-5"),
            ("opus", "claude-opus-5-6"), ("claude-opus-5-5", "claude-opus-5-5"),
            ("fable", "claude-fable-5-2"),
            ("sonnet", "claude-sonnet-5-6"), ("claude-sonnet-5-5", "claude-sonnet-5-5"),
            ("haiku", "claude-haiku-5-5"),
        ] + [
            "claude-fable-5-1", "claude-haiku-4-5-20251001", "claude-sonnet-5", "claude-opus-5",
            "claude-fable-5", "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6",
        ].map { ($0, $0) } + extra
        var catalog = try #require(ClaudeModelCatalog(payload: ["models": .array(entries.map { id, resolved in
            .object([
                "value": .string(id), "resolvedModel": .string(resolved),
                "displayName": .string(ModelDisplayName.parse(resolved)),
            ])
        })]))
        catalog.launchSettings = launch
        return catalog
    }

    @Test func currentModelsAreTheFirstOfEachFamily() throws {
        #expect(try Self.catalog().currentModels.map(\.label) == ["Opus 5.6", "Fable 5.2", "Sonnet 5.6", "Haiku 5.5"])
    }

    @Test func aFullIDCanBeAFamilysCurrentModel() throws {
        let catalog = try #require(ClaudeModelCatalog(payload: ["models": .array([
            .object(["value": .string("claude-fable-5-2[1m]"), "resolvedModel": .string("claude-fable-5-2")]),
            .object(["value": .string("claude-fable-5-1")]),
        ])]))
        #expect(catalog.currentModels.map(\.id) == ["claude-fable-5-2[1m]"])
    }

    @Test func aNewFamilyIsCurrentAndACustomModelIsNot() throws {
        let catalog = try Self.catalog(extra: [
            ("mythos", "claude-mythos-6"), ("opusplan", "claude-sonnet-5-6"), ("my-gateway/foo", "my-gateway/foo"),
        ])
        #expect(catalog.currentModels.map(\.id) == ["opus", "fable", "sonnet", "haiku", "mythos"])
    }

    @Test func aListOfOnlyCustomModelsStillHasATopLevel() throws {
        let entries = (0..<6).map { JSONValue.object(["value": .string("gateway/\($0)")]) }
        let catalog = try #require(ClaudeModelCatalog(payload: ["models": .array(entries)]))
        #expect(catalog.currentModels.count == ModelCycle.topLevelCount)
    }

    @Test(arguments: [
        ("claude-opus-5-6", "opus"), ("claude-haiku-4-5-20251001", "haiku"), ("opus[1m]", "opus"),
        ("us.anthropic.claude-opus-5-6-v1:0", "opus"), ("claude-3-5-sonnet-20241022", "sonnet"),
        ("custom/agent", nil), ("", nil),
    ] as [(String, String?)])
    func familyComesFromTheID(id: String, expected: String?) {
        #expect(ClaudeModelCatalog.family(ofID: id) == expected)
    }

    // MARK: - Starting model

    private func starting(
        _ launch: ClaudeModelCatalog.LaunchSettings?, configuredID: String? = nil, extra: [(String, String)] = []
    ) throws -> ClaudeStartingModel? {
        ClaudeStartingModel.resolve(catalog: try Self.catalog(launch: launch, extra: extra), configuredID: configuredID)
    }

    @Test func theConfiguredModelBeatsTheRecommendedOne() throws {
        let starting = try #require(try starting(.init(configuredID: "opus[1m]", modelID: "claude-opus-5-6")))
        #expect(starting.model.label == "Opus 5.6")
        #expect(starting.token == "opus[1m]")
    }

    @Test func nothingConfiguredUsesTheRecommendedModel() throws {
        let fallback = try starting(nil)
        #expect(fallback?.model == .opus5dot5)
        #expect(fallback?.token == "default")
        #expect(try starting(nil, configuredID: "default") == fallback)
        #expect(try starting(.init(configuredID: "default", modelID: "default")) == fallback)
        #expect(try starting(.init(configuredID: nil, modelID: "claude-opus-5-5"))?.model == .opus5dot5)
    }

    @Test func theUsersSettingStandsInWithoutTheCLIsAnswer() throws {
        let starting = try starting(nil, configuredID: "opus[1m]")
        #expect(starting?.model == .opus5dot6)
        #expect(starting?.token == "opus[1m]")
        #expect(ClaudeStartingModel.resolve(catalog: nil, configuredID: "opus[1m]")?.model == .opus)
        #expect(ClaudeStartingModel.resolve(catalog: nil, configuredID: nil) == nil)
    }

    /// `ANTHROPIC_MODEL` beats the setting, so the setting's alias would land
    /// on another model.
    @Test func anOverriddenSettingIsNotSent() throws {
        let starting = try starting(.init(configuredID: "sonnet", modelID: "claude-fable-5-1"))
        #expect(starting?.model == .fable5dot1)
        #expect(starting?.token == "claude-fable-5-1")
        let bare = try self.starting(.init(configuredID: "claude-opus-4-6[1m]", modelID: "claude-opus-4-6"))
        #expect(bare?.token == "claude-opus-4-6")
    }

    @Test func aPlanModeAliasIsSentAsWritten() throws {
        let starting = try starting(
            .init(configuredID: "opusplan", modelID: "claude-sonnet-5-6"),
            extra: [("opusplan", "claude-sonnet-5-6")]
        )
        #expect(starting?.model == .sonnet5dot6)
        #expect(starting?.token == "opusplan")
    }

    @Test func launchSettingsReadTheReply() {
        let payload: [String: JSONValue] = [
            "effective": .object(["model": .string("opus[1m]")]),
            "applied": .object(["model": .string("claude-opus-5-6"), "effort": .string("high")]),
        ]
        #expect(ClaudeModelCatalog.LaunchSettings(payload: payload) == .init(configuredID: "opus[1m]", modelID: "claude-opus-5-6"))
        #expect(ClaudeModelCatalog.LaunchSettings(payload: ["effective": .object([:])]) == nil)
    }

    // MARK: - Composer

    @MainActor private func composer(
        _ catalog: ClaudeModelCatalog, tab: TaskTab, followsClaudeCode: Bool = true, pinned: AgentModel? = nil
    ) -> ComposerSettings {
        tab.workingDirectoryPath = "/tmp/plume-model-catalog-tests"
        return ComposerSettings(
            session: nil, tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: pinned, followsClaudeCode: followsClaudeCode),
            claudeCatalogs: ClaudeModelCatalogStore(catalogs: ["/tmp/plume-model-catalog-tests": catalog])
        )
    }

    @Test @MainActor func menuListsCurrentModelsAndPutsTheRestInMore() throws {
        let catalog = try Self.catalog(launch: .init(configuredID: "opus[1m]", modelID: "claude-opus-5-6"))
        let state = composer(catalog, tab: TaskTab(kind: .agent, orderIndex: 0))
        let menu = ModelMenu.make(state: state, installed: [.claudeCode]) { _ in }

        let start = try #require(menu.items.firstIndex { $0.title == "Default (Opus 5.6)" })
        #expect(menu.items[(start + 1)...].prefix(5).map(\.title) == ["Opus 5.6", "Fable 5.2", "Sonnet 5.6", "Haiku 5.5", "More"])
        let more = try #require(menu.items[start + 5].submenu)
        #expect(more.items.filter { !$0.isSeparatorItem }.map(\.title) == [
            "Opus 5.5", "Sonnet 5.5", "Fable 5.1", "Haiku 4.5", "Sonnet 5", "Opus 5", "Fable 5",
            "Opus 4.8", "Opus 4.7", "Opus 4.6", "Other…",
        ])
    }

    @Test @MainActor func aTabWithoutItsOwnCatalogUsesTheUserLevelOne() throws {
        let catalog = try Self.catalog(launch: .init(configuredID: "opus[1m]", modelID: "claude-opus-5-6"))
        let state = ComposerSettings(
            session: nil, tab: TaskTab(kind: .agent, orderIndex: 0),
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus, followsClaudeCode: true),
            claudeCatalogs: ClaudeModelCatalogStore(catalogs: [ClaudeModelCatalogStore.userLevelDirectory.path: catalog])
        )
        #expect(state.defaultModel(for: .claudeCode)?.label == "Opus 5.6")
        #expect(state.topLevelModels(for: .claudeCode).map(\.label) == ["Opus 5.6", "Fable 5.2", "Sonnet 5.6", "Haiku 5.5"])
    }

    @Test @MainActor func cycleCoversTheCurrentModels() throws {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let state = composer(try Self.catalog(launch: .init(configuredID: nil, modelID: "claude-opus-5-6")), tab: tab)
        let visited = (0..<4).map { _ in
            state.cycleModel()
            return tab.modelRaw
        }
        #expect(visited == ["fable", "sonnet", "haiku", "opus"])
    }

    @Test @MainActor func aPinnedAliasNamesTheVersionItRuns() throws {
        let state = composer(
            try Self.catalog(), tab: TaskTab(kind: .agent, orderIndex: 0), followsClaudeCode: false, pinned: .sonnet
        )
        #expect(state.defaultModel == AgentModel(id: "sonnet[1m]", label: "Sonnet 5.6"))
    }
}
