import Foundation
import Testing

@testable import Plume

@MainActor
struct FakeACPServerTests {
    @Test func enforcesStrictProtocolValidationRules() throws {
        var server = FakeACPServer(scenario: .default)

        // Refuses session methods before initialize.
        for method in ["session/new", "session/list", "session/prompt", "session/set_config_option", "session/set_mode", "session/set_model", "session/load"] {
            let lines = server.handle(line: requestLine(id: 1, method: method, params: .object(["sessionId": .string("sess_fake_1")])))
            #expect(lines.count == 1)
            let err = try decodeError(lines[0])
            #expect(err.code == -32002)
            #expect(err.message == "Not initialized")
        }

        // Initialize succeeds.
        let initLines = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
        #expect(initLines.count == 1)
        #expect(server.isInitialized)

        // Unknown sessionId is refused.
        for (method, params) in [
            ("session/prompt", ACPRPC.sessionPromptParams(sessionID: "sess_nope", prompt: [])),
            ("session/set_config_option", ACPRPC.setConfigOptionParams(sessionID: "sess_nope", configID: "model", value: "gemini-4-carbon")),
            ("session/set_mode", ACPRPC.setModeParams(sessionID: "sess_nope", modeID: "plan")),
            ("session/set_model", ACPRPC.setModelParams(sessionID: "sess_nope", modelID: "gemini-4-carbon")),
            ("session/load", ACPRPC.sessionLoadParams(sessionID: "sess_nope", cwd: "/tmp")),
            ("session/resume", ACPRPC.sessionResumeParams(sessionID: "sess_nope", cwd: "/tmp"))
        ] {
            let lines = server.handle(line: requestLine(id: 2, method: method, params: params))
            let err = try decodeError(lines[0])
            #expect(err.code == -32602)
            #expect(err.message == "Unknown session")
        }

        // Create a real session, then test invalid config option ID and invalid value.
        let newLines = server.handle(line: requestLine(id: 3, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
        let sessionID = try #require(decodeResult(newLines[0])["sessionId"]?.stringValue)
        #expect(sessionID == "sess_fake_1")

        let badID = try decodeError(server.handle(line: requestLine(
            id: 4,
            method: "session/set_config_option",
            params: ACPRPC.setConfigOptionParams(sessionID: sessionID, configID: "unknown_opt", value: "x")
        ))[0])
        #expect(badID.code == -32602)
        #expect(badID.message == "Invalid config option")

        let badValue = try decodeError(server.handle(line: requestLine(
            id: 5,
            method: "session/set_config_option",
            params: ACPRPC.setConfigOptionParams(sessionID: sessionID, configID: "model", value: "gpt-999")
        ))[0])
        #expect(badValue.code == -32602)
        #expect(badValue.message == "Invalid config option")

        // Concurrent session/prompt while a turn is active is refused.
        var permServer = FakeACPServer(scenario: .permissions)
        _ = permServer.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
        _ = permServer.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
        _ = permServer.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
            sessionID: "sess_fake_1",
            prompt: [.object(["type": .string("text"), "text": .string("First")])]
        )))
        let concurrentLines = permServer.handle(line: requestLine(id: 4, method: "session/prompt", params: ACPRPC.sessionPromptParams(
            sessionID: "sess_fake_1",
            prompt: [.object(["type": .string("text"), "text": .string("Second")])]
        )))
        let concurrentErr = try decodeError(concurrentLines[0])
        #expect(concurrentErr.code == -32000)
        #expect(concurrentErr.message == "Turn already in progress")
    }

    @Test func mutatesConfigStatefullyAndReplaysHistoryOnSessionLoad() throws {
        var server = FakeACPServer(scenario: .default)
        _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
        _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp/proj")))

        // Mutate model, mode, and thought_level.
        let modelResp = try decodeResult(server.handle(line: requestLine(
            id: 3,
            method: "session/set_config_option",
            params: ACPRPC.setConfigOptionParams(sessionID: "sess_fake_1", configID: "model", value: "gemini-4-carbon")
        ))[0])
        let modelConfig = ACPRPC.SessionConfiguration(json: modelResp)
        #expect(modelConfig.configOption(category: "model")?.currentValue == "gemini-4-carbon")

        let modeResp = try decodeResult(server.handle(line: requestLine(
            id: 4,
            method: "session/set_mode",
            params: ACPRPC.setModeParams(sessionID: "sess_fake_1", modeID: "accept-edits")
        ))[0])
        #expect(ACPRPC.SessionConfiguration(json: modeResp).configOption(category: "mode")?.currentValue == "accept-edits")

        let effortResp = try decodeResult(server.handle(line: requestLine(
            id: 5,
            method: "session/set_config_option",
            params: ACPRPC.setConfigOptionParams(sessionID: "sess_fake_1", configID: "thought_level", value: "xhigh")
        ))[0])
        let afterEffort = ACPRPC.SessionConfiguration(json: effortResp)
        #expect(afterEffort.configOption(category: "model")?.currentValue == "gemini-4-carbon")
        #expect(afterEffort.configOption(category: "mode")?.currentValue == "accept-edits")
        #expect(afterEffort.configOption(category: "thought_level")?.currentValue == "xhigh")

        // Complete a turn so history has a recorded exchange.
        _ = server.handle(line: requestLine(id: 6, method: "session/prompt", params: ACPRPC.sessionPromptParams(
            sessionID: "sess_fake_1",
            prompt: [.object(["type": .string("text"), "text": .string("Say hi")])]
        )))

        // session/load replays user_message_chunk + agent_message_chunk and returns mutated config.
        let loadLines = server.handle(line: requestLine(
            id: 7,
            method: "session/load",
            params: ACPRPC.sessionLoadParams(sessionID: "sess_fake_1", cwd: "/tmp/proj")
        ))
        #expect(loadLines.count == 3)
        #expect(updateKind(in: loadLines[0]) == "user_message_chunk")
        #expect(updateKind(in: loadLines[1]) == "agent_message_chunk")

        let loadResult = try decodeResult(loadLines[2])
        let loadedConfig = ACPRPC.SessionConfiguration(json: loadResult)
        #expect(loadedConfig.configOption(category: "model")?.currentValue == "gemini-4-carbon")
        #expect(loadedConfig.configOption(category: "mode")?.currentValue == "accept-edits")
        #expect(loadedConfig.configOption(category: "thought_level")?.currentValue == "xhigh")
    }

    @Test func defaultScenarioEmitsRichMultiStepTurn() throws {
        var server = FakeACPServer(scenario: .default)
        _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
        _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))

        let lines = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
            sessionID: "sess_fake_1",
            prompt: [.object(["type": .string("text"), "text": .string("Add name parameter")])]
        )))

        let kinds = lines.compactMap(updateKind(in:))
        #expect(kinds.contains("available_commands_update"))
        #expect(kinds.contains("agent_thought_chunk"))
        #expect(kinds.contains("tool_call"))
        #expect(kinds.contains("tool_call_update"))
        #expect(kinds.contains("agent_message_chunk"))
        #expect(kinds.contains("usage_update"))

        let finalResult = try decodeResult(try #require(lines.last))
        #expect(finalResult["stopReason"] == .string("end_turn"))
    }

    @Test func multiStepTurnsReportCumulativePromptUsageHigherThanContextFill() throws {
        func lastUsageUpdate(in lines: [String]) -> JSONValue? {
            lines.compactMap { line -> JSONValue? in
                guard case .notification("session/update", let params)? = ACPRPC.decode(line: line) else { return nil }
                let update = params["update"] ?? params
                return update["sessionUpdate"] == .string("usage_update") ? update : nil
            }.last
        }

        // Default scenario (3 LLM calls per turn across 2 turns)
        do {
            var server = FakeACPServer(scenario: .default)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))

            let turn1Lines = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Turn 1")])]
            )))
            let turn1UsageUpdate = try #require(lastUsageUpdate(in: turn1Lines))
            let turn1Used = try #require(turn1UsageUpdate["used"]?.intValue)
            let turn1Response = ACPRPC.PromptResponse(json: try decodeResult(try #require(turn1Lines.last)))
            #expect(turn1Used == 4_200)
            #expect(turn1Response.totalTokens == 12_600)
            #expect(turn1Response.inputTokens == 9_000)
            #expect(turn1Response.outputTokens == 3_600)
            #expect((turn1Response.totalTokens ?? 0) > turn1Used)

            let turn2Lines = server.handle(line: requestLine(id: 4, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Turn 2")])]
            )))
            let turn2UsageUpdate = try #require(lastUsageUpdate(in: turn2Lines))
            let turn2Used = try #require(turn2UsageUpdate["used"]?.intValue)
            let turn2Response = ACPRPC.PromptResponse(json: try decodeResult(try #require(turn2Lines.last)))
            #expect(turn2Used == 8_400)
            #expect(turn2Response.totalTokens == 25_200)
            #expect(turn2Response.inputTokens == 21_600)
            #expect(turn2Response.outputTokens == 3_600)
            #expect((turn2Response.totalTokens ?? 0) > turn2Used)
        }

        // tools-and-diffs scenario (4 LLM calls in the turn)
        do {
            var server = FakeACPServer(scenario: .toolsAndDiffs)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))

            let lines = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Refactor")])]
            )))
            let usageUpdate = try #require(lastUsageUpdate(in: lines))
            let used = try #require(usageUpdate["used"]?.intValue)
            let response = ACPRPC.PromptResponse(json: try decodeResult(try #require(lines.last)))
            #expect(used == 4_200)
            #expect(response.totalTokens == 16_800)
            #expect(response.inputTokens == 12_000)
            #expect(response.outputTokens == 4_800)
            #expect((response.totalTokens ?? 0) > used)
        }
    }

    @Test func permissionsScenarioHandlesAllowRejectCancelAndSessionCancel() throws {
        // Allow
        do {
            var server = FakeACPServer(scenario: .permissions)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Test")])]
            )))

            guard case .serverRequest(let permID, let method, let params)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected session/request_permission server request")
                return
            }
            #expect(method == "session/request_permission")
            #expect(params["options"]?.arrayValue?.count == 4)

            let replyLine = try #require(ACPRPC.encodeResponse(
                id: permID,
                result: ACPRPC.permissionSelectedResponse(optionID: "allow_once")
            ))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("end_turn"))
            #expect(post.contains { $0.contains("Permission granted") })
        }

        // Reject
        do {
            var server = FakeACPServer(scenario: .permissions)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Test")])]
            )))
            guard case .serverRequest(let permID, _, _)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected permission request")
                return
            }
            let replyLine = try #require(ACPRPC.encodeResponse(
                id: permID,
                result: ACPRPC.permissionSelectedResponse(optionID: "reject_once")
            ))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("end_turn"))
            #expect(post.contains { $0.contains("skipped running") })
        }

        // Cancelled permission outcome
        do {
            var server = FakeACPServer(scenario: .permissions)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Test")])]
            )))
            guard case .serverRequest(let permID, _, _)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected permission request")
                return
            }
            let replyLine = try #require(ACPRPC.encodeResponse(
                id: permID,
                result: ACPRPC.permissionCancelledResponse()
            ))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("cancelled"))
        }

        // session/cancel clears pending permission and cancels active prompt
        do {
            var server = FakeACPServer(scenario: .permissions)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            _ = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Test")])]
            )))
            #expect(server.activeTurn?.pendingPermission != nil)

            let cancelLine = try #require(ACPRPC.encodeNotification(
                method: "session/cancel",
                params: ACPRPC.sessionCancelParams(sessionID: "sess_fake_1")
            ))
            let cancelled = server.handle(line: cancelLine)
            #expect(server.activeTurn == nil)
            #expect(try decodeResult(try #require(cancelled.first))["stopReason"] == .string("cancelled"))
        }
    }

    @Test func toolsAndDiffsErrorAndSlowScenariosBehaveAsSpecified() throws {
        // tools-and-diffs
        do {
            var server = FakeACPServer(scenario: .toolsAndDiffs)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let lines = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Refactor config")])]
            )))
            let kinds = lines.compactMap(updateKind(in:))
            #expect(kinds.contains("plan"))
            #expect(lines.contains { $0.contains("\"kind\":\"read\"") })
            #expect(lines.contains { $0.contains("\"kind\":\"execute\"") })
            #expect(lines.contains { $0.contains("\"kind\":\"edit\"") })
            #expect(lines.contains { $0.contains("\"type\":\"diff\"") })
            #expect(try decodeResult(try #require(lines.last))["stopReason"] == .string("end_turn"))
        }

        // error scenario default -> -32000 on session/prompt
        do {
            var server = FakeACPServer(scenario: .error)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let lines = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Boom")])]
            )))
            let err = try decodeError(lines[0])
            #expect(err.code == -32000)
        }

        // slow scenario with step-by-step streaming and mid-stream cancel
        do {
            var server = FakeACPServer(scenario: .slow, streamsStepByStep: true)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let immediate = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Slow")])]
            )))
            #expect(immediate.isEmpty)
            #expect(server.hasQueuedStreamFrames)

            let firstChunkLine = server.nextStreamedLine()
            let firstChunk = try #require(firstChunkLine)
            #expect(updateKind(in: firstChunk) == "agent_thought_chunk")
            let secondChunkLine = server.nextStreamedLine()
            let secondChunk = try #require(secondChunkLine)
            #expect(updateKind(in: secondChunk) == "agent_message_chunk")

            let cancelLine = try #require(ACPRPC.encodeNotification(
                method: "session/cancel",
                params: ACPRPC.sessionCancelParams(sessionID: "sess_fake_1")
            ))
            let cancelled = server.handle(line: cancelLine)
            #expect(!server.hasQueuedStreamFrames)
            #expect(server.activeTurn == nil)
            #expect(try decodeResult(cancelled[0])["stopReason"] == .string("cancelled"))
        }
    }

    @Test func twoIndependentServersAreByteForByteDeterministic() {
        func runTranscript(scenario: FakeACPScenario) -> [String] {
            var server = FakeACPServer(scenario: scenario)
            var out: [String] = []
            out += server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams(clientVersion: "1.0")))
            out += server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp/det")))
            out += server.handle(line: requestLine(id: 3, method: "session/set_config_option", params: ACPRPC.setConfigOptionParams(
                sessionID: "sess_fake_1", configID: "model", value: "gemini-4-carbon"
            )))
            out += server.handle(line: requestLine(id: 4, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Deterministic prompt")])]
            )))
            out += server.handle(line: requestLine(id: 5, method: "session/list", params: ACPRPC.sessionListParams(cwd: "/tmp/det")))
            return out
        }

        for scenario in FakeACPScenario.allCases {
            #expect(runTranscript(scenario: scenario) == runTranscript(scenario: scenario))
        }
    }

    @Test func parsesEnvironmentKnobsAndUnknownScenarios() throws {
        #expect(!FakeACPBackend.isEnabled(environment: [:]))
        #expect(FakeACPBackend.isEnabled(environment: ["PLUME_ACP_FAKE": "default"]))

        let slowDefaults = try #require(FakeACPKnobs.fromEnvironment(["PLUME_ACP_FAKE": "slow"]))
        #expect(slowDefaults.scenario == .slow)
        #expect(slowDefaults.delayMS == 150)

        let subagents = try #require(FakeACPKnobs.fromEnvironment(["PLUME_ACP_FAKE": "subagents"]))
        #expect(subagents.scenario == .subagents)
        #expect(subagents.delayMS == 0)

        let custom = try #require(FakeACPKnobs.fromEnvironment([
            "PLUME_ACP_FAKE": "tools-and-diffs",
            "PLUME_ACP_FAKE_DELAY_MS": "25",
            "PLUME_ACP_FAKE_CONNECT_DELAY_MS": "40",
            "PLUME_ACP_FAKE_FAIL": "session/set_config_option, session/prompt"
        ]))
        #expect(custom.scenario == .toolsAndDiffs)
        #expect(custom.delayMS == 25)
        #expect(custom.connectDelayMS == 40)
        #expect(custom.failingMethods == ["session/set_config_option", "session/prompt"])

        let unknown = try #require(FakeACPKnobs.fromEnvironment(["PLUME_ACP_FAKE": "nonexistent"]))
        #expect(unknown.unknownScenarioName == "nonexistent")
        var server = FakeACPServer(knobs: unknown)
        let err = try decodeError(server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))[0])
        #expect(err.code == -32602)
        #expect(err.message.contains("nonexistent"))
    }

    @Test func cancelledPermissionDoesNotCommitEmptyHistoryEntry() throws {
        // 1. Synchronous mode
        do {
            var server = FakeACPServer(scenario: .permissions)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Cancelled turn")])]
            )))
            guard case .serverRequest(let permID, _, _)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected permission request")
                return
            }
            let replyLine = try #require(ACPRPC.encodeResponse(id: permID, result: ACPRPC.permissionCancelledResponse()))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("cancelled"))
            #expect(server.sessions["sess_fake_1"]?.history.isEmpty == true)

            let loadLines = server.handle(line: requestLine(
                id: 4,
                method: "session/load",
                params: ACPRPC.sessionLoadParams(sessionID: "sess_fake_1", cwd: "/tmp")
            ))
            #expect(loadLines.count == 1) // Only the session/load response, no replayed chunks
        }

        // 2. Step-by-step streaming mode
        do {
            var server = FakeACPServer(scenario: .permissions, streamsStepByStep: true)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            _ = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Streamed cancel")])]
            )))
            var permID: ACPRPC.RequestID?
            while let frame = server.nextStreamedLine() {
                if case .serverRequest(let id, "session/request_permission", _)? = ACPRPC.decode(line: frame) {
                    permID = id
                }
            }
            let requestID = try #require(permID)
            let replyLine = try #require(ACPRPC.encodeResponse(id: requestID, result: ACPRPC.permissionCancelledResponse()))
            _ = server.handle(line: replyLine)
            while server.nextStreamedLine() != nil {}
            #expect(server.sessions["sess_fake_1"]?.history.isEmpty == true)
        }
    }

    @Test func debugBackendSharedStorePersistsSessionsAcrossReconnectsWhileTestConstructorStaysIsolated() async throws {
        FakeACPBackend.resetSharedStore()
        defer { FakeACPBackend.resetSharedStore() }

        let env = ["PLUME_ACP_FAKE": "default"]

        // First connection creates a session, mutates config, and completes a turn.
        let firstClient = try #require(FakeACPBackend.makeClient(environment: env))
        let firstStore = AntigravityItemStore()
        let firstCatalog = AntigravityCatalogStore()
        let firstSession = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: firstClient,
            itemStore: firstStore,
            catalogStore: firstCatalog
        )
        defer {
            firstSession.stop()
            firstStore.forget(tabID: firstSession.tabID)
            firstCatalog.forget(tabID: firstSession.tabID)
            StatusEngine.shared.forget(tabID: firstSession.tabID, taskID: firstSession.taskID)
            TabDirectoryStore.shared.forget(tabID: firstSession.tabID)
        }

        firstSession.start(workingDirectory: "/tmp/shared-store")
        try await waitUntil { firstSession.isReady }
        let savedID = try #require(firstSession.sessionID)

        firstSession.setModel(AgentModel(id: "gemini-4-carbon", label: "Gemini Carbon"))
        try await waitUntil { firstSession.model?.id == "gemini-4-carbon" }

        firstSession.submit(text: "Remember this turn")
        try await waitUntil { !firstSession.isWorking && firstSession.contextUsedTokens != nil }
        firstSession.stop()

        // Resume loader backed by the shared debug store discovers the persisted session.
        let resumeLoader = AntigravityResumableSessions(
            clientFactory: { FakeACPBackend.makeClient(environment: env)! },
            worktreesProvider: { _ in [] }
        )
        let listed = try await resumeLoader.load(workingDirectory: "/tmp/shared-store", repoPath: nil)
        #expect(listed.map(\.sessionID) == [savedID])
        #expect(listed.first?.displayTitle == "Remember this turn")

        // Second environment-backed connection replays the saved session via session/load.
        let secondClient = try #require(FakeACPBackend.makeClient(environment: env))
        let secondStore = AntigravityItemStore()
        let secondCatalog = AntigravityCatalogStore()
        let secondSession = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: secondClient,
            itemStore: secondStore,
            catalogStore: secondCatalog
        )
        defer {
            secondSession.stop()
            secondStore.forget(tabID: secondSession.tabID)
            secondCatalog.forget(tabID: secondSession.tabID)
            StatusEngine.shared.forget(tabID: secondSession.tabID, taskID: secondSession.taskID)
            TabDirectoryStore.shared.forget(tabID: secondSession.tabID)
        }

        secondSession.start(workingDirectory: "/tmp/shared-store", resumeSessionID: savedID)
        try await waitUntil { secondSession.isReady }

        #expect(secondSession.sessionID == savedID)
        #expect(secondSession.model?.id == "gemini-4-carbon")
        let replayedMessages = try #require(secondStore.transcript(forTab: secondSession.tabID)?.messages)
        #expect(replayedMessages.count == 2)
        #expect(replayedMessages[0].role == .user)
        #expect(replayedMessages[0].blocks == [.markdown("Remember this turn")])
        #expect(replayedMessages[1].role == .assistant)

        // Isolated test constructor does NOT see sessions in the shared debug store.
        let isolatedClient = FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default))
        let isolatedStore = AntigravityItemStore()
        let isolatedCatalog = AntigravityCatalogStore()
        let isolatedSession = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: isolatedClient,
            itemStore: isolatedStore,
            catalogStore: isolatedCatalog
        )
        defer {
            isolatedSession.stop()
            isolatedStore.forget(tabID: isolatedSession.tabID)
            isolatedCatalog.forget(tabID: isolatedSession.tabID)
            StatusEngine.shared.forget(tabID: isolatedSession.tabID, taskID: isolatedSession.taskID)
            TabDirectoryStore.shared.forget(tabID: isolatedSession.tabID)
        }

        isolatedSession.start(workingDirectory: "/tmp/isolated", resumeSessionID: savedID)
        try await waitUntil { isolatedSession.isReady }
        #expect(isolatedStore.transcript(forTab: isolatedSession.tabID)?.messages.isEmpty != false)
    }

    @Test func cancellingSlowStreamAndImmediatelyStartingSecondTurnDoesNotClobberPumpTask() async throws {
        let client = FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .slow, delayMS: 35))
        defer { client.stop() }

        var notificationCount = 0
        var turn2Chunks: [String] = []
        var turn2Armed = false
        var collectingTurn2 = false
        client.onNotification = { method, params in
            guard method == "session/update" else { return }
            notificationCount += 1
            let update = params["update"] ?? params
            // A turn opens with its thought chunk, so a Turn 1 frame already in
            // flight when Turn 2 is armed is never counted as Turn 2's.
            if turn2Armed, update["sessionUpdate"]?.stringValue == "agent_thought_chunk" {
                collectingTurn2 = true
            }
            if collectingTurn2,
               update["sessionUpdate"]?.stringValue == "agent_message_chunk",
               let text = update["content"]?["text"]?.stringValue {
                turn2Chunks.append(text)
            }
        }

        _ = try await client.request("initialize", params: ACPRPC.initializeParams())
        let sessionResult = try await client.request("session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp/slow-pump"))
        let sessionID = try #require(sessionResult["sessionId"]?.stringValue)

        // Start Turn 1 and wait until pump task #1 is actively streaming and sleeping between frames.
        let turn1 = Task {
            try await client.request(
                "session/prompt",
                params: ACPRPC.sessionPromptParams(
                    sessionID: sessionID,
                    prompt: [.object(["type": .string("text"), "text": .string("First slow turn")])]
                )
            )
        }
        try await waitUntil { notificationCount >= 1 }

        // Cancel Turn 1 and immediately start Turn 2 in the same turn so drainInbound cancels
        // task #1 and spawns task #2 before task #1's defer runs.
        turn2Armed = true
        let turn2Start = ContinuousClock.now
        client.notify("session/cancel", params: ACPRPC.sessionCancelParams(sessionID: sessionID))
        let turn2 = Task {
            try await client.request(
                "session/prompt",
                params: ACPRPC.sessionPromptParams(
                    sessionID: sessionID,
                    prompt: [.object(["type": .string("text"), "text": .string("Second slow turn")])]
                )
            )
        }

        let turn1Result = try await turn1.value
        #expect(turn1Result["stopReason"] == .string("cancelled"))

        // Let cancelled task #1 wake up and execute its defer, then send extra inbound requests
        // while Turn 2 is mid-stream. If task #1 had clobbered pumpTask = nil, each inbound
        // request would spawn a duplicate concurrent pump and drain Turn 2 prematurely.
        try await Task.sleep(for: .milliseconds(10))
        _ = try await client.request(
            "session/set_config_option",
            params: ACPRPC.setConfigOptionParams(sessionID: sessionID, configID: "model", value: "gemini-4-carbon")
        )
        _ = try await client.request(
            "session/set_config_option",
            params: ACPRPC.setConfigOptionParams(sessionID: sessionID, configID: "thought_level", value: "high")
        )

        let turn2Result = try await turn2.value
        let turn2Elapsed = ContinuousClock.now - turn2Start
        #expect(turn2Result["stopReason"] == .string("end_turn"))
        #expect(turn2Chunks.count == 5)
        #expect(turn2Chunks.first?.contains("Step 1:") == true)
        #expect(turn2Chunks.last?.contains("Step 5:") == true)
        // Single pump across 8 slow frames at 35ms each takes ~280ms; duplicate pumps would finish in ~105ms.
        #expect(turn2Elapsed >= .milliseconds(200))
    }

    @Test func subagentsScenarioEmitsSubagentAndWorkflowToolCalls() throws {
        var server = FakeACPServer(scenario: .subagents)
        _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
        _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))

        let lines = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
            sessionID: "sess_fake_1",
            prompt: [.object(["type": .string("text"), "text": .string("Delegate work")])]
        )))

        let updates: [JSONValue] = lines.compactMap { line in
            guard case .notification("session/update", let params)? = ACPRPC.decode(line: line) else { return nil }
            return params["update"] ?? params
        }

        let subagentStart = try #require(updates.first {
            $0["sessionUpdate"] == .string("tool_call") && $0["name"] == .string("invoke_subagent")
        })
        #expect(subagentStart["status"] == .string("in_progress"))
        #expect(subagentStart["rawInput"]?["Role"] == .string("Codebase Researcher"))
        #expect(subagentStart["rawInput"]?["TypeName"] == .string("research"))
        #expect(subagentStart["rawInput"]?["Prompt"] == .string("Audit providers"))
        let subagentCallID = try #require(subagentStart["toolCallId"]?.stringValue)

        let subagentDone = try #require(updates.first {
            $0["sessionUpdate"] == .string("tool_call_update") && $0["toolCallId"] == .string(subagentCallID)
        })
        #expect(subagentDone["status"] == .string("completed"))
        #expect(subagentDone["rawOutput"]?["conversationId"] == .string("fake-subagent-1"))

        let workflowStart = try #require(updates.first {
            $0["sessionUpdate"] == .string("tool_call") && $0["name"] == .string("run_workflow")
        })
        #expect(workflowStart["status"] == .string("in_progress"))
        #expect(workflowStart["rawInput"]?["Description"] == .string("Verify integration"))
        let script = try #require(workflowStart["rawInput"]?["Script"]?.stringValue)
        #expect(script.contains("phase('Scan')"))
        #expect(script.contains("phase('Verify')"))
        let workflowCallID = try #require(workflowStart["toolCallId"]?.stringValue)

        let workflowDone = try #require(updates.first {
            $0["sessionUpdate"] == .string("tool_call_update") && $0["toolCallId"] == .string(workflowCallID)
        })
        #expect(workflowDone["status"] == .string("completed"))

        #expect(updates.contains { $0["sessionUpdate"] == .string("agent_message_chunk") })
        #expect(try decodeResult(try #require(lines.last))["stopReason"] == .string("end_turn"))
    }

    /// Polls with no deadline: several conditions read plain test state that
    /// observation cannot see, and a loaded run can starve any fixed budget.
    private func waitUntil(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func questionsScenarioHandlesAcceptDeclineCancelAndSessionCancel() throws {
        // Accept
        do {
            var server = FakeACPServer(scenario: .questions)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Ask")])]
            )))

            guard case .serverRequest(let elicID, let method, _)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected elicitation/create server request")
                return
            }
            #expect(method == "elicitation/create")

            let replyLine = try #require(ACPRPC.encodeResponse(
                id: elicID,
                result: ACPRPC.elicitationAcceptResult(content: ["q1": .string("opt_a"), "q2": .array([.string("x")])])
            ))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("end_turn"))
            #expect(post.contains { $0.contains("action: accept") && $0.contains(#"\"q1\":\"opt_a\""#) })
        }

        // Decline
        do {
            var server = FakeACPServer(scenario: .questions)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Ask")])]
            )))
            guard case .serverRequest(let elicID, _, _)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected elicitation request")
                return
            }
            let replyLine = try #require(ACPRPC.encodeResponse(id: elicID, result: ACPRPC.elicitationDeclineResult(cancelled: false)))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("end_turn"))
            #expect(post.contains { $0.contains("Elicitation declined") })
        }

        // Cancel
        do {
            var server = FakeACPServer(scenario: .questions)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Ask")])]
            )))
            guard case .serverRequest(let elicID, _, _)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected elicitation request")
                return
            }
            let replyLine = try #require(ACPRPC.encodeResponse(id: elicID, result: ACPRPC.elicitationDeclineResult(cancelled: true)))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("cancelled"))
            #expect(server.sessions["sess_fake_1"]?.history.isEmpty == true)
        }

        // session/cancel clears pending elicitation and cancels active prompt
        do {
            var server = FakeACPServer(scenario: .questions)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            _ = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Ask")])]
            )))
            #expect(server.activeTurn?.pendingElicitation != nil)

            let cancelLine = try #require(ACPRPC.encodeNotification(
                method: "session/cancel",
                params: ACPRPC.sessionCancelParams(sessionID: "sess_fake_1")
            ))
            let cancelled = server.handle(line: cancelLine)
            #expect(server.activeTurn == nil)
            #expect(try decodeResult(try #require(cancelled.first))["stopReason"] == .string("cancelled"))
        }
    }

    @Test func planApprovalScenarioHandlesApproveRejectAndCancel() throws {
        // Approve
        do {
            var server = FakeACPServer(scenario: .planApproval)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Plan")])]
            )))
            guard case .serverRequest(let permID, let method, let params)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected ExitPlanMode permission request")
                return
            }
            #expect(method == "session/request_permission")
            #expect(params["toolCall"]?["name"] == .string("ExitPlanMode"))

            let replyLine = try #require(ACPRPC.encodeResponse(
                id: permID,
                result: ACPRPC.permissionSelectedResponse(optionID: "allow_once")
            ))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("end_turn"))
            #expect(post.contains { $0.contains("Plan approved") })
        }

        // Reject
        do {
            var server = FakeACPServer(scenario: .planApproval)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Plan")])]
            )))
            guard case .serverRequest(let permID, _, _)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected plan approval request")
                return
            }
            let replyLine = try #require(ACPRPC.encodeResponse(
                id: permID,
                result: ACPRPC.permissionSelectedResponse(optionID: "reject_once")
            ))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("end_turn"))
            #expect(post.contains { $0.contains("Plan rejected") })
        }

        // Cancel
        do {
            var server = FakeACPServer(scenario: .planApproval)
            _ = server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
            _ = server.handle(line: requestLine(id: 2, method: "session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp")))
            let pre = server.handle(line: requestLine(id: 3, method: "session/prompt", params: ACPRPC.sessionPromptParams(
                sessionID: "sess_fake_1",
                prompt: [.object(["type": .string("text"), "text": .string("Plan")])]
            )))
            guard case .serverRequest(let permID, _, _)? = ACPRPC.decode(line: try #require(pre.last)) else {
                Issue.record("expected plan approval request")
                return
            }
            let replyLine = try #require(ACPRPC.encodeResponse(id: permID, result: ACPRPC.permissionCancelledResponse()))
            let post = server.handle(line: replyLine)
            #expect(try decodeResult(try #require(post.last))["stopReason"] == .string("cancelled"))
            #expect(server.sessions["sess_fake_1"]?.history.isEmpty == true)
        }
    }

    @Test func sessionListFiltersByStandardizedCwdOrdersNewestFirstAndHonorsFailKnob() throws {
        var server = FakeACPServer(scenario: .default)
        let initResult = try decodeResult(server.handle(line: requestLine(
            id: 1,
            method: "initialize",
            params: ACPRPC.initializeParams()
        ))[0])
        let caps = ACPRPC.AgentCapabilities(initializeResult: initResult)
        #expect(caps.supportsList)

        let firstID = try #require(decodeResult(server.handle(line: requestLine(
            id: 2,
            method: "session/new",
            params: ACPRPC.sessionNewParams(cwd: "/tmp/repo-a/")
        ))[0])["sessionId"]?.stringValue)

        let secondID = try #require(decodeResult(server.handle(line: requestLine(
            id: 3,
            method: "session/new",
            params: ACPRPC.sessionNewParams(cwd: "/tmp/repo-a")
        ))[0])["sessionId"]?.stringValue)

        let otherID = try #require(decodeResult(server.handle(line: requestLine(
            id: 4,
            method: "session/new",
            params: ACPRPC.sessionNewParams(cwd: "/tmp/repo-b")
        ))[0])["sessionId"]?.stringValue)

        // Before prompting, secondID is newer than firstID in /tmp/repo-a.
        let initialList = ACPRPC.SessionListResponse(json: try decodeResult(server.handle(line: requestLine(
            id: 5,
            method: "session/list",
            params: ACPRPC.sessionListParams(cwd: "/tmp/repo-a")
        ))[0]))
        #expect(initialList.sessions.map(\.sessionID) == [secondID, firstID])
        #expect(initialList.sessions.allSatisfy { $0.title == nil && $0.updatedAt != nil })

        // Prompting firstID sets its title from the first prompt and advances its updatedAt above secondID.
        _ = server.handle(line: requestLine(
            id: 6,
            method: "session/prompt",
            params: ACPRPC.sessionPromptParams(
                sessionID: firstID,
                prompt: [.object(["type": .string("text"), "text": .string("Fix sidebar layout\nMore details")])]
            )
        ))
        // A second prompt advances updatedAt but preserves the initial title.
        _ = server.handle(line: requestLine(
            id: 7,
            method: "session/prompt",
            params: ACPRPC.sessionPromptParams(
                sessionID: firstID,
                prompt: [.object(["type": .string("text"), "text": .string("Follow-up question")])]
            )
        ))

        let filteredWithTrailingSlash = ACPRPC.SessionListResponse(json: try decodeResult(server.handle(line: requestLine(
            id: 8,
            method: "session/list",
            params: ACPRPC.sessionListParams(cwd: "/tmp/repo-a///")
        ))[0]))
        #expect(filteredWithTrailingSlash.sessions.map(\.sessionID) == [firstID, secondID])
        #expect(filteredWithTrailingSlash.sessions[0].title == "Fix sidebar layout")
        #expect(filteredWithTrailingSlash.sessions[1].title == nil)
        let firstUpdated = try #require(filteredWithTrailingSlash.sessions[0].updatedAt)
        let secondUpdated = try #require(filteredWithTrailingSlash.sessions[1].updatedAt)
        #expect(firstUpdated > secondUpdated)

        // Omitting cwd lists all sessions newest-first.
        let allSessions = ACPRPC.SessionListResponse(json: try decodeResult(server.handle(line: requestLine(
            id: 9,
            method: "session/list",
            params: ACPRPC.sessionListParams(cwd: nil)
        ))[0]))
        #expect(allSessions.sessions.map(\.sessionID) == [firstID, otherID, secondID])

        // PLUME_ACP_FAKE_FAIL=session/list returns a JSON-RPC -32000 error.
        let failKnobs = try #require(FakeACPKnobs.fromEnvironment([
            "PLUME_ACP_FAKE": "default",
            "PLUME_ACP_FAKE_FAIL": "session/list"
        ]))
        var failingServer = FakeACPServer(knobs: failKnobs)
        _ = failingServer.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams()))
        let err = try decodeError(failingServer.handle(line: requestLine(
            id: 2,
            method: "session/list",
            params: ACPRPC.sessionListParams(cwd: "/tmp/repo-a")
        ))[0])
        #expect(err.code == -32000)
        #expect(err.message.contains("session/list"))
    }

    @Test func advertisesAndRecordsAdditionalDirectoriesAcrossSessionOpenMethods() throws {
        var server = FakeACPServer(scenario: .default)

        let initLine = try #require(
            server.handle(line: requestLine(id: 1, method: "initialize", params: ACPRPC.initializeParams())).first
        )
        let initResult = try decodeResult(initLine)
        let caps = ACPRPC.AgentCapabilities(initializeResult: initResult)
        #expect(caps.supportsAdditionalDirectories)

        let newLines = server.handle(line: requestLine(
            id: 2,
            method: "session/new",
            params: ACPRPC.sessionNewParams(cwd: "/tmp/proj", additionalDirectories: ["/tmp/extra1", "/tmp/extra2"])
        ))
        let newLine = try #require(newLines.first)
        let sessionID = try #require(decodeResult(newLine)["sessionId"]?.stringValue)
        #expect(server.sessions[sessionID]?.additionalDirectories == ["/tmp/extra1", "/tmp/extra2"])

        _ = server.handle(line: requestLine(
            id: 3,
            method: "session/load",
            params: ACPRPC.sessionLoadParams(sessionID: sessionID, cwd: "/tmp/proj", additionalDirectories: ["/tmp/loaded"])
        ))
        #expect(server.sessions[sessionID]?.additionalDirectories == ["/tmp/loaded"])

        _ = server.handle(line: requestLine(
            id: 4,
            method: "session/resume",
            params: ACPRPC.sessionResumeParams(sessionID: sessionID, cwd: "/tmp/proj", additionalDirectories: ["/tmp/resumed"])
        ))
        #expect(server.sessions[sessionID]?.additionalDirectories == ["/tmp/resumed"])

        _ = server.handle(line: requestLine(
            id: 5,
            method: "session/load",
            params: ACPRPC.sessionLoadParams(sessionID: sessionID, cwd: "/tmp/proj")
        ))
        #expect(server.sessions[sessionID]?.additionalDirectories == [])
    }

    // MARK: - Helpers

    private func requestLine(id: Int, method: String, params: JSONValue) -> String {
        ACPRPC.encodeRequest(id: .number(id), method: method, params: params) ?? "{}"
    }

    private func decodeResult(_ line: String) throws -> JSONValue {
        guard case .response(_, let result)? = ACPRPC.decode(line: line) else {
            Issue.record("expected response, got \(line)")
            return .null
        }
        return result
    }

    private func decodeError(_ line: String) throws -> ACPRPC.ErrorBody {
        guard case .failure(_, let error)? = ACPRPC.decode(line: line) else {
            Issue.record("expected error failure, got \(line)")
            return ACPRPC.ErrorBody(code: 0, message: "")
        }
        return error
    }

    private func updateKind(in line: String) -> String? {
        guard case .notification(let method, let params)? = ACPRPC.decode(line: line),
              method == "session/update"
        else { return nil }
        return (params["update"] ?? params)["sessionUpdate"]?.stringValue
    }
}
