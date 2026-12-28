import Foundation
import Observation
import Testing

@testable import Plume

@MainActor
struct AntigravityCatalogStoreTests {
    @Test func parsesModernConfigOptionsAndLegacyModelsAndModesAndRejectsEmptyConfig() throws {
        // 1. Modern configOptions (including nested groups and fallback effort IDs)
        let modernConfig = ACPRPC.SessionConfiguration(json: .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "category": .string("model"),
                    "currentValue": .string("gemini-helium"),
                    "options": .array([
                        .object(["value": .string("gemini-4-neon"), "name": .string("Gemini Neon")]),
                        .object(["value": .string("gemini-4-carbon"), "name": .string("Gemini Carbon")]),
                        .object(["value": .string("gemini-helium"), "name": .string("Gemini Helium")]),
                        .object(["value": .string("gemini-4-hydrogen"), "name": .string("Gemini Hydrogen")])
                    ])
                ]),
                .object([
                    "id": .string("thought_level"),
                    "category": .string("thought_level"),
                    "currentValue": .string("xhigh"),
                    "options": .array([
                        .object(["value": .string("low"), "name": .string("Low")]),
                        .object(["value": .string("medium"), "name": .string("Medium")]),
                        .object(["value": .string("high"), "name": .string("High")]),
                        .object(["value": .string("xhigh"), "name": .string("X-High")])
                    ])
                ]),
                .object([
                    "id": .string("mode"),
                    "category": .string("mode"),
                    "currentValue": .string("plan"),
                    "options": .array([
                        .object(["value": .string("default"), "name": .string("Default")]),
                        .object(["value": .string("accept-edits"), "name": .string("Accept Edits")]),
                        .object(["value": .string("plan"), "name": .string("Plan")])
                    ])
                ])
            ])
        ]))

        let modern = try #require(AntigravityCatalog(configuration: modernConfig))
        #expect(modern.models == [
            AgentModel(id: "gemini-4-neon", label: "Gemini Neon"),
            AgentModel(id: "gemini-4-carbon", label: "Gemini Carbon"),
            AgentModel(id: "gemini-helium", label: "Gemini Helium"),
            AgentModel(id: "gemini-4-hydrogen", label: "Gemini Hydrogen")
        ])
        #expect(modern.defaultModel == AgentModel(id: "gemini-helium", label: "Gemini Helium"))
        #expect(modern.efforts == [.low, .medium, .high, .xhigh])
        #expect(modern.defaultEffort == .xhigh)
        #expect(modern.modes == [
            AgentPermissionPreset(id: "default", label: "Default"),
            AgentPermissionPreset(id: "accept-edits", label: "Accept Edits"),
            AgentPermissionPreset(id: "plan", label: "Plan")
        ])
        #expect(modern.defaultMode == AgentPermissionPreset(id: "plan", label: "Plan"))

        // 2. Legacy models & modes fields
        let legacyConfig = ACPRPC.SessionConfiguration(json: .object([
            "models": .object([
                "currentModelId": .string("gemini-4-carbon"),
                "availableModels": .array([
                    .object(["modelId": .string("gemini-4-neon"), "name": .string("Gemini Neon")]),
                    .object(["id": .string("gemini-4-carbon"), "name": .string("Gemini Carbon")])
                ])
            ]),
            "modes": .object([
                "currentModeId": .string("accept-edits"),
                "availableModes": .array([
                    .object(["id": .string("default"), "name": .string("Default")]),
                    .object(["id": .string("accept-edits"), "name": .string("Accept Edits")])
                ])
            ])
        ]))

        let legacy = try #require(AntigravityCatalog(configuration: legacyConfig))
        #expect(legacy.models.map(\.id) == ["gemini-4-neon", "gemini-4-carbon"])
        #expect(legacy.defaultModel?.id == "gemini-4-carbon")
        #expect(legacy.efforts.isEmpty)
        #expect(legacy.defaultEffort == nil)
        #expect(legacy.modes.map(\.id) == ["default", "accept-edits"])
        #expect(legacy.defaultMode?.id == "accept-edits")

        // 3. Empty or whitespace-only configuration returns nil
        #expect(AntigravityCatalog(configuration: ACPRPC.SessionConfiguration(json: .object([:]))) == nil)
        #expect(AntigravityCatalog(configuration: ACPRPC.SessionConfiguration(json: .object([
            "configOptions": .array([
                .object([
                    "id": .string("thought_level"),
                    "category": .string("thought_level"),
                    "currentValue": .string("   "),
                    "options": .array([
                        .object(["value": .string(""), "name": .string("Empty")])
                    ])
                ])
            ])
        ]))) == nil)
    }

    @Test func fallsBackToStaticLineupBeforeDiscovery() {
        let store = AntigravityCatalogStore()
        let tabID = UUID()

        #expect(store.models(for: tabID, workingDirectory: "/tmp/undiscovered") == AgentModel.antigravitySelectable)
        #expect(store.defaultModel(for: tabID, workingDirectory: "/tmp/undiscovered")?.id == "gemini-4-neon")
        #expect(store.efforts(for: tabID, workingDirectory: "/tmp/undiscovered") == [.low, .medium, .high, .xhigh])
        #expect(store.defaultEffort(for: tabID, workingDirectory: "/tmp/undiscovered") == nil)
        #expect(store.modes(for: tabID, workingDirectory: "/tmp/undiscovered") == AgentProviderKind.antigravity.permissionPresets)
        #expect(store.model(for: tabID, workingDirectory: "/tmp/undiscovered", id: "GEMINI-HELIUM")?.label == "Gemini Helium")
        #expect(store.model(for: tabID, workingDirectory: "/tmp/undiscovered", id: "unknown-model") == nil)
    }

    @Test func preLaunchRefreshViaEphemeralFakeBackendPopulatesCatalogWithoutPollutingSharedDebugStore() async throws {
        // Use a dedicated knobs key so concurrent FakeACPServerTests on the default bucket never collide.
        let env = [
            "PLUME_ACP_FAKE": "tools-and-diffs",
            "PLUME_ACP_FAKE_DELAY_MS": "7"
        ]
        let knobs = try #require(FakeACPKnobs.fromEnvironment(env))
        let baselineCounter = FakeACPDebugStore.shared.sessionCounter(for: knobs)
        let baselineSessions = FakeACPDebugStore.shared.sessions(for: knobs)

        let store = AntigravityCatalogStore(clientFactory: {
            FakeACPBackend.makeClient(environment: env, ephemeral: true) ?? ACPClient()
        }, probeDeadline: Self.neverReached)

        let dir = "/tmp/prelaunch-probe"
        let tabID = UUID()
        await store.refresh(in: dir)

        // Ephemeral probe must not record sessions or advance sessionCounter in FakeACPDebugStore.shared.
        #expect(FakeACPDebugStore.shared.sessionCounter(for: knobs) == baselineCounter)
        #expect(FakeACPDebugStore.shared.sessions(for: knobs) == baselineSessions)

        let models = store.models(for: tabID, workingDirectory: dir)
        #expect(models.map(\.id) == [
            "gemini-4-neon",
            "gemini-4-carbon",
            "gemini-helium",
            "gemini-4-hydrogen"
        ])
        #expect(store.defaultModel(for: tabID, workingDirectory: dir)?.id == "gemini-4-neon")
        #expect(store.efforts(for: tabID, workingDirectory: dir) == [.low, .medium, .high, .xhigh])
        #expect(store.defaultEffort(for: tabID, workingDirectory: dir) == .medium)
        #expect(store.modes(for: tabID, workingDirectory: dir).map(\.id) == ["default", "accept-edits", "auto", "plan"])
        #expect(store.model(for: tabID, workingDirectory: dir, id: "gemini-helium")?.label == "Gemini Helium")
    }

    @Test func deduplicatesConcurrentRefreshesAndSkipsRedundantProbesUnlessForced() async throws {
        var factoryCalls = 0
        let latest = LatestGateProbe()
        let store = AntigravityCatalogStore(clientFactory: {
            factoryCalls += 1
            let transport = GateProbeTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            latest.transport = transport
            return client
        }, probeDeadline: Self.neverReached)

        let dir = "/tmp/dedup-dir"
        let first = Task { await store.refresh(in: dir) }
        let second = Task { await store.refresh(in: dir) }
        let third = Task { await store.refresh(in: dir) }

        await waitForObservedCondition { latest.transport?.heldSessionNew != nil }
        #expect(factoryCalls == 1)

        latest.transport?.release()
        await first.value
        await second.value
        await third.value

        #expect(factoryCalls == 1)
        #expect(store.catalog(for: UUID(), workingDirectory: dir) != nil)

        // Subsequent unforced refresh in an already-discovered directory does not re-probe.
        await store.refresh(in: dir)
        #expect(factoryCalls == 1)

        // Forced refresh re-probes.
        let forced = Task { await store.refresh(in: dir, force: true) }
        await waitForObservedCondition { latest.transport?.heldSessionNew != nil }
        #expect(factoryCalls == 2)
        latest.transport?.release()
        await forced.value
    }

    @Test func preservesCachedCatalogOnFailureAndStopsHungClientOnTimeout() async {
        @MainActor final class CustomCatalogTransport {
            weak var client: ACPClient?
            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                let resp: String?
                switch method {
                case "initialize":
                    resp = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([:])
                    ]))
                case "session/new":
                    resp = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_probe_1"),
                        "configOptions": .array([
                            .object([
                                "id": .string("model"),
                                "category": .string("model"),
                                "currentValue": .string("gemini-5-experimental"),
                                "options": .array([
                                    .object(["value": .string("gemini-5-experimental"), "name": .string("Gemini Experimental")])
                                ])
                            ]),
                            .object([
                                "id": .string("thought_level"),
                                "category": .string("thought_level"),
                                "currentValue": .string("xhigh"),
                                "options": .array([
                                    .object(["value": .string("medium"), "name": .string("Medium")]),
                                    .object(["value": .string("xhigh"), "name": .string("X-High")])
                                ])
                            ])
                        ])
                    ]))
                default:
                    resp = nil
                }
                Task { @MainActor [weak self] in
                    if let resp { self?.client?.receive(line: resp) }
                }
                return true
            }
        }

        enum ProbeMode {
            case customSuccess
            case serverFailure
            case hung
        }

        var mode: ProbeMode = .customSuccess
        var hungClients: [ACPClient] = []
        let resilientStore = AntigravityCatalogStore(
            clientFactory: {
                switch mode {
                case .customSuccess:
                    let transport = CustomCatalogTransport()
                    let client = ACPClient { transport.write($0) }
                    transport.client = client
                    return client
                case .serverFailure:
                    return FakeACPBackend.makeClient(knobs: FakeACPKnobs(
                        scenario: .error,
                        failingMethods: ["initialize"]
                    ))
                case .hung:
                    // Accepts writes and never replies; timeout must call client.stop() (clearing writeLine).
                    let client = ACPClient { _ in true }
                    hungClients.append(client)
                    return client
                }
            },
            probeDeadline: {
                if mode != .hung { try await Self.neverReached() }
            }
        )

        let dir = "/tmp/resilient-dir"
        let tabID = UUID()

        await resilientStore.refresh(in: dir)
        #expect(resilientStore.models(for: tabID, workingDirectory: dir) == [
            AgentModel(id: "gemini-5-experimental", label: "Gemini Experimental")
        ])
        #expect(resilientStore.efforts(for: tabID, workingDirectory: dir) == [.medium, .xhigh])

        // Transient failure preserves the cached catalog.
        mode = .serverFailure
        await resilientStore.refresh(in: dir, force: true)
        #expect(resilientStore.models(for: tabID, workingDirectory: dir) == [
            AgentModel(id: "gemini-5-experimental", label: "Gemini Experimental")
        ])

        // Hung probe times out within bounded duration, stops the client cleanly, and preserves cached catalog.
        mode = .hung
        await resilientStore.refresh(in: dir, force: true)
        #expect(hungClients.count == 1)
        #expect(hungClients[0].writeLine == nil)
        #expect(resilientStore.models(for: tabID, workingDirectory: dir) == [
            AgentModel(id: "gemini-5-experimental", label: "Gemini Experimental")
        ])
    }

    @Test func perTabReplaceSeedsDirectoryAndForgetIsolatesTabs() {
        let store = AntigravityCatalogStore()
        let tabA = UUID()
        let tabB = UUID()
        let dir = "/tmp/shared-folder"

        let initialConfig = ACPRPC.SessionConfiguration(json: .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "category": .string("model"),
                    "currentValue": .string("gemini-helium"),
                    "options": .array([
                        .object(["value": .string("gemini-4-neon"), "name": .string("Gemini Neon")]),
                        .object(["value": .string("gemini-helium"), "name": .string("Gemini Helium")])
                    ])
                ]),
                .object([
                    "id": .string("mode"),
                    "category": .string("mode"),
                    "currentValue": .string("accept-edits"),
                    "options": .array([
                        .object(["value": .string("default"), "name": .string("Default")]),
                        .object(["value": .string("accept-edits"), "name": .string("Accept Edits")])
                    ])
                ])
            ])
        ]))

        // Replacing tabA with a workingDirectory seeds directoryCatalogs for sibling pre-launch tabB.
        store.replace(tabID: tabA, workingDirectory: dir, configuration: initialConfig)
        #expect(store.models(for: tabA, workingDirectory: dir).map(\.id) == ["gemini-4-neon", "gemini-helium"])
        #expect(store.defaultModel(for: tabA, workingDirectory: dir)?.id == "gemini-helium")
        #expect(store.models(for: tabB, workingDirectory: dir).map(\.id) == ["gemini-4-neon", "gemini-helium"])
        #expect(store.modes(for: tabB, workingDirectory: dir).map(\.id) == ["default", "accept-edits"])

        // Tab-only update (without workingDirectory) overrides tabA without mutating directoryCatalogs for tabB.
        let tabOverride = ACPRPC.SessionConfiguration(json: .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "category": .string("model"),
                    "currentValue": .string("gemini-4-hydrogen"),
                    "options": .array([
                        .object(["value": .string("gemini-4-hydrogen"), "name": .string("Gemini Hydrogen")])
                    ])
                ])
            ])
        ]))
        store.replace(tabID: tabA, workingDirectory: nil, configuration: tabOverride)
        #expect(store.models(for: tabA, workingDirectory: dir).map(\.id) == ["gemini-4-hydrogen"])
        // Modes from tabA's prior configuration are preserved on partial category update.
        #expect(store.modes(for: tabA, workingDirectory: dir).map(\.id) == ["default", "accept-edits"])
        #expect(store.models(for: tabB, workingDirectory: dir).map(\.id) == ["gemini-4-neon", "gemini-helium"])

        // Forgetting tabA drops its per-tab entry while directoryCatalogs[dir] remains available.
        store.forget(tabID: tabA)
        #expect(store.models(for: tabA) == AgentModel.antigravitySelectable)
        #expect(store.models(for: tabA, workingDirectory: dir).map(\.id) == ["gemini-4-neon", "gemini-helium"])
    }

    @Test func composerSettingsReadsPreLaunchDiscoveredAntigravityCatalog() async {
        let dir = "/tmp/composer-antigravity-\(UUID().uuidString)"
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        tab.provider = .antigravity
        TabDirectoryStore.shared.setDirectory(dir, forTab: tab.id)
        defer {
            TabDirectoryStore.shared.forget(tabID: tab.id)
        }

        @MainActor final class DiscoveredTransport {
            weak var client: ACPClient?
            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                let resp: String?
                switch method {
                case "initialize":
                    resp = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([:])
                    ]))
                case "session/new":
                    resp = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_composer_probe"),
                        "configOptions": .array([
                            .object([
                                "id": .string("model"),
                                "category": .string("model"),
                                "currentValue": .string("gemini-helium"),
                                "options": .array([
                                    .object(["value": .string("gemini-4-neon"), "name": .string("Gemini Neon")]),
                                    .object(["value": .string("gemini-helium"), "name": .string("Gemini Helium")]),
                                    .object(["value": .string("gemini-custom-probe"), "name": .string("Gemini Probe")])
                                ])
                            ]),
                            .object([
                                "id": .string("thought_level"),
                                "category": .string("thought_level"),
                                "currentValue": .string("high"),
                                "options": .array([
                                    .object(["value": .string("low"), "name": .string("Low")]),
                                    .object(["value": .string("high"), "name": .string("High")]),
                                    .object(["value": .string("xhigh"), "name": .string("X-High")])
                                ])
                            ]),
                            .object([
                                "id": .string("mode"),
                                "category": .string("mode"),
                                "currentValue": .string("default"),
                                "options": .array([
                                    .object(["value": .string("default"), "name": .string("Default")]),
                                    .object(["value": .string("plan"), "name": .string("Plan")])
                                ])
                            ])
                        ])
                    ]))
                default:
                    resp = nil
                }
                Task { @MainActor [weak self] in
                    if let resp { self?.client?.receive(line: resp) }
                }
                return true
            }
        }

        let catalogStore = AntigravityCatalogStore(clientFactory: {
            let transport = DiscoveredTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            return client
        }, probeDeadline: Self.neverReached)

        let state = ComposerSettings(
            session: nil,
            tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus),
            antigravityCatalogs: catalogStore
        )
        await state.refreshModels(installed: [.antigravity])

        #expect(state.models(for: .antigravity).map(\.id) == [
            "gemini-4-neon",
            "gemini-helium",
            "gemini-custom-probe"
        ])
        #expect(state.defaultModel(for: .antigravity)?.id == "gemini-helium")
        #expect(state.model?.id == "gemini-helium")
        #expect(state.efforts == [.low, .high, .xhigh])
        #expect(state.permissionPresets.map(\.id) == ["default", "plan"])
    }

    @Test func liveMutationsAndSessionLoadDoNotOverwriteCatalogDefaults() async throws {
        @MainActor final class NonFirstDefaultTransport {
            var server = FakeACPServer(
                scenario: .default,
                seededSessions: [
                    FakeACPServer.SeededSession(
                        id: "sess_resumed",
                        cwd: "/tmp/non-first-defaults",
                        model: "gemini-4-carbon",
                        mode: "plan",
                        thoughtLevel: "low",
                        history: []
                    )
                ]
            )
            weak var client: ACPClient?

            func write(_ line: String) -> Bool {
                let outbound = server.handle(line: line)
                let rewritten: [String]
                if case .serverRequest(_, "session/new", _)? = ACPRPC.decode(line: line) {
                    rewritten = outbound.map { raw in
                        guard case .response(let id, var result)? = ACPRPC.decode(line: raw),
                              var object = result.objectValue,
                              var configOptions = object["configOptions"]?.arrayValue else {
                            return raw
                        }
                        configOptions = configOptions.map { entry in
                            guard var option = entry.objectValue,
                                  let optionID = option["id"]?.stringValue else {
                                return entry
                            }
                            switch optionID {
                            case "model":
                                option["currentValue"] = .string("gemini-helium")
                            case "thought_level":
                                option["currentValue"] = .string("high")
                            case "mode":
                                option["currentValue"] = .string("accept-edits")
                            default:
                                break
                            }
                            return .object(option)
                        }
                        object["configOptions"] = .array(configOptions)
                        result = .object(object)
                        return ACPRPC.encodeResponse(id: id, result: result) ?? raw
                    }
                } else {
                    rewritten = outbound
                }
                Task { @MainActor [weak self] in
                    for out in rewritten { self?.client?.receive(line: out) }
                }
                return true
            }
        }

        func makeTransportClient() -> ACPClient {
            let transport = NonFirstDefaultTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            return client
        }

        let dir = "/tmp/non-first-defaults-\(UUID().uuidString)"
        let catalogStore = AntigravityCatalogStore()
        let siblingTabID = UUID()
        let freshTabID = UUID()
        let resumedTabID = UUID()

        let freshSession = AntigravitySession(
            tabID: freshTabID,
            taskID: UUID(),
            client: makeTransportClient(),
            itemStore: AntigravityItemStore(),
            catalogStore: catalogStore
        )
        defer {
            freshSession.stop()
            freshSession.itemStore.forget(tabID: freshTabID)
            catalogStore.forget(tabID: freshTabID)
            StatusEngine.shared.forget(tabID: freshTabID, taskID: freshSession.taskID)
            TabDirectoryStore.shared.forget(tabID: freshTabID)
            TitleStore.shared.beginNewConversation(forTab: freshTabID)
        }

        freshSession.start(workingDirectory: dir)
        try await waitUntil { freshSession.isReady }

        #expect(freshSession.model?.id == "gemini-helium")
        #expect(freshSession.effort == .high)
        #expect(freshSession.currentModePreset?.id == "accept-edits")
        #expect(catalogStore.defaultModel(for: freshTabID, workingDirectory: dir)?.id == "gemini-helium")
        #expect(catalogStore.defaultEffort(for: freshTabID, workingDirectory: dir) == .high)
        #expect(catalogStore.defaultMode(for: freshTabID, workingDirectory: dir)?.id == "accept-edits")
        #expect(catalogStore.defaultModel(for: siblingTabID, workingDirectory: dir)?.id == "gemini-helium")
        #expect(catalogStore.defaultEffort(for: siblingTabID, workingDirectory: dir) == .high)
        #expect(catalogStore.defaultMode(for: siblingTabID, workingDirectory: dir)?.id == "accept-edits")

        // Mutating model, effort, and mode on the live session must not overwrite defaults.
        freshSession.setModel(AgentModel(id: "gemini-4-hydrogen", label: "Gemini Hydrogen"))
        freshSession.setEffort(.xhigh)
        freshSession.setPermissionPreset(.antigravityPlan)
        try await waitUntil {
            freshSession.model?.id == "gemini-4-hydrogen"
                && freshSession.effort == .xhigh
                && freshSession.currentModePreset?.id == "plan"
        }

        #expect(catalogStore.defaultModel(for: freshTabID, workingDirectory: dir)?.id == "gemini-helium")
        #expect(catalogStore.defaultEffort(for: freshTabID, workingDirectory: dir) == .high)
        #expect(catalogStore.defaultMode(for: freshTabID, workingDirectory: dir)?.id == "accept-edits")
        #expect(catalogStore.defaultModel(for: siblingTabID, workingDirectory: dir)?.id == "gemini-helium")
        #expect(catalogStore.defaultEffort(for: siblingTabID, workingDirectory: dir) == .high)
        #expect(catalogStore.defaultMode(for: siblingTabID, workingDirectory: dir)?.id == "accept-edits")

        // Resuming an existing session via session/load must not overwrite directory or tab defaults.
        let resumedSession = AntigravitySession(
            tabID: resumedTabID,
            taskID: UUID(),
            client: makeTransportClient(),
            itemStore: AntigravityItemStore(),
            catalogStore: catalogStore
        )
        defer {
            resumedSession.stop()
            resumedSession.itemStore.forget(tabID: resumedTabID)
            catalogStore.forget(tabID: resumedTabID)
            StatusEngine.shared.forget(tabID: resumedTabID, taskID: resumedSession.taskID)
            TabDirectoryStore.shared.forget(tabID: resumedTabID)
            TitleStore.shared.beginNewConversation(forTab: resumedTabID)
        }

        resumedSession.start(workingDirectory: dir, resumeSessionID: "sess_resumed")
        try await waitUntil { resumedSession.isReady }

        #expect(resumedSession.model?.id == "gemini-4-carbon")
        #expect(resumedSession.effort == .low)
        #expect(resumedSession.currentModePreset?.id == "plan")

        #expect(catalogStore.defaultModel(for: resumedTabID, workingDirectory: dir)?.id == "gemini-helium")
        #expect(catalogStore.defaultEffort(for: resumedTabID, workingDirectory: dir) == .high)
        #expect(catalogStore.defaultMode(for: resumedTabID, workingDirectory: dir)?.id == "accept-edits")
        #expect(catalogStore.defaultModel(for: siblingTabID, workingDirectory: dir)?.id == "gemini-helium")
        #expect(catalogStore.defaultEffort(for: siblingTabID, workingDirectory: dir) == .high)
        #expect(catalogStore.defaultMode(for: siblingTabID, workingDirectory: dir)?.id == "accept-edits")
    }

    @Test func composerSettingsDefaultModelUsesServerDefaultPreLaunchAndWhileLive() async throws {
        @MainActor final class ServerDefaultTransport {
            weak var client: ACPClient?
            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                let resp: String?
                switch method {
                case "initialize":
                    resp = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([:])
                    ]))
                case "session/new":
                    resp = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_default_model"),
                        "configOptions": .array([
                            .object([
                                "id": .string("model"),
                                "category": .string("model"),
                                "currentValue": .string("gemini-helium"),
                                "options": .array([
                                    .object(["value": .string("gemini-4-neon"), "name": .string("Gemini Neon")]),
                                    .object(["value": .string("gemini-helium"), "name": .string("Gemini Helium")])
                                ])
                            ])
                        ])
                    ]))
                case "session/set_config_option":
                    resp = ACPRPC.encodeResponse(id: id, result: .object([
                        "configOptions": .array([
                            .object([
                                "id": .string("model"),
                                "category": .string("model"),
                                "currentValue": .string("gemini-4-neon"),
                                "options": .array([
                                    .object(["value": .string("gemini-4-neon"), "name": .string("Gemini Neon")]),
                                    .object(["value": .string("gemini-helium"), "name": .string("Gemini Helium")])
                                ])
                            ])
                        ])
                    ]))
                default:
                    resp = nil
                }
                Task { @MainActor [weak self] in
                    if let resp { self?.client?.receive(line: resp) }
                }
                return true
            }
        }

        func makeTransportClient() -> ACPClient {
            let transport = ServerDefaultTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            return client
        }

        let dir = "/tmp/server-default-\(UUID().uuidString)"
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        tab.provider = .antigravity
        TabDirectoryStore.shared.setDirectory(dir, forTab: tab.id)
        let catalogStore = AntigravityCatalogStore(clientFactory: makeTransportClient, probeDeadline: Self.neverReached)

        let preLaunch = ComposerSettings(
            session: nil,
            tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus),
            antigravityCatalogs: catalogStore
        )
        await preLaunch.refreshModels(installed: [.antigravity])
        #expect(preLaunch.defaultModel(for: .antigravity)?.id == "gemini-helium")

        let session = AntigravitySession(
            tabID: tab.id,
            taskID: UUID(),
            client: makeTransportClient(),
            itemStore: AntigravityItemStore(),
            catalogStore: catalogStore
        )
        defer {
            session.stop()
            session.itemStore.forget(tabID: tab.id)
            catalogStore.forget(tabID: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: session.taskID)
            TabDirectoryStore.shared.forget(tabID: tab.id)
            TitleStore.shared.beginNewConversation(forTab: tab.id)
        }

        session.start(workingDirectory: dir)
        try await waitUntil { session.isReady }

        let live = ComposerSettings(
            session: session,
            tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus),
            antigravityCatalogs: catalogStore
        )
        #expect(live.models(for: .antigravity).first?.id == "gemini-4-neon")
        #expect(live.defaultModel(for: .antigravity)?.id == "gemini-helium")

        // Even with an empty injected antigravityCatalogs, session.catalogStore supplies the server default.
        let liveWithOtherStore = ComposerSettings(
            session: session,
            tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus),
            antigravityCatalogs: AntigravityCatalogStore()
        )
        #expect(liveWithOtherStore.defaultModel(for: .antigravity)?.id == "gemini-helium")

        // Mutating the live session to options[0] keeps defaultModel anchored to gemini-helium.
        session.setModel(AgentModel(id: "gemini-4-neon", label: "Gemini Neon"))
        try await waitUntil { session.model?.id == "gemini-4-neon" }
        #expect(live.defaultModel(for: .antigravity)?.id == "gemini-helium")
    }

    @Test func composerSettingsUsesCatalogDefaultModeAndDefaultEffortFallback() {
        let dir = "/tmp/composer-defaults-\(UUID().uuidString)"
        let tab = TaskTab(kind: .agent, orderIndex: 0)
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
                        "id": .string("thought_level"),
                        "category": .string("thought_level"),
                        "currentValue": .string("xhigh"),
                        "options": .array([
                            .object(["value": .string("low"), "name": .string("Low")]),
                            .object(["value": .string("high"), "name": .string("High")]),
                            .object(["value": .string("xhigh"), "name": .string("X-High")])
                        ])
                    ]),
                    .object([
                        "id": .string("mode"),
                        "category": .string("mode"),
                        "currentValue": .string("accept-edits"),
                        "options": .array([
                            .object(["value": .string("default"), "name": .string("Default")]),
                            .object(["value": .string("accept-edits"), "name": .string("Accept Edits")]),
                            .object(["value": .string("plan"), "name": .string("Plan")])
                        ])
                    ])
                ])
            ]))
        )

        // defaults.effort (.medium) is not in [low, high, xhigh], so catalog defaultEffort (.xhigh) wins.
        let settings = ComposerSettings(
            session: nil,
            tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus),
            antigravityCatalogs: catalogStore
        )
        #expect(settings.permissionPreset?.id == "accept-edits")
        #expect(settings.effort == .xhigh)

        // When defaults.effort IS supported, it still takes precedence over catalog defaultEffort.
        let supportedDefaultSettings = ComposerSettings(
            session: nil,
            tab: tab,
            defaults: .init(permissionMode: .auto, effort: .low, model: .opus),
            antigravityCatalogs: catalogStore
        )
        #expect(supportedDefaultSettings.effort == .low)
    }

    @Test func partialConfigUpdatePreservesDiscoveredOptionArrays() async throws {
        let dir = "/tmp/partial-config-\(UUID().uuidString)"
        let tabID = UUID()
        let store = AntigravityCatalogStore()

        let fullConfig = ACPRPC.SessionConfiguration(json: .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "category": .string("model"),
                    "currentValue": .string("gemini-helium"),
                    "options": .array([
                        .object(["value": .string("gemini-4-neon"), "name": .string("Gemini Neon")]),
                        .object(["value": .string("gemini-helium"), "name": .string("Gemini Helium")])
                    ])
                ]),
                .object([
                    "id": .string("thought_level"),
                    "category": .string("thought_level"),
                    "currentValue": .string("high"),
                    "options": .array([
                        .object(["value": .string("low"), "name": .string("Low")]),
                        .object(["value": .string("high"), "name": .string("High")]),
                        .object(["value": .string("xhigh"), "name": .string("X-High")])
                    ])
                ]),
                .object([
                    "id": .string("mode"),
                    "category": .string("mode"),
                    "currentValue": .string("accept-edits"),
                    "options": .array([
                        .object(["value": .string("default"), "name": .string("Default")]),
                        .object(["value": .string("accept-edits"), "name": .string("Accept Edits")]),
                        .object(["value": .string("plan"), "name": .string("Plan")])
                    ])
                ])
            ])
        ]))
        store.replace(tabID: tabID, workingDirectory: dir, configuration: fullConfig)

        // Legacy partial update carrying currentModelId / currentModeId without available* arrays.
        let legacyPartial = ACPRPC.SessionConfiguration(json: .object([
            "models": .object(["currentModelId": .string("gemini-4-neon")]),
            "modes": .object(["currentModeId": .string("plan")])
        ]))
        store.replace(tabID: tabID, workingDirectory: dir, configuration: legacyPartial, capturesDefaults: false)

        #expect(store.models(for: tabID, workingDirectory: dir).map(\.id) == ["gemini-4-neon", "gemini-helium"])
        #expect(store.efforts(for: tabID, workingDirectory: dir) == [.low, .high, .xhigh])
        #expect(store.modes(for: tabID, workingDirectory: dir).map(\.id) == ["default", "accept-edits", "plan"])
        #expect(store.defaultModel(for: tabID, workingDirectory: dir)?.id == "gemini-helium")
        #expect(store.defaultEffort(for: tabID, workingDirectory: dir) == .high)
        #expect(store.defaultMode(for: tabID, workingDirectory: dir)?.id == "accept-edits")

        // Even with capturesDefaults: true, option arrays stay intact when a partial update omits them.
        store.replace(tabID: tabID, workingDirectory: dir, configuration: legacyPartial, capturesDefaults: true)
        #expect(store.models(for: tabID, workingDirectory: dir).map(\.id) == ["gemini-4-neon", "gemini-helium"])
        #expect(store.modes(for: tabID, workingDirectory: dir).map(\.id) == ["default", "accept-edits", "plan"])
        #expect(store.defaultModel(for: tabID, workingDirectory: dir)?.id == "gemini-4-neon")
        #expect(store.defaultMode(for: tabID, workingDirectory: dir)?.id == "plan")

        // Live session/update config_option_update notification without options preserves arrays & defaults.
        let liveTabID = UUID()
        let liveStore = AntigravityCatalogStore()
        let client = FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default))
        let session = AntigravitySession(
            tabID: liveTabID,
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: liveStore
        )
        defer {
            session.stop()
            session.itemStore.forget(tabID: liveTabID)
            liveStore.forget(tabID: liveTabID)
            StatusEngine.shared.forget(tabID: liveTabID, taskID: session.taskID)
            TabDirectoryStore.shared.forget(tabID: liveTabID)
            TitleStore.shared.beginNewConversation(forTab: liveTabID)
        }

        session.start(workingDirectory: dir)
        try await waitUntil { session.isReady }

        let baselineModels = liveStore.models(for: liveTabID, workingDirectory: dir)
        let baselineEfforts = liveStore.efforts(for: liveTabID, workingDirectory: dir)
        let baselineModes = liveStore.modes(for: liveTabID, workingDirectory: dir)
        let baselineDefaultModel = liveStore.defaultModel(for: liveTabID, workingDirectory: dir)
        let baselineDefaultMode = liveStore.defaultMode(for: liveTabID, workingDirectory: dir)

        let sessionID = try #require(session.sessionID)
        let notificationLine = try #require(ACPRPC.encodeNotification(
            method: "session/update",
            params: .object([
                "sessionId": .string(sessionID),
                "update": .object([
                    "sessionUpdate": .string("config_option_update"),
                    "models": .object(["currentModelId": .string("gemini-4-hydrogen")]),
                    "modes": .object(["currentModeId": .string("plan")])
                ])
            ])
        ))
        client.receive(line: notificationLine)

        #expect(session.model?.id == "gemini-4-hydrogen")
        #expect(session.currentModePreset?.id == "plan")
        #expect(liveStore.models(for: liveTabID, workingDirectory: dir) == baselineModels)
        #expect(liveStore.efforts(for: liveTabID, workingDirectory: dir) == baselineEfforts)
        #expect(liveStore.modes(for: liveTabID, workingDirectory: dir) == baselineModes)
        #expect(liveStore.defaultModel(for: liveTabID, workingDirectory: dir) == baselineDefaultModel)
        #expect(liveStore.defaultMode(for: liveTabID, workingDirectory: dir) == baselineDefaultMode)
    }

    @Test func refreshWithoutWorkingDirectoryProbesFallbackAndCleanupForgetsTabCatalog() async {
        // 1. Pre-launch refresh with workingDirectory == nil falls back to home directory.
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        tab.provider = .antigravity
        TabDirectoryStore.shared.forget(tabID: tab.id)

        var probedDirectories: [String] = []
        @MainActor final class SpyTransport {
            weak var client: ACPClient?
            let onSessionNewCwd: (String) -> Void
            init(onSessionNewCwd: @escaping (String) -> Void) {
                self.onSessionNewCwd = onSessionNewCwd
            }
            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, let params)? = ACPRPC.decode(line: line) else { return true }
                let resp: String?
                switch method {
                case "initialize":
                    resp = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([:])
                    ]))
                case "session/new":
                    if let cwd = params["cwd"]?.stringValue {
                        onSessionNewCwd(cwd)
                    }
                    resp = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_fallback_dir"),
                        "configOptions": .array([
                            .object([
                                "id": .string("model"),
                                "category": .string("model"),
                                "currentValue": .string("gemini-fallback-default"),
                                "options": .array([
                                    .object(["value": .string("gemini-fallback-first"), "name": .string("Fallback First")]),
                                    .object(["value": .string("gemini-fallback-default"), "name": .string("Fallback Default")])
                                ])
                            ])
                        ])
                    ]))
                default:
                    resp = nil
                }
                Task { @MainActor [weak self] in
                    if let resp { self?.client?.receive(line: resp) }
                }
                return true
            }
        }

        let catalogStore = AntigravityCatalogStore(clientFactory: {
            let transport = SpyTransport { probedDirectories.append($0) }
            let client = ACPClient { transport.write($0) }
            transport.client = client
            return client
        }, probeDeadline: Self.neverReached)

        let settings = ComposerSettings(
            session: nil,
            tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus),
            antigravityCatalogs: catalogStore
        )
        await settings.refreshModels(installed: [.antigravity])

        #expect(probedDirectories == [FileManager.default.homeDirectoryForCurrentUser.path])
        #expect(settings.models(for: .antigravity).map(\.id) == ["gemini-fallback-first", "gemini-fallback-default"])
        #expect(settings.defaultModel(for: .antigravity)?.id == "gemini-fallback-default")

        // 2. setProvider forgets stale tabCatalogs[tab.id].
        let staleConfig = ACPRPC.SessionConfiguration(json: .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "category": .string("model"),
                    "currentValue": .string("gemini-stale"),
                    "options": .array([
                        .object(["value": .string("gemini-stale"), "name": .string("Gemini Stale")])
                    ])
                ])
            ])
        ]))
        catalogStore.replace(tabID: tab.id, workingDirectory: nil, configuration: staleConfig)
        #expect(catalogStore.models(for: tab.id).map(\.id) == ["gemini-stale"])
        #expect(settings.setProvider(.claudeCode))
        #expect(catalogStore.models(for: tab.id) == AgentModel.antigravitySelectable)

        // 3. TaskStore.startFresh forgets stale tabCatalogs[tab.id] on AntigravityCatalogStore.shared.
        let freshTab = TaskTab(kind: .agent, orderIndex: 0)
        freshTab.provider = .antigravity
        defer {
            AntigravityCatalogStore.shared.forget(tabID: freshTab.id)
            TitleStore.shared.beginNewConversation(forTab: freshTab.id)
        }
        AntigravityCatalogStore.shared.replace(tabID: freshTab.id, workingDirectory: nil, configuration: staleConfig)
        #expect(AntigravityCatalogStore.shared.models(for: freshTab.id).map(\.id) == ["gemini-stale"])
        TaskStore.startFresh(freshTab)
        #expect(AntigravityCatalogStore.shared.models(for: freshTab.id) == AgentModel.antigravitySelectable)
    }

    @Test func failedProbeCooldownThrottlesRetriesUntilExpiryForceOrReplace() async {
        var currentTime = Date(timeIntervalSince1970: 1_000)
        var factoryCalls = 0
        var shouldFail = true

        let store = AntigravityCatalogStore(
            clientFactory: {
                factoryCalls += 1
                if shouldFail {
                    return FakeACPBackend.makeClient(knobs: FakeACPKnobs(
                        scenario: .error,
                        failingMethods: ["initialize"]
                    ))
                }
                return FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default))
            },
            probeDeadline: Self.neverReached,
            failureCooldown: 45,
            now: { currentTime }
        )

        let dir = "/tmp/cooldown-dir-\(UUID().uuidString)"
        let tabID = UUID()

        // First probe fails and starts the cooldown window.
        await store.refresh(in: dir)
        #expect(factoryCalls == 1)
        #expect(store.catalog(for: tabID, workingDirectory: dir) == nil)

        // Within cooldown, unforced refresh skips probing.
        currentTime = currentTime.addingTimeInterval(44)
        await store.refresh(in: dir)
        #expect(factoryCalls == 1)

        // Forced refresh bypasses cooldown.
        await store.refresh(in: dir, force: true)
        #expect(factoryCalls == 2)

        // Cooldown refreshed at t=1044; still throttled at t=1088.
        currentTime = currentTime.addingTimeInterval(44)
        await store.refresh(in: dir)
        #expect(factoryCalls == 2)

        // Once cooldown expires, unforced refresh retries and succeeds.
        shouldFail = false
        currentTime = currentTime.addingTimeInterval(1)
        await store.refresh(in: dir)
        #expect(factoryCalls == 3)
        #expect(store.catalog(for: tabID, workingDirectory: dir) != nil)

        // Verify replace(..., workingDirectory:) clears a recorded failure cooldown and seeds the catalog.
        let replacedDir = "/tmp/cooldown-replaced-\(UUID().uuidString)"
        shouldFail = true
        await store.refresh(in: replacedDir)
        #expect(factoryCalls == 4)
        await store.refresh(in: replacedDir)
        #expect(factoryCalls == 4)

        let config = ACPRPC.SessionConfiguration(json: .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "category": .string("model"),
                    "currentValue": .string("gemini-4-neon"),
                    "options": .array([
                        .object(["value": .string("gemini-4-neon"), "name": .string("Gemini Neon")])
                    ])
                ])
            ])
        ]))
        store.replace(tabID: tabID, workingDirectory: replacedDir, configuration: config)
        #expect(store.catalog(for: tabID, workingDirectory: replacedDir)?.defaultModel?.id == "gemini-4-neon")
        // Unforced refresh now returns immediately from the seeded catalog without spawning a probe.
        await store.refresh(in: replacedDir)
        #expect(factoryCalls == 4)
    }

    @Test func mergingMissingCategoriesDropsStaleDefaultsWhenRemovedFromOptionLists() {
        let store = AntigravityCatalogStore()
        let tabID = UUID()
        let dir = "/tmp/stale-defaults-\(UUID().uuidString)"

        let initial = ACPRPC.SessionConfiguration(json: .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "category": .string("model"),
                    "currentValue": .string("gemini-old-default"),
                    "options": .array([
                        .object(["value": .string("gemini-old-default"), "name": .string("Old Default")]),
                        .object(["value": .string("gemini-kept"), "name": .string("Kept")])
                    ])
                ]),
                .object([
                    "id": .string("thought_level"),
                    "category": .string("thought_level"),
                    "currentValue": .string("xhigh"),
                    "options": .array([
                        .object(["value": .string("low"), "name": .string("Low")]),
                        .object(["value": .string("xhigh"), "name": .string("X-High")])
                    ])
                ]),
                .object([
                    "id": .string("mode"),
                    "category": .string("mode"),
                    "currentValue": .string("accept-edits"),
                    "options": .array([
                        .object(["value": .string("default"), "name": .string("Default")]),
                        .object(["value": .string("accept-edits"), "name": .string("Accept Edits")])
                    ])
                ])
            ])
        ]))
        store.replace(tabID: tabID, workingDirectory: dir, configuration: initial)
        #expect(store.defaultModel(for: tabID, workingDirectory: dir)?.id == "gemini-old-default")
        #expect(store.defaultEffort(for: tabID, workingDirectory: dir) == .xhigh)
        #expect(store.defaultMode(for: tabID, workingDirectory: dir)?.id == "accept-edits")

        // capturesDefaults: false update replaces option lists without the previous defaults.
        let narrowed = ACPRPC.SessionConfiguration(json: .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "category": .string("model"),
                    "currentValue": .string("gemini-new"),
                    "options": .array([
                        .object(["value": .string("gemini-kept"), "name": .string("Kept")]),
                        .object(["value": .string("gemini-new"), "name": .string("New")])
                    ])
                ]),
                .object([
                    "id": .string("thought_level"),
                    "category": .string("thought_level"),
                    "currentValue": .string("low"),
                    "options": .array([
                        .object(["value": .string("low"), "name": .string("Low")]),
                        .object(["value": .string("medium"), "name": .string("Medium")])
                    ])
                ]),
                .object([
                    "id": .string("mode"),
                    "category": .string("mode"),
                    "currentValue": .string("plan"),
                    "options": .array([
                        .object(["value": .string("default"), "name": .string("Default")]),
                        .object(["value": .string("plan"), "name": .string("Plan")])
                    ])
                ])
            ])
        ]))
        store.replace(tabID: tabID, workingDirectory: dir, configuration: narrowed, capturesDefaults: false)

        // Old defaults are cleared rather than returned; defaultModel falls back to models.first.
        #expect(store.catalog(for: tabID, workingDirectory: dir)?.defaultModel == nil)
        #expect(store.defaultModel(for: tabID, workingDirectory: dir)?.id == "gemini-kept")
        #expect(store.defaultEffort(for: tabID, workingDirectory: dir) == nil)
        #expect(store.defaultMode(for: tabID, workingDirectory: dir) == nil)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        await waitForObservedCondition(condition)
    }

    /// A probe deadline for tests that never time out: a loaded run would
    /// otherwise stop a working probe and read the static lineup.
    nonisolated static func neverReached() async throws {
        try await Task.sleep(for: .seconds(86_400))
    }
}

@MainActor @Observable private final class GateProbeTransport {
    @ObservationIgnored var server = FakeACPServer(scenario: .default)
    var heldSessionNew: (client: ACPClient, lines: [String])?
    @ObservationIgnored weak var client: ACPClient?

    func write(_ line: String) -> Bool {
        let outbound = server.handle(line: line)
        if case .serverRequest(_, "session/new", _)? = ACPRPC.decode(line: line),
           let client {
            heldSessionNew = (client, outbound)
            return true
        }
        Task { @MainActor [weak self] in
            for out in outbound { self?.client?.receive(line: out) }
        }
        return true
    }

    func release() {
        guard let held = heldSessionNew else { return }
        heldSessionNew = nil
        for out in held.lines { held.client.receive(line: out) }
    }
}

@MainActor @Observable private final class LatestGateProbe {
    var transport: GateProbeTransport?
}
