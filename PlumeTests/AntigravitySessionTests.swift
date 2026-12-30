import AppKit
import Foundation
import SwiftData
import SwiftUI
import Testing

@testable import Plume

@MainActor
@Suite(.serialized)
struct AntigravitySessionTests {
    private func makeSession(
        knobs: FakeACPKnobs = FakeACPKnobs(scenario: .default),
        seededSessions: [FakeACPServer.SeededSession] = []
    ) -> (AntigravitySession, AntigravityItemStore) {
        let store = AntigravityItemStore()
        let catalogStore = AntigravityCatalogStore()
        let backgroundTaskTracker = AntigravityBackgroundTaskTracker(tracker: BackgroundTaskTracker())
        let client = FakeACPBackend.makeClient(knobs: knobs, seededSessions: seededSessions)
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: store,
            catalogStore: catalogStore,
            backgroundTaskTracker: backgroundTaskTracker
        )
        return (session, store)
    }

    private func cleanup(_ session: AntigravitySession) {
        session.stop()
        session.itemStore.forget(tabID: session.tabID)
        session.catalogStore.forget(tabID: session.tabID)
        session.backgroundTaskTracker.forget(tabID: session.tabID)
        StatusEngine.shared.forget(tabID: session.tabID, taskID: session.taskID)
        TabDirectoryStore.shared.forget(tabID: session.tabID)
        TitleStore.shared.beginNewConversation(forTab: session.tabID)
    }

    @Test func handshakeCreatesSessionAppliesConfigAndCompletesDefaultTurn() async throws {
        let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .default))
        defer { cleanup(session) }

        var reportedSessionID: String?
        session.start(
            workingDirectory: "/tmp/antigravity-repo",
            onSessionID: { reportedSessionID = $0 }
        )

        try await waitUntil { session.isReady }

        #expect(session.sessionID == "sess_fake_1")
        #expect(reportedSessionID == "sess_fake_1")
        #expect(session.supportsImages)
        #expect(session.agentCapabilities.loadSession)
        #expect(session.agentCapabilities.supportsResume)
        #expect(session.model?.id == "gemini-4-neon")
        #expect(session.effort == .medium)
        #expect(session.currentModePreset?.id == "default")
        #expect(session.permissionMode == .manual)
        #expect(TabDirectoryStore.shared.directory(forTab: session.tabID) == "/tmp/antigravity-repo")
        #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .awaitingReply)

        let delivery = session.submit(blocks: [.text("Update greeting")])
        #expect(delivery == .sent)

        try await waitUntil { !session.isWorking && session.contextUsedTokens != nil }

        #expect(session.contextUsedTokens == 4_200)
        #expect(session.contextWindow == 1_000_000)
        #expect(session.sessionCostUSD == 0.012)
        #expect(session.slashCommands.map(\.name) == ["explain", "review", "test"])
        #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .awaitingReply)

        let transcript = try #require(store.transcript(forTab: session.tabID))
        #expect(transcript.messages.contains { $0.role == .user && $0.blocks == [.markdown("Update greeting")] })
        #expect(transcript.messages.contains {
            if case .thinking? = $0.blocks.first { return true }
            return false
        })
        #expect(transcript.messages.contains {
            if case .toolCall(let call)? = $0.blocks.first, call.name == "Edit" {
                if case .diff(let diff) = call.input { return diff.path == "Sources/Greeting.swift" }
            }
            return false
        })
    }

    @Test func handshakeResumesViaSessionLoadAndFallsBackWhenUnknown() async throws {
        let seeded = FakeACPServer.SeededSession(
            id: "sess_existing",
            cwd: "/tmp/replayed",
            model: "gemini-4-carbon",
            mode: "plan",
            thoughtLevel: "high",
            history: [
                .init(userText: "Earlier question", assistantText: "Earlier answer")
            ]
        )
        let (resumed, store) = makeSession(knobs: FakeACPKnobs(scenario: .default), seededSessions: [seeded])
        defer { cleanup(resumed) }

        resumed.start(workingDirectory: "/tmp/replayed", resumeSessionID: "sess_existing")
        try await waitUntil { resumed.isReady }

        #expect(resumed.sessionID == "sess_existing")
        #expect(resumed.model?.id == "gemini-4-carbon")
        #expect(resumed.currentModePreset?.id == "plan")
        #expect(resumed.effort == .high)

        let messages = try #require(store.transcript(forTab: resumed.tabID)?.messages)
        #expect(messages.count == 2)
        #expect(messages[0].role == .user)
        #expect(messages[0].blocks == [.markdown("Earlier question")])
        #expect(messages[1].role == .assistant)
        #expect(messages[1].blocks == [.markdown("Earlier answer")])

        // Unknown resumeSessionID falls back cleanly to session/new.
        let (fallback, _) = makeSession(knobs: FakeACPKnobs(scenario: .default))
        defer { cleanup(fallback) }

        fallback.start(workingDirectory: "/tmp/fallback", resumeSessionID: "sess_missing")
        try await waitUntil { fallback.isReady }
        #expect(fallback.sessionID == "sess_fake_1")
    }

    @Test func permissionFlowHandlesAllowDenyAndCancelWithStatusTransitions() async throws {
        // 1. Allow path
        do {
            let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .permissions))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/perm")
            try await waitUntil { session.isReady }

            session.submit(text: "Run tests")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            #expect(session.isWorking)
            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .permissionNeeded)
            let permission = try #require(session.pendingPermissions.first)
            #expect(permission.toolName == "Bash")
            #expect(permission.decisions.map(\.id) == ["allow_once", "allow_always", "reject_once", "reject_always"])

            session.resolve(permission, with: .allow(updatedInput: permission.input))
            #expect(session.pendingPermissions.isEmpty)

            try await waitUntil { !session.isWorking }
            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .awaitingReply)
            let transcript = try #require(store.transcript(forTab: session.tabID))
            #expect(transcript.messages.contains { message in
                if case .markdown(let text)? = message.blocks.first {
                    return text.contains("Permission granted")
                }
                return false
            })
        }

        // 2. Deny path
        do {
            let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .permissions))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/perm-deny")
            try await waitUntil { session.isReady }

            session.submit(text: "Run tests")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            let permission = try #require(session.pendingPermissions.first)
            session.resolve(permission, with: .deny(message: ""))

            try await waitUntil { !session.isWorking }
            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .awaitingReply)
            let transcript = try #require(store.transcript(forTab: session.tabID))
            #expect(transcript.messages.contains { message in
                if case .markdown(let text)? = message.blocks.first {
                    return text.contains("skipped running")
                }
                return false
            })
        }

        // 3. Cancel / interrupt path
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .permissions))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/perm-cancel")
            try await waitUntil { session.isReady }

            session.submit(text: "Run tests")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            session.interrupt()
            try await waitUntil { !session.isWorking }
            #expect(session.pendingPermissions.isEmpty)
            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .interrupted)
        }
    }

    @Test func queuesMidTurnMessagesAndSendNowInterruptsAndMergesIntoOneTurn() async throws {
        let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .permissions))
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/queue")
        try await waitUntil { session.isReady }

        #expect(session.submit(blocks: [.text("First prompt")]) == .sent)
        try await waitUntil { !session.pendingPermissions.isEmpty }

        #expect(session.submit(blocks: [.text("Queued A")]) == .queued)
        #expect(session.submit(blocks: [.text("Queued B")]) == .queued)
        #expect(session.queuedMessages.count == 2)
        #expect(session.canEditQueuedMessage(at: 0))

        let withdrawn = session.removeQueuedMessage(at: 1)
        #expect(withdrawn == [.text("Queued B")])
        #expect(session.queuedMessages.count == 1)
        #expect(session.withdrawnQueuedMessages.count == 1)

        session.sendNow(appending: [.text("Urgent C")])

        try await waitUntil {
            guard let messages = store.transcript(forTab: session.tabID)?.messages else { return false }
            return messages.contains { $0.role == .user && $0.blocks == [.markdown("Queued A\n\nUrgent C")] }
        }
        #expect(session.queuedMessages.isEmpty)
    }

    @Test func interruptCancelsSlowStreamingTurnDeterministically() async throws {
        let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .slow, delayMS: 80))
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/slow")
        try await waitUntil { session.isReady }

        session.submit(text: "Stream slowly")
        try await waitUntil {
            (store.transcript(forTab: session.tabID)?.messages.count ?? 0) >= 2 && session.isWorking
        }

        session.interrupt()
        try await waitUntil { !session.isWorking }
        #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .interrupted)
    }

    @Test func updatesModelEffortAndModeViaSetConfigOptionAndFallsBackOnError() async throws {
        // Happy path via session/set_config_option
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .default))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/config")
            try await waitUntil { session.isReady }

            session.setModel(AgentModel(id: "gemini-4-carbon", label: "Gemini Carbon"))
            session.setEffort(.xhigh)
            session.setPermissionPreset(.antigravityAcceptEdits)

            try await waitUntil {
                session.model?.id == "gemini-4-carbon"
                    && session.effort == .xhigh
                    && session.currentModePreset?.id == "accept-edits"
                    && session.permissionMode == .acceptEdits
            }
        }

        // Fallback path: session/set_config_option fails -> falls back to session/set_model & session/set_mode
        do {
            @MainActor final class FallbackSpy {
                var server = FakeACPServer(knobs: FakeACPKnobs(
                    scenario: .default,
                    failingMethods: ["session/set_config_option"]
                ))
                var recordedMethods: [String] = []
                weak var client: ACPClient?

                func write(_ line: String) -> Bool {
                    if case .serverRequest(_, let method, _)? = ACPRPC.decode(line: line) {
                        recordedMethods.append(method)
                    }
                    let outbound = server.handle(line: line)
                    Task { @MainActor [weak self] in
                        for out in outbound {
                            self?.client?.receive(line: out)
                        }
                    }
                    return true
                }
            }

            let spy = FallbackSpy()
            let client = ACPClient { line in spy.write(line) }
            spy.client = client

            let store = AntigravityItemStore()
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: store,
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/config-fallback")
            try await waitUntil { session.isReady }

            session.setModel(AgentModel(id: "gemini-helium", label: "Gemini Helium"))
            session.setPermissionPreset(.antigravityPlan)

            try await waitUntil {
                spy.recordedMethods.contains("session/set_model") && spy.recordedMethods.contains("session/set_mode")
            }
            #expect(spy.recordedMethods.contains("session/set_config_option"))
            #expect(session.model?.id == "gemini-helium")
            #expect(session.currentModePreset?.id == "plan")
        }
    }

    // MARK: - Updates the agent sends on its own

    private func receive(_ update: [String: JSONValue], in session: AntigravitySession) throws {
        let sessionID = try #require(session.sessionID)
        let line = try #require(ACPRPC.encodeNotification(
            method: "session/update",
            params: .object(["sessionId": .string(sessionID), "update": .object(update)])
        ))
        session.client.receive(line: line)
    }

    private func receiveMode(_ id: String, in session: AntigravitySession) throws {
        try receive(["sessionUpdate": .string("current_mode_update"), "currentModeId": .string(id)], in: session)
    }

    @Test func aModeTheAgentChangesShowsInTheComposer() async throws {
        let (session, _) = makeSession()
        defer { cleanup(session) }
        session.start(workingDirectory: "/tmp/live-mode")
        try await waitUntil { session.isReady }

        try receiveMode("plan", in: session)
        #expect(session.currentModePreset?.id == "plan")
        #expect(session.permissionMode == .plan)
    }

    @Test func aModeTheAgentReportsDuringTheUsersOwnChangeWaits() async throws {
        let (session, _) = makeSession()
        defer { cleanup(session) }
        session.start(workingDirectory: "/tmp/pending-mode")
        try await waitUntil { session.isReady }

        session.setPermissionPreset(.antigravityPlan)
        try receiveMode("accept-edits", in: session)
        #expect(session.currentModePreset?.id == "plan")
    }

    @Test func aRefusedModeChangeFallsBackToTheModeTheAgentReportedMeanwhile() async throws {
        let (session, _) = makeSession(knobs: FakeACPKnobs(
            failingMethods: ["session/set_config_option", "session/set_mode"]
        ))
        defer { cleanup(session) }
        session.start(workingDirectory: "/tmp/refused-mode")
        try await waitUntil { session.isReady }

        session.setPermissionPreset(.antigravityPlan)
        try receiveMode("accept-edits", in: session)
        try await waitUntil { session.currentModePreset?.id != "plan" }
        #expect(session.currentModePreset?.id == "accept-edits")
    }

    @Test func aTitleTheAgentSendsNamesTheTabAndABlankOneKeepsIt() async throws {
        let (session, _) = makeSession()
        defer { cleanup(session) }
        session.start(workingDirectory: "/tmp/live-title")
        try await waitUntil { session.isReady }

        try receive(["sessionUpdate": .string("session_info_update"), "title": .string("  Fix the login  ")], in: session)
        #expect(TitleStore.shared.title(forTab: session.tabID) == "Fix the login")
        #expect(TitleStore.shared.source(forTab: session.tabID) == .reply)

        try receive(["sessionUpdate": .string("session_info_update"), "title": .string("  \n")], in: session)
        #expect(TitleStore.shared.title(forTab: session.tabID) == "Fix the login")
    }

    @Test func aCostInAnotherCurrencyIsNotShownAsDollars() async throws {
        let (session, _) = makeSession()
        defer { cleanup(session) }
        session.start(workingDirectory: "/tmp/live-cost")
        try await waitUntil { session.isReady }

        func receiveCost(_ amount: Double, _ currency: String) throws {
            try receive([
                "sessionUpdate": .string("usage_update"), "used": .number(amount),
                "cost": .object(["amount": .number(amount), "currency": .string(currency)])
            ], in: session)
        }
        try receiveCost(2, "USD")
        try receiveCost(300, "JPY")
        #expect(session.contextUsedTokens == 300)
        #expect(session.sessionCostUSD == 2)
    }

    @Test func classifiesLaunchExitAndHandshakeFailures() async throws {
        // 1. Missing binary on PATH
        do {
            let client = ACPClient { _ in true }
            let store = AntigravityItemStore()
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: store,
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            client.simulateExit(status: 127, stderr: "zsh: command not found: agy")
            let failure = try #require(session.startFailure)
            #expect(failure.title == "Antigravity isn't on PATH")
            #expect(failure.remedy == .installCLI)
            #expect(session.hasExited)
            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .error)
        }

        // 2. Handshake failure via PLUME_ACP_FAKE_FAIL=initialize
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(
                scenario: .error,
                failingMethods: ["initialize"]
            ))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/init-fail")
            try await waitUntil { session.hasExited }

            let failure = try #require(session.startFailure)
            #expect(failure.title == "Antigravity couldn't start")
            #expect(failure.remedy == .retry)
            #expect(session.lastError?.contains("initialize") == true)
            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .error)
        }

        // 3. Intentional stop produces no startFailure
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .default))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/stopped")
            try await waitUntil { session.isReady }
            session.stop()
            session.client.simulateExit(status: 143, stderr: "terminated")
            #expect(session.startFailure == nil)
            #expect(session.lastError == nil)
        }
    }

    @Test func handshakeUsesSessionResumeWhenLoadSessionIsFalseAndFallsBackOnError() async throws {
        @MainActor final class ResumeTransport {
            var methods: [String] = []
            var failResume: Bool
            weak var client: ACPClient?

            init(failResume: Bool) {
                self.failResume = failResume
            }

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                    return true
                }
                methods.append(method)
                let responseLine: String?
                switch method {
                case "initialize":
                    responseLine = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([
                            "loadSession": .bool(false),
                            "sessionCapabilities": .object(["resume": .object([:])])
                        ])
                    ]))
                case "session/resume":
                    if failResume {
                        responseLine = ACPRPC.encodeError(id: id, code: -32602, message: "Unknown session")
                    } else {
                        responseLine = ACPRPC.encodeResponse(id: id, result: .object([
                            "sessionId": .string("sess_resumed_42"),
                            "configOptions": .array([
                                .object([
                                    "id": .string("model"),
                                    "category": .string("model"),
                                    "currentValue": .string("flash"),
                                    "options": .array([
                                        .object(["value": .string("pro"), "name": .string("Gemini Pro")]),
                                        .object(["value": .string("flash"), "name": .string("Gemini Flash")])
                                    ])
                                ]),
                                .object([
                                    "id": .string("thought_level"),
                                    "category": .string("thought_level"),
                                    "currentValue": .string("high"),
                                    "options": .array([
                                        .object(["value": .string("low"), "name": .string("Low")]),
                                        .object(["value": .string("medium"), "name": .string("Medium")]),
                                        .object(["value": .string("high"), "name": .string("High")])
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
                    }
                case "session/new":
                    responseLine = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_fresh_1"),
                        "configOptions": .array([])
                    ]))
                default:
                    responseLine = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")
                }
                Task { @MainActor [weak self] in
                    if let responseLine {
                        self?.client?.receive(line: responseLine)
                    }
                }
                return true
            }
        }

        // 1. Happy path: loadSession == false, supportsResume == true -> uses session/resume
        do {
            let transport = ResumeTransport(failResume: false)
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/resume", resumeSessionID: "sess_resumed_42")
            try await waitUntil { session.isReady }

            #expect(transport.methods == ["initialize", "session/resume"])
            #expect(session.sessionID == "sess_resumed_42")
            #expect(session.model?.id == "flash")
            #expect(session.effort == .high)
            #expect(session.currentModePreset?.id == "plan")
        }

        // 2. Server error on session/resume -> falls back to session/new
        do {
            let transport = ResumeTransport(failResume: true)
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/resume-fallback", resumeSessionID: "sess_gone")
            try await waitUntil { session.isReady }

            #expect(transport.methods == ["initialize", "session/resume", "session/new"])
            #expect(session.sessionID == "sess_fresh_1")
        }
    }

    @Test func midHandshakeConfigOverridesOutOfOrderResponsesAndFailureRollbacks() async throws {
        // 1. Changes made before isReady (during handshake) are preserved and applied after session/new
        do {
            @MainActor final class PausingHandshakeTransport {
                var server = FakeACPServer(scenario: .default)
                var heldInitializeOutbound: [String]?
                var appliedConfigMutations: [(configID: String, value: String)] = []
                weak var client: ACPClient?

                func write(_ line: String) -> Bool {
                    if case .serverRequest(_, let method, let params)? = ACPRPC.decode(line: line) {
                        if method == "session/set_config_option",
                           let configID = params["configId"]?.stringValue,
                           let value = params["value"]?.stringValue {
                            appliedConfigMutations.append((configID, value))
                        }
                        let outbound = server.handle(line: line)
                        if method == "initialize" {
                            heldInitializeOutbound = outbound
                            return true
                        }
                        Task { @MainActor [weak self] in
                            for out in outbound { self?.client?.receive(line: out) }
                        }
                        return true
                    }
                    return true
                }

                func releaseInitialize() {
                    guard let outbound = heldInitializeOutbound else { return }
                    heldInitializeOutbound = nil
                    for out in outbound { client?.receive(line: out) }
                }
            }

            let transport = PausingHandshakeTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/mid-handshake")
            try await waitUntil { transport.heldInitializeOutbound != nil }
            #expect(!session.isReady)

            session.setModel(AgentModel(id: "gemini-4-carbon", label: "Gemini Carbon"))
            session.setEffort(.high)
            session.setPermissionPreset(.antigravityPlan)

            transport.releaseInitialize()
            try await waitUntil { session.isReady }

            #expect(session.model?.id == "gemini-4-carbon")
            #expect(session.effort == .high)
            #expect(session.currentModePreset?.id == "plan")
            #expect(transport.appliedConfigMutations.contains { $0.configID == "model" && $0.value == "gemini-4-carbon" })
            #expect(transport.appliedConfigMutations.contains { $0.configID == "thought_level" && $0.value == "high" })
            #expect(transport.appliedConfigMutations.contains { $0.configID == "mode" && $0.value == "plan" })
        }

        // 2. Out-of-order response from an older config mutation does not overwrite a newer selection
        do {
            @MainActor final class ReorderingTransport {
                var server = FakeACPServer(scenario: .default)
                var heldModelReplies: [(value: String, outbound: [String])] = []
                weak var client: ACPClient?

                func write(_ line: String) -> Bool {
                    if case .serverRequest(_, let method, let params)? = ACPRPC.decode(line: line) {
                        let outbound = server.handle(line: line)
                        if method == "session/set_config_option",
                           params["configId"]?.stringValue == "model",
                           let value = params["value"]?.stringValue {
                            heldModelReplies.append((value, outbound))
                            return true
                        }
                        Task { @MainActor [weak self] in
                            for out in outbound { self?.client?.receive(line: out) }
                        }
                        return true
                    }
                    return true
                }

                func deliver(index: Int) {
                    for out in heldModelReplies[index].outbound {
                        client?.receive(line: out)
                    }
                }
            }

            let transport = ReorderingTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/out-of-order")
            try await waitUntil { session.isReady }

            session.setModel(AgentModel(id: "gemini-4-carbon", label: "Gemini Carbon"))
            session.setModel(AgentModel(id: "gemini-helium", label: "Gemini Helium"))
            try await waitUntil { transport.heldModelReplies.count == 2 }

            // Deliver newer response ("gemini-helium") first, then stale response ("gemini-4-carbon").
            transport.deliver(index: 1)
            await drainMainActor()
            #expect(session.model?.id == "gemini-helium")

            transport.deliver(index: 0)
            await drainMainActor()
            #expect(session.model?.id == "gemini-helium")
        }

        // 3. When both primary and fallback config mutations fail, optimistic values revert to confirmed state
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(
                scenario: .default,
                failingMethods: ["session/set_config_option", "session/set_model", "session/set_mode"]
            ))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/rollback")
            try await waitUntil { session.isReady }

            #expect(session.model?.id == "gemini-4-neon")
            #expect(session.effort == .medium)
            #expect(session.currentModePreset?.id == "default")

            session.setModel(AgentModel(id: "gemini-4-carbon", label: "Gemini Carbon"))
            session.setEffort(.high)
            session.setPermissionPreset(.antigravityPlan)

            // Optimistically mutated immediately.
            #expect(session.model?.id == "gemini-4-carbon")
            #expect(session.effort == .high)
            #expect(session.currentModePreset?.id == "plan")

            try await waitUntil {
                session.model?.id == "gemini-4-neon"
                    && session.effort == .medium
                    && session.currentModePreset?.id == "default"
                    && session.permissionMode == .manual
            }
        }
    }

    @Test func failBeforeLaunchPreservesQueuedPromptAndRelaunchDeliversIt() async throws {
        let task = WorkTask(title: "Missing CLI", orderIndex: 0)
        let tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        tab.provider = .antigravity
        tab.transport = .headless

        let previousFactory = ACPClient.debugClientFactory
        defer {
            ACPClient.debugClientFactory = previousFactory
            AgentSessionManager.shared.closeSession(for: tab.id)
            AntigravityItemStore.shared.forget(tabID: tab.id)
            AntigravityCatalogStore.shared.forget(tabID: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
            TabDirectoryStore.shared.forget(tabID: tab.id)
            TitleStore.shared.beginNewConversation(forTab: tab.id)
        }

        // Seed a session that failed before launch with a submitted prompt.
        let initialSession = try #require(
            AgentSessionManager.shared.session(for: tab.id, taskID: task.id, provider: .antigravity) as? AntigravitySession
        )
        initialSession.failBeforeLaunch(
            blocks: [.text("Deliver after install")],
            status: 127,
            stderr: "agy: command not found"
        )

        #expect(initialSession.hasExited)
        #expect(initialSession.startFailure?.remedy == .installCLI)
        #expect(initialSession.queuedMessages == [[.text("Deliver after install")]])
        #expect(StatusEngine.shared.agentStatus(forTab: tab.id) == .error)

        // Simulate CLI becoming available via the debug client seam and relaunching.
        ACPClient.debugClientFactory = {
            FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default))
        }
        let relaunched = try #require(
            AgentLauncher.relaunchHeadless(task: task, tab: tab) as? AntigravitySession
        )
        ACPClient.debugClientFactory = previousFactory

        try await waitUntil {
            relaunched.isReady
                && !relaunched.isWorking
                && (AntigravityItemStore.shared.transcript(forTab: tab.id)?.messages.contains {
                    $0.role == .user && $0.blocks == [.markdown("Deliver after install")]
                } ?? false)
        }
        #expect(relaunched.queuedMessages.isEmpty)
        #expect(StatusEngine.shared.agentStatus(forTab: tab.id) == .awaitingReply)
    }

    @Test func sendsQueueAsOneTurnClearsWhenQueueIsEmptied() async throws {
        let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .permissions))
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/queue-clear")
        try await waitUntil { session.isReady }

        #expect(session.submit(blocks: [.text("First turn")]) == .sent)
        try await waitUntil { !session.pendingPermissions.isEmpty }

        #expect(session.submit(blocks: [.text("Removed before cancel finishes")]) == .queued)
        session.sendNow(appending: [])
        _ = session.removeQueuedMessage(at: 0)
        #expect(session.queuedMessages.isEmpty)

        try await waitUntil { !session.isWorking }
        #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .interrupted)

        // Next turn queues two follow-ups; they must send one at a time, not merged.
        #expect(session.submit(blocks: [.text("Turn 2")]) == .sent)
        try await waitUntil { !session.pendingPermissions.isEmpty }
        #expect(session.submit(blocks: [.text("Turn 3")]) == .queued)
        #expect(session.submit(blocks: [.text("Turn 4")]) == .queued)

        let permission = try #require(session.pendingPermissions.first)
        session.resolve(permission, with: .allow(updatedInput: permission.input))

        try await waitUntil {
            guard let messages = store.transcript(forTab: session.tabID)?.messages else { return false }
            return messages.contains { $0.role == .user && $0.blocks == [.markdown("Turn 3")] }
        }
        #expect(session.queuedMessages == [[.text("Turn 4")]])
    }

    @Test func midHandshakeSwitchBackSendsRPCToRestoreOriginalModel() async throws {
        @MainActor final class SwitchBackTransport {
            var server = FakeACPServer(scenario: .default)
            var modelMutationValues: [String] = []
            var heldFirstModelOutbound: [String]?
            weak var client: ACPClient?

            func write(_ line: String) -> Bool {
                guard case .serverRequest(_, let method, let params)? = ACPRPC.decode(line: line) else {
                    return true
                }
                let outbound = server.handle(line: line)
                if method == "session/set_config_option",
                   params["configId"]?.stringValue == "model",
                   let value = params["value"]?.stringValue {
                    modelMutationValues.append(value)
                    if modelMutationValues.count == 1 {
                        heldFirstModelOutbound = outbound
                        return true
                    }
                }
                Task { @MainActor [weak self] in
                    for out in outbound { self?.client?.receive(line: out) }
                }
                return true
            }

            func releaseFirstModelReply() {
                guard let outbound = heldFirstModelOutbound else { return }
                heldFirstModelOutbound = nil
                for out in outbound { client?.receive(line: out) }
            }
        }

        let transport = SwitchBackTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        // Start requesting "gemini-4-carbon" while server defaults to "gemini-4-neon".
        session.start(
            workingDirectory: "/tmp/switch-back",
            model: AgentModel(id: "gemini-4-carbon", label: "Gemini Carbon")
        )
        try await waitUntil { transport.heldFirstModelOutbound != nil }
        #expect(!session.isReady)
        #expect(transport.modelMutationValues == ["gemini-4-carbon"])

        // While the first model mutation ("gemini-4-carbon") is in flight during handshake, switch back to "gemini-4-neon".
        session.setModel(AgentModel(id: "gemini-4-neon", label: "Gemini Neon"))
        #expect(session.model?.id == "gemini-4-neon")

        // Server confirms "gemini-4-carbon"; handshake must update confirmedModel to "gemini-4-carbon" and send RPC back to "gemini-4-neon".
        transport.releaseFirstModelReply()
        try await waitUntil { session.isReady }

        #expect(transport.modelMutationValues == ["gemini-4-carbon", "gemini-4-neon"])
        #expect(session.model?.id == "gemini-4-neon")
        #expect(transport.server.sessions["sess_fake_1"]?.currentModel == "gemini-4-neon")
    }

    @Test func supersededConfigSuccessUpdatesConfirmedModelForSubsequentFailureRollback() async throws {
        @MainActor final class TwoGenTransport {
            var server = FakeACPServer(scenario: .default)
            var heldModelRequests: [(id: ACPRPC.RequestID, value: String, outbound: [String])] = []
            weak var client: ACPClient?

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, let params)? = ACPRPC.decode(line: line) else {
                    return true
                }
                if method == "session/set_config_option",
                   params["configId"]?.stringValue == "model",
                   let value = params["value"]?.stringValue {
                    let outbound = server.handle(line: line)
                    heldModelRequests.append((id: id, value: value, outbound: outbound))
                    return true
                }
                if method == "session/set_model",
                   let modelID = params["modelId"]?.stringValue,
                   modelID == "invalid-custom" {
                    let errLine = ACPRPC.encodeError(id: id, code: -32602, message: "Invalid model") ?? ""
                    Task { @MainActor [weak self] in
                        self?.client?.receive(line: errLine)
                    }
                    return true
                }
                let outbound = server.handle(line: line)
                Task { @MainActor [weak self] in
                    for out in outbound { self?.client?.receive(line: out) }
                }
                return true
            }

            func deliverModelRequest(at index: Int) {
                for out in heldModelRequests[index].outbound {
                    client?.receive(line: out)
                }
            }
        }

        let transport = TwoGenTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/two-gen")
        try await waitUntil { session.isReady }
        #expect(session.model?.id == "gemini-4-neon")

        // Gen 1 ("gemini-4-carbon") and Gen 2 ("invalid-custom") both launched before Gen 1 replies.
        session.setModel(AgentModel(id: "gemini-4-carbon", label: "Gemini Carbon"))
        session.setModel(AgentModel(id: "invalid-custom", label: "Invalid Custom"))
        try await waitUntil { transport.heldModelRequests.count == 2 }

        // Gen 1 succeeds first: confirmedModel becomes "gemini-4-carbon", optimistic UI remains "invalid-custom".
        transport.deliverModelRequest(at: 0)
        await drainMainActor()
        #expect(session.model?.id == "invalid-custom")

        // Gen 2 fails: must roll back to confirmed "gemini-4-carbon", NOT initial "gemini-4-neon".
        transport.deliverModelRequest(at: 1)
        try await waitUntil { session.model?.id == "gemini-4-carbon" }
        #expect(session.model?.id == "gemini-4-carbon")
    }

    @Test func sessionLoadFailureRestoresSnapshotOnDisconnectAndClearsPartialChunksOnFallback() async throws {
        // 1. Transient disconnect during session/load preserves pre-existing items in AntigravityItemStore.
        do {
            @MainActor final class DisconnectingLoadTransport {
                weak var client: ACPClient?

                func write(_ line: String) -> Bool {
                    guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                        return true
                    }
                    switch method {
                    case "initialize":
                        let resp = ACPRPC.encodeResponse(id: id, result: .object([
                            "protocolVersion": .number(1),
                            "agentCapabilities": .object(["loadSession": .bool(true)])
                        ]))
                        Task { @MainActor [weak self] in
                            if let resp { self?.client?.receive(line: resp) }
                        }
                    case "session/load":
                        let partial = ACPRPC.encodeNotification(method: "session/update", params: .object([
                            "sessionId": .string("sess_existing"),
                            "update": .object([
                                "sessionUpdate": .string("user_message_chunk"),
                                "content": .object(["type": .string("text"), "text": .string("Partial chunk before crash")])
                            ])
                        ]))
                        Task { @MainActor [weak self] in
                            if let partial { self?.client?.receive(line: partial) }
                            self?.client?.simulateExit(status: 1, stderr: "connection reset")
                        }
                    default:
                        break
                    }
                    return true
                }
            }

            let store = AntigravityItemStore()
            let tabID = UUID()
            store.recordUserMessage(tabID: tabID, blocks: [.text("Existing question")])
            store.applySessionUpdate(tabID: tabID, update: .object([
                "sessionUpdate": .string("agent_message_chunk"),
                "content": .object(["type": .string("text"), "text": .string("Existing answer")])
            ]))
            store.finishAssistantTurn(tabID: tabID)

            let transport = DisconnectingLoadTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: tabID,
                taskID: UUID(),
                client: client,
                itemStore: store,
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/reconnect-crash", resumeSessionID: "sess_existing")
            try await waitUntil { session.hasExited }

            let messages = try #require(store.transcript(forTab: tabID)?.messages)
            #expect(messages.count == 2)
            #expect(messages[0].role == .user)
            #expect(messages[0].blocks == [.markdown("Existing question")])
            #expect(messages[1].role == .assistant)
            #expect(messages[1].blocks == [.markdown("Existing answer")])
        }

        // 2. Server error on session/load falling back to session/new clears partial replayed chunks.
        do {
            @MainActor final class PartialErrorLoadTransport {
                weak var client: ACPClient?

                func write(_ line: String) -> Bool {
                    guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                        return true
                    }
                    switch method {
                    case "initialize":
                        let resp = ACPRPC.encodeResponse(id: id, result: .object([
                            "protocolVersion": .number(1),
                            "agentCapabilities": .object(["loadSession": .bool(true)])
                        ]))
                        Task { @MainActor [weak self] in
                            if let resp { self?.client?.receive(line: resp) }
                        }
                    case "session/load":
                        let partial = ACPRPC.encodeNotification(method: "session/update", params: .object([
                            "sessionId": .string("sess_broken"),
                            "update": .object([
                                "sessionUpdate": .string("user_message_chunk"),
                                "content": .object(["type": .string("text"), "text": .string("Leaked partial chunk")])
                            ])
                        ]))
                        let err = ACPRPC.encodeError(id: id, code: -32602, message: "Corrupted session")
                        Task { @MainActor [weak self] in
                            if let partial { self?.client?.receive(line: partial) }
                            if let err { self?.client?.receive(line: err) }
                        }
                    case "session/new":
                        let resp = ACPRPC.encodeResponse(id: id, result: .object([
                            "sessionId": .string("sess_fresh_after_partial"),
                            "configOptions": .array([])
                        ]))
                        Task { @MainActor [weak self] in
                            if let resp { self?.client?.receive(line: resp) }
                        }
                    default:
                        break
                    }
                    return true
                }
            }

            let store = AntigravityItemStore()
            let tabID = UUID()
            store.recordUserMessage(tabID: tabID, blocks: [.text("Old conversation item")])

            let transport = PartialErrorLoadTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: tabID,
                taskID: UUID(),
                client: client,
                itemStore: store,
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/reconnect-fallback", resumeSessionID: "sess_broken")
            try await waitUntil { session.isReady }

            #expect(session.sessionID == "sess_fresh_after_partial")
            #expect(store.transcript(forTab: tabID)?.messages.isEmpty == true)
        }
    }

    @Test func unrecognizedThoughtLevelOptionsPreserveExistingAvailableEfforts() async throws {
        @MainActor final class UnknownEffortTransport {
            weak var client: ACPClient?

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                    return true
                }
                let responseLine: String?
                switch method {
                case "initialize":
                    responseLine = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([:])
                    ]))
                case "session/new":
                    responseLine = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_unknown_effort"),
                        "configOptions": .array([
                            .object([
                                "id": .string("thought_level"),
                                "category": .string("thought_level"),
                                "currentValue": .string("   "),
                                "options": .array([
                                    .object(["value": .string(""), "name": .string("Empty")]),
                                    .object(["value": .string("   "), "name": .string("Blank")])
                                ])
                            ])
                        ])
                    ]))
                default:
                    responseLine = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")
                }
                Task { @MainActor [weak self] in
                    if let responseLine { self?.client?.receive(line: responseLine) }
                }
                return true
            }
        }

        let transport = UnknownEffortTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        let initialEfforts = session.availableEfforts
        #expect(!initialEfforts.isEmpty)

        session.start(workingDirectory: "/tmp/unknown-effort")
        try await waitUntil { session.isReady }

        #expect(session.availableEfforts == initialEfforts)
        #expect(!session.availableEfforts.isEmpty)
    }

    @Test func sessionResumeFallbackAndUnsupportedResumeClearStaleItems() async throws {
        @MainActor final class FallbackTransport {
            let advertiseResume: Bool
            weak var client: ACPClient?

            init(advertiseResume: Bool) { self.advertiseResume = advertiseResume }

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                let response: String?
                switch method {
                case "initialize":
                    let sessionCaps: JSONValue = advertiseResume ? .object(["resume": .object([:])]) : .object([:])
                    response = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([
                            "loadSession": .bool(false),
                            "sessionCapabilities": sessionCaps
                        ])
                    ]))
                case "session/resume":
                    response = ACPRPC.encodeError(id: id, code: -32602, message: "Unknown session")
                case "session/new":
                    response = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_clean_new")
                    ]))
                default:
                    response = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")
                }
                Task { @MainActor [weak self] in
                    if let response { self?.client?.receive(line: response) }
                }
                return true
            }
        }

        for advertiseResume in [true, false] {
            let tabID = UUID()
            let store = AntigravityItemStore()
            store.recordUserMessage(tabID: tabID, blocks: [.text("Stale prior message")])
            #expect(store.transcript(forTab: tabID)?.messages.count == 1)

            let transport = FallbackTransport(advertiseResume: advertiseResume)
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: tabID,
                taskID: UUID(),
                client: client,
                itemStore: store,
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/resume-fallback", resumeSessionID: "sess_stale")
            try await waitUntil { session.isReady }

            #expect(session.sessionID == "sess_clean_new")
            #expect(store.transcript(forTab: tabID)?.messages.isEmpty == true)
        }
    }

    @Test func promptStopReasonErrorPopulatesLastError() async throws {
        @MainActor final class StopErrorTransport {
            let errorDetail: String?
            weak var client: ACPClient?

            init(errorDetail: String?) { self.errorDetail = errorDetail }

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                let response: String?
                switch method {
                case "initialize":
                    response = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([:])
                    ]))
                case "session/new":
                    response = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_stop_err")
                    ]))
                case "session/prompt":
                    var obj: [String: JSONValue] = ["stopReason": .string("error")]
                    if let errorDetail { obj["error"] = .string(errorDetail) }
                    response = ACPRPC.encodeResponse(id: id, result: .object(obj))
                default:
                    response = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")
                }
                Task { @MainActor [weak self] in
                    if let response { self?.client?.receive(line: response) }
                }
                return true
            }
        }

        for (detail, expected) in [("Rate limit exceeded", "Rate limit exceeded"), (nil, "Antigravity stopped with an error.")] {
            let transport = StopErrorTransport(errorDetail: detail)
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/stop-error")
            try await waitUntil { session.isReady }

            session.submit(text: "trigger stop error")
            try await waitUntil { !session.isWorking && session.lastError != nil }

            #expect(session.lastError == expected)
            #expect(StatusEngine.shared.status(forTab: session.tabID) == .error)
        }
    }

    @Test func isLoadingHistoryIsTrueSynchronouslyOnResumeAndClearsOnCompletionErrorAndStop() async throws {
        // 1. Fresh session does not set isLoadingHistory.
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .default))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/history-fresh")
            #expect(!session.isLoadingHistory)
            try await waitUntil { session.isReady }
            #expect(!session.isLoadingHistory)
        }

        // 2. Resumed session sets isLoadingHistory synchronously and clears on completion.
        do {
            let seeded = FakeACPServer.SeededSession(
                id: "sess_history_ok",
                cwd: "/tmp/history-ok",
                model: "gemini-4-neon",
                mode: "default",
                thoughtLevel: "medium",
                history: [.init(userText: "Hi", assistantText: "Hello")]
            )
            let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .default), seededSessions: [seeded])
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/history-ok", resumeSessionID: "sess_history_ok")
            #expect(session.isLoadingHistory)

            try await waitUntil { session.isReady }
            #expect(!session.isLoadingHistory)
        }

        // 3. Handshake error clears isLoadingHistory.
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(
                scenario: .error,
                failingMethods: ["initialize"]
            ))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/history-err", resumeSessionID: "sess_history_err")
            #expect(session.isLoadingHistory)

            try await waitUntil { session.hasExited }
            #expect(!session.isLoadingHistory)
        }

        // 4. stop() clears isLoadingHistory synchronously.
        do {
            let client = ACPClient { _ in true }
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/history-stop", resumeSessionID: "sess_history_stop")
            #expect(session.isLoadingHistory)

            session.stop()
            #expect(!session.isLoadingHistory)
        }
    }

    @Test func subagentsScenarioPopulatesInjectedSubagentStoreAndStopClosesInProgressChildren() async throws {
        func makeIsolatedSubagentStore() -> (AntigravitySubagentStore, UserDefaults, String) {
            let suiteName = "AntigravitySessionSubagentTests-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            let engine = StatusEngine(
                backgroundTasks: BackgroundTaskTracker(),
                drafts: DraftStore(),
                hasLiveProcess: { _ in false }
            )
            let store = AntigravitySubagentStore(
                statusEngine: engine,
                overrides: SubagentStatusOverrides(defaults: defaults),
                completionTracker: SubagentCompletionTracker(linger: .neverInATest),
                pollInterval: .neverInATest
            )
            return (store, defaults, suiteName)
        }

        // 1. .subagents scenario populates both subagent and workflow run and matches itemStore tool calls.
        do {
            let (subagentStore, defaults, suiteName) = makeIsolatedSubagentStore()
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let itemStore = AntigravityItemStore()
            let catalogStore = AntigravityCatalogStore()
            let client = FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .subagents))
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: itemStore,
                catalogStore: catalogStore,
                subagentStore: subagentStore
            )
            defer {
                cleanup(session)
                subagentStore.forget(tabID: session.tabID)
            }

            session.start(workingDirectory: "/tmp/subagents")
            try await waitUntil { session.isReady }

            session.submit(text: "Audit providers and verify")
            try await waitUntil { !session.isWorking && session.contextUsedTokens != nil }

            let subagents = subagentStore.subagents(forTab: session.tabID)
            #expect(subagents.count == 1)
            let subagent = try #require(subagents.first)
            #expect(subagent.id == "fake-subagent-1")
            #expect(subagent.status == .done)
            #expect(subagent.descriptor?.name == "Codebase Researcher")
            #expect(subagent.descriptor?.agentType == "research")
            #expect(subagent.descriptor?.toolUseID == "call_fake_1")

            let workflows = subagentStore.workflowRuns(forTab: session.tabID)
            #expect(workflows.count == 1)
            let workflow = try #require(workflows["call_fake_2"])
            #expect(workflow.name == "Verify integration")
            #expect(workflow.status == .done)
            #expect(workflow.phases.map(\.title) == ["Scan", "Verify"])

            let toolCalls: [ToolCall] = (itemStore.transcript(forTab: session.tabID)?.messages ?? []).compactMap {
                if case .toolCall(let call)? = $0.blocks.first { return call }
                return nil
            }
            let agentCall = try #require(toolCalls.first { $0.name == "Agent" })
            #expect(agentCall.id == subagent.descriptor?.toolUseID)
            let workflowCall = try #require(toolCalls.first { $0.name == WorkflowLaunch.toolName })
            #expect(workflowCall.workflowLaunch?.runID == workflow.id)
        }

        // 2. stop() calls connectionClosed, marking any in-progress child .interrupted.
        do {
            let (subagentStore, defaults, suiteName) = makeIsolatedSubagentStore()
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let client = ACPClient { _ in true }
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore(),
                subagentStore: subagentStore
            )
            defer {
                cleanup(session)
                subagentStore.forget(tabID: session.tabID)
            }

            subagentStore.receiveToolCall(tabID: session.tabID, update: .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call_in_flight"),
                "name": .string("invoke_subagent"),
                "status": .string("in_progress"),
                "rawInput": .object([
                    "Role": .string("In-flight worker"),
                    "TypeName": .string("research"),
                    "Prompt": .string("Keep scanning")
                ])
            ]))
            #expect(subagentStore.subagents(forTab: session.tabID).first?.status == .working)

            session.stop()
            #expect(subagentStore.subagents(forTab: session.tabID).first?.status == .interrupted)
        }
    }

    @Test func questionsFlowHandlesAcceptDeclineCancelAndMalformedSchema() async throws {
        // 1. Accept path with option const + companion _other
        do {
            let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .questions))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/questions-accept")
            try await waitUntil { session.isReady }

            session.submit(text: "Ask me")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .questionAsked)
            let permission = try #require(session.pendingPermissions.first)
            #expect(permission.toolName == "AskUserQuestion")
            guard case .questions(let questions)? = permission.interactive else {
                Issue.record("expected .questions interactive payload")
                return
            }
            #expect(questions.count == 2)

            session.answer(permission, answers: [
                "Which approach should I take?": "Option A",
                "Which checks should run?": "Choice X, Extra lint"
            ])
            #expect(session.pendingPermissions.isEmpty)

            try await waitUntil { !session.isWorking }
            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .awaitingReply)
            let transcript = try #require(store.transcript(forTab: session.tabID))
            #expect(transcript.messages.contains { message in
                if case .markdown(let text)? = message.blocks.first {
                    return text.contains("action: accept")
                        && text.contains(#""q1":"opt_a""#)
                        && text.contains(#""q2":["x"]"#)
                        && text.contains(#""q2_other":"Extra lint""#)
                }
                return false
            })
        }

        // 2. Decline path
        do {
            let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .questions))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/questions-decline")
            try await waitUntil { session.isReady }

            session.submit(text: "Ask me")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            let permission = try #require(session.pendingPermissions.first)
            session.resolve(permission, with: .deny(message: ""))
            try await waitUntil { !session.isWorking }
            let transcript = try #require(store.transcript(forTab: session.tabID))
            #expect(transcript.messages.contains { message in
                if case .markdown(let text)? = message.blocks.first {
                    return text.contains("Elicitation declined (action: decline)")
                }
                return false
            })
        }

        // 3. Cancel on interrupt() and stop()
        do {
            var outboundLines: [String] = []
            let client = ACPClient { line in
                outboundLines.append(line)
                return true
            }
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/questions-cancel")
            try await waitUntil { outboundLines.contains { $0.contains("initialize") } }
            client.receive(line: ACPRPC.encodeResponse(id: .number(1), result: .object([:]))!)
            try await waitUntil { outboundLines.contains { $0.contains("session/new") } }
            client.receive(line: ACPRPC.encodeResponse(id: .number(2), result: .object(["sessionId": .string("sess_q")]))!)
            try await waitUntil { session.isReady }

            session.submit(text: "Start turn")
            client.receive(line: ACPRPC.encodeRequest(
                id: .string("elic_1"),
                method: "elicitation/create",
                params: .object([
                    "mode": .string("form"),
                    "requestedSchema": .object([
                        "type": .string("object"),
                        "properties": .object(["q1": .object(["type": .string("string"), "description": .string("Name?")])])
                    ])
                ])
            )!)
            try await waitUntil { session.pendingPermissions.count == 1 }

            session.interrupt()
            #expect(session.pendingPermissions.isEmpty)
            #expect(outboundLines.contains { line in
                guard case .response(let id, let result)? = ACPRPC.decode(line: line) else { return false }
                return id == .string("elic_1") && result["action"] == .string("cancel")
            })

            // Malformed elicitation/create returns -32602 without stalling.
            client.receive(line: ACPRPC.encodeRequest(
                id: .string("elic_bad"),
                method: "elicitation/create",
                params: .object([
                    "mode": .string("form"),
                    "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])
                ])
            )!)
            try await waitUntil {
                outboundLines.contains { line in
                    guard case .failure(let id, let err)? = ACPRPC.decode(line: line) else { return false }
                    return id == .string("elic_bad") && err.code == -32602
                }
            }
            #expect(session.pendingPermissions.isEmpty)
        }
    }

    @Test func planApprovalFlowTransitionsOutOfPlanModeDeliversFeedbackAndHandlesReject() async throws {
        // 1. Approve exits plan mode back to previous non-plan mode (accept-edits)
        do {
            let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .planApproval))
            defer { cleanup(session) }

            #expect(session.supportsPlanApproval)
            session.start(workingDirectory: "/tmp/plan-approve")
            try await waitUntil { session.isReady }

            session.setPermissionPreset(.antigravityAcceptEdits)
            try await waitUntil { session.permissionMode == .acceptEdits }
            session.setPermissionPreset(.antigravityPlan)
            try await waitUntil { session.permissionMode == .plan }

            session.submit(text: "Propose a plan")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .planApproval)
            let permission = try #require(session.pendingPermissions.first)
            #expect(permission.toolName == "ExitPlanMode")
            #expect(permission.decisions.isEmpty)
            #expect(session.latestPlanMarkdown == "# Plan\n\n1. Step one\n2. Step two")
            if case .plan(let markdown, _)? = permission.interactive {
                #expect(markdown == "# Plan\n\n1. Step one\n2. Step two")
            } else {
                Issue.record("expected .plan interactive payload")
            }

            session.approvePlan(permission)
            try await waitUntil { !session.isWorking && session.permissionMode == .acceptEdits }
            #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .awaitingReply)
            let transcript = try #require(store.transcript(forTab: session.tabID))
            #expect(transcript.messages.contains { message in
                if case .markdown(let text)? = message.blocks.first {
                    return text.contains("Plan approved")
                }
                return false
            })
        }

        // 2. Approve with feedback delivers follow-up user message
        do {
            let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .planApproval))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/plan-feedback")
            try await waitUntil { session.isReady }

            session.setPermissionPreset(.antigravityPlan)
            try await waitUntil { session.permissionMode == .plan }

            session.submit(text: "Propose a plan")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            let permission = try #require(session.pendingPermissions.first)
            session.approvePlan(permission, feedback: "Keep changes minimal")
            try await waitUntil {
                guard let messages = store.transcript(forTab: session.tabID)?.messages else { return false }
                return messages.contains { $0.role == .user && $0.blocks == [.markdown("Keep changes minimal")] }
            }
            #expect(session.permissionMode == .manual)
        }

        // 3. Reject plan sends reject option and queues rejection reason when provided
        do {
            let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .planApproval))
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/plan-reject")
            try await waitUntil { session.isReady }

            session.submit(text: "Propose a plan")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            let permission = try #require(session.pendingPermissions.first)
            session.resolve(permission, with: .deny(message: PlanResolution.denialMessage(reason: "Add tests")))
            try await waitUntil {
                guard let messages = store.transcript(forTab: session.tabID)?.messages else { return false }
                return messages.contains { message in
                    if case .markdown(let text)? = message.blocks.first {
                        return text.contains("Plan rejected")
                    }
                    return false
                } && messages.contains { message in
                    message.role == .user && message.blocks == [.markdown("Revise the proposed plan with this feedback:\n\nAdd tests")]
                }
            }
        }
    }

    @Test func aSessionLaunchedInAutoRunsInAuto() async throws {
        let (session, _) = makeSession()
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/auto", modeID: AgentPermissionPreset.antigravityAuto.id)
        try await waitUntil { session.isReady }

        #expect(session.currentModePreset == .antigravityAuto)
        #expect(session.permissionMode == .auto)
    }

    @Test func anOlderAgyWithoutAutoStaysInItsOwnModeAndReturnsToItAfterAPlan() async throws {
        var knobs = FakeACPKnobs(scenario: .planApproval)
        knobs.omittedModeIDs = [AgentPermissionPreset.antigravityAuto.id]
        @MainActor final class ModeRequestSpy {
            var server: FakeACPServer
            var requestedModeIDs: [String] = []
            weak var client: ACPClient?

            init(knobs: FakeACPKnobs) { server = FakeACPServer(knobs: knobs) }

            func write(_ line: String) -> Bool {
                if case .serverRequest(_, let method, let params)? = ACPRPC.decode(line: line) {
                    if method == "session/set_mode", let modeID = params["modeId"]?.stringValue {
                        requestedModeIDs.append(modeID)
                    }
                    if method == "session/set_config_option", params["configId"]?.stringValue == "mode",
                       let modeID = params["value"]?.stringValue {
                        requestedModeIDs.append(modeID)
                    }
                }
                let outbound = server.handle(line: line)
                Task { @MainActor [weak self] in
                    for out in outbound {
                        self?.client?.receive(line: out)
                    }
                }
                return true
            }
        }

        let spy = ModeRequestSpy(knobs: knobs)
        let client = ACPClient { line in spy.write(line) }
        spy.client = client
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/auto-unadvertised", modeID: AgentPermissionPreset.antigravityAuto.id)
        try await waitUntil { session.isReady }

        #expect(!session.availableModes.map(\.id).contains(AgentPermissionPreset.antigravityAuto.id))
        #expect(session.currentModePreset == .antigravityDefault)
        #expect(session.permissionMode == .manual)

        session.setPermissionPreset(.antigravityPlan)
        try await waitUntil { session.permissionMode == .plan }
        session.submit(text: "Propose a plan")
        try await waitUntil { !session.pendingPermissions.isEmpty }
        session.approvePlan(try #require(session.pendingPermissions.first))

        try await waitUntil { !session.isWorking && session.permissionMode == .manual }
        #expect(session.currentModePreset == .antigravityDefault)
        #expect(spy.requestedModeIDs.contains(AgentPermissionPreset.antigravityPlan.id))
        #expect(!spy.requestedModeIDs.contains(AgentPermissionPreset.antigravityAuto.id))
    }

    @Test(arguments: [AgentPermissionPreset.antigravityAcceptEdits, .antigravityAuto])
    func approvingAPlanReturnsToTheModeAResumedConversationWasIn(_ preset: AgentPermissionPreset) async throws {
        let seeded = FakeACPServer.SeededSession(id: "sess_mode", cwd: "/tmp/resume-mode", mode: preset.id)
        let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .planApproval), seededSessions: [seeded])
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/resume-mode", resumeSessionID: seeded.id, modeID: preset.id)
        try await waitUntil { session.isReady }

        try await approveAPlan(in: session)

        try await waitUntil { !session.isWorking && session.permissionMode != .plan }
        #expect(session.currentModePreset == preset)
    }

    /// Picked from the built-in mode list, before the server's own arrives.
    @Test func autoPickedWhileAnOlderAgyConnectsIsNotTheModeAPlanReturnsTo() async throws {
        var knobs = FakeACPKnobs(scenario: .planApproval)
        knobs.omittedModeIDs = [AgentPermissionPreset.antigravityAuto.id]
        let seeded = FakeACPServer.SeededSession(id: "sess_planning", cwd: "/tmp/resume-plan", mode: "plan")
        let (session, _) = makeSession(knobs: knobs, seededSessions: [seeded])
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/resume-plan", resumeSessionID: seeded.id)
        session.setPermissionPreset(.antigravityAuto)
        try await waitUntil { session.isReady }
        #expect(session.currentModePreset == .antigravityPlan)

        session.submit(text: "Propose a plan")
        try await waitUntil { !session.pendingPermissions.isEmpty }
        session.approvePlan(try #require(session.pendingPermissions.first))

        try await waitUntil { !session.isWorking && session.permissionMode != .plan }
        #expect(session.currentModePreset == .antigravityDefault)
    }

    /// A model override makes the server report its own mode again before the
    /// session is ready.
    @Test(arguments: [AgentPermissionPreset.antigravityAcceptEdits, .antigravityAuto], [nil, "gemini-4-carbon"])
    func planPickedWhileConnectingReturnsToTheLaunchMode(
        _ preset: AgentPermissionPreset,
        modelID: String?
    ) async throws {
        let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .planApproval))
        defer { cleanup(session) }

        session.start(
            workingDirectory: "/tmp/plan-while-connecting",
            model: modelID.map { AgentModel(id: $0, label: $0) },
            modeID: preset.id
        )
        session.setPermissionPreset(.antigravityPlan)

        try await approvePlanOnceReady(in: session)
        #expect(session.currentModePreset == preset)
    }

    @Test func planPickedAfterAutoWhileConnectingReturnsToAuto() async throws {
        let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .planApproval))
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/auto-then-plan")
        session.setPermissionPreset(.antigravityAuto)
        session.setPermissionPreset(.antigravityPlan)

        try await approvePlanOnceReady(in: session)
        #expect(session.currentModePreset == .antigravityAuto)
    }

    @Test func planPickedAfterAutoWhileAnOlderAgyConnectsReturnsToDefault() async throws {
        var knobs = FakeACPKnobs(scenario: .planApproval)
        knobs.omittedModeIDs = [AgentPermissionPreset.antigravityAuto.id]
        let seeded = FakeACPServer.SeededSession(id: "sess_planned", cwd: "/tmp/resume-planned", mode: "plan")
        let (session, _) = makeSession(knobs: knobs, seededSessions: [seeded])
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/resume-planned", resumeSessionID: seeded.id)
        session.setPermissionPreset(.antigravityAuto)
        session.setPermissionPreset(.antigravityPlan)

        try await approvePlanOnceReady(in: session)
        #expect(session.currentModePreset == .antigravityDefault)
    }

    private func approvePlanOnceReady(in session: AntigravitySession) async throws {
        try await waitUntil { session.isReady }
        #expect(session.currentModePreset == .antigravityPlan)
        session.submit(text: "Propose a plan")
        try await waitUntil { !session.pendingPermissions.isEmpty }
        session.approvePlan(try #require(session.pendingPermissions.first))
        try await waitUntil { !session.isWorking && session.permissionMode != .plan }
    }

    private func approveAPlan(in session: AntigravitySession) async throws {
        session.setPermissionPreset(.antigravityPlan)
        try await waitUntil { session.permissionMode == .plan }
        session.submit(text: "Propose a plan")
        try await waitUntil { !session.pendingPermissions.isEmpty }
        session.approvePlan(try #require(session.pendingPermissions.first))
    }

    @Test func pendingPermissionsRankPlanAboveQuestionAbovePermission() async throws {
        let client = ACPClient { _ in true }
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        client.receive(line: ACPRPC.encodeRequest(
            id: .string("perm_1"),
            method: "session/request_permission",
            params: .object([
                "toolCall": .object(["toolCallId": .string("c1"), "title": .string("echo hi"), "kind": .string("execute")]),
                "options": .array([.object(["optionId": .string("allow_once"), "name": .string("Allow"), "kind": .string("allow_once")])])
            ])
        )!)
        #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .permissionNeeded)

        client.receive(line: ACPRPC.encodeRequest(
            id: .string("elic_1"),
            method: "elicitation/create",
            params: .object([
                "mode": .string("form"),
                "requestedSchema": .object([
                    "type": .string("object"),
                    "properties": .object(["q1": .object(["type": .string("string"), "description": .string("Which?")])])
                ])
            ])
        )!)
        #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .questionAsked)

        client.receive(line: ACPRPC.encodeRequest(
            id: .string("plan_1"),
            method: "session/request_permission",
            params: .object([
                "toolCall": .object([
                    "toolCallId": .string("c2"),
                    "name": .string("ExitPlanMode"),
                    "rawInput": .object(["plan": .string("# My plan")])
                ]),
                "options": .array([.object(["optionId": .string("allow_once"), "name": .string("Approve"), "kind": .string("allow_once")])])
            ])
        )!)
        #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .planApproval)
    }

    @Test func sessionIDMismatchReturnsInvalidParamsForElicitationAndPermission() async throws {
        var outboundLines: [String] = []
        let client = ACPClient { line in
            outboundLines.append(line)
            return true
        }
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/session-mismatch")
        try await waitUntil { outboundLines.contains { $0.contains("initialize") } }
        client.receive(line: ACPRPC.encodeResponse(id: .number(1), result: .object([:]))!)
        try await waitUntil { outboundLines.contains { $0.contains("session/new") } }
        client.receive(line: ACPRPC.encodeResponse(id: .number(2), result: .object(["sessionId": .string("sess_active")]))!)
        try await waitUntil { session.isReady }

        client.receive(line: ACPRPC.encodeRequest(
            id: .string("elic_wrong"),
            method: "elicitation/create",
            params: .object([
                "sessionId": .string("sess_other"),
                "mode": .string("form"),
                "requestedSchema": .object([
                    "type": .string("object"),
                    "properties": .object(["q1": .object(["type": .string("string"), "description": .string("Name?")])])
                ])
            ])
        )!)
        client.receive(line: ACPRPC.encodeRequest(
            id: .string("perm_wrong"),
            method: "session/request_permission",
            params: .object([
                "sessionId": .string("sess_other"),
                "toolCall": .object(["toolCallId": .string("c1"), "title": .string("echo hi"), "kind": .string("execute")]),
                "options": .array([.object(["optionId": .string("allow_once"), "name": .string("Allow"), "kind": .string("allow_once")])])
            ])
        )!)

        try await waitUntil {
            let hasElicError = outboundLines.contains { line in
                guard case .failure(let id, let err)? = ACPRPC.decode(line: line) else { return false }
                return id == .string("elic_wrong") && err.code == -32602 && err.message == "Unknown session"
            }
            let hasPermError = outboundLines.contains { line in
                guard case .failure(let id, let err)? = ACPRPC.decode(line: line) else { return false }
                return id == .string("perm_wrong") && err.code == -32602 && err.message == "Unknown session"
            }
            return hasElicError && hasPermError
        }
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func stopCancelsActiveElicitationAndClearsLatestPlanMetadata() async throws {
        var outboundLines: [String] = []
        let client = ACPClient { line in
            outboundLines.append(line)
            return true
        }
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/stop-clears")
        try await waitUntil { outboundLines.contains { $0.contains("initialize") } }
        client.receive(line: ACPRPC.encodeResponse(id: .number(1), result: .object([:]))!)
        try await waitUntil { outboundLines.contains { $0.contains("session/new") } }
        client.receive(line: ACPRPC.encodeResponse(id: .number(2), result: .object(["sessionId": .string("sess_stop")]))!)
        try await waitUntil { session.isReady }

        client.receive(line: ACPRPC.encodeRequest(
            id: .string("plan_stop"),
            method: "session/request_permission",
            params: .object([
                "sessionId": .string("sess_stop"),
                "toolCall": .object([
                    "toolCallId": .string("c_plan"),
                    "name": .string("ExitPlanMode"),
                    "rawInput": .object([
                        "plan": .string("# Draft plan"),
                        "planFilePath": .string("/tmp/draft-plan.md")
                    ])
                ]),
                "options": .array([.object(["optionId": .string("allow_once"), "name": .string("Approve"), "kind": .string("allow_once")])])
            ])
        )!)
        client.receive(line: ACPRPC.encodeRequest(
            id: .string("elic_stop"),
            method: "elicitation/create",
            params: .object([
                "sessionId": .string("sess_stop"),
                "mode": .string("form"),
                "requestedSchema": .object([
                    "type": .string("object"),
                    "properties": .object(["q1": .object(["type": .string("string"), "description": .string("Confirm?")])])
                ])
            ])
        )!)
        try await waitUntil { session.pendingPermissions.count == 2 }
        #expect(session.latestPlanMarkdown == "# Draft plan")
        #expect(session.latestPlanFilePath == "/tmp/draft-plan.md")

        session.stop()
        #expect(session.pendingPermissions.isEmpty)
        #expect(session.latestPlanMarkdown == nil)
        #expect(session.latestPlanFilePath == nil)
        #expect(outboundLines.contains { line in
            guard case .response(let id, let result)? = ACPRPC.decode(line: line) else { return false }
            return id == .string("elic_stop") && result["action"] == .string("cancel")
        })
    }

    @Test func duplicateApprovePlanIsNoOpAndFileOnlyPlanLeavesMarkdownNil() async throws {
        var outboundLines: [String] = []
        var promptTexts: [String] = []
        var modeMutations = 0
        var planApprovalReplies = 0
        let client = ACPClient { line in
            outboundLines.append(line)
            if case .serverRequest(_, let method, let params)? = ACPRPC.decode(line: line) {
                if method == "session/set_config_option", params["configId"]?.stringValue == "mode" {
                    modeMutations += 1
                } else if method == "session/set_mode" {
                    modeMutations += 1
                } else if method == "session/prompt",
                          let text = params["prompt"]?.arrayValue?.first?["text"]?.stringValue {
                    promptTexts.append(text)
                }
            } else if case .response(let id, _)? = ACPRPC.decode(line: line), id == .string("plan_dup") {
                planApprovalReplies += 1
            }
            return true
        }
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/plan-dup")
        try await waitUntil { outboundLines.contains { $0.contains("initialize") } }
        client.receive(line: ACPRPC.encodeResponse(id: .number(1), result: .object([:]))!)
        try await waitUntil { outboundLines.contains { $0.contains("session/new") } }
        client.receive(line: ACPRPC.encodeResponse(id: .number(2), result: .object([
            "sessionId": .string("sess_dup"),
            "configOptions": .array([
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
        ]))!)
        try await waitUntil { session.isReady }
        #expect(session.permissionMode == .plan)

        // File-only plan leaves latestPlanMarkdown == nil and sets latestPlanFilePath.
        client.receive(line: ACPRPC.encodeRequest(
            id: .string("plan_dup"),
            method: "session/request_permission",
            params: .object([
                "sessionId": .string("sess_dup"),
                "toolCall": .object([
                    "toolCallId": .string("c_file_plan"),
                    "name": .string("ExitPlanMode"),
                    "rawInput": .object([
                        "planFilePath": .string("/tmp/file-only-plan.md")
                    ])
                ]),
                "options": .array([.object(["optionId": .string("allow_once"), "name": .string("Approve"), "kind": .string("allow_once")])])
            ])
        )!)
        try await waitUntil { session.pendingPermissions.count == 1 }
        let permission = try #require(session.pendingPermissions.first)
        #expect(session.latestPlanMarkdown == nil)
        #expect(session.latestPlanFilePath == "/tmp/file-only-plan.md")
        #expect(permission.interactive == .plan(markdown: "file-only-plan.md", filePath: "/tmp/file-only-plan.md"))

        // Approve twice: only the first call responds, switches mode, and submits feedback.
        session.approvePlan(permission, feedback: "Proceed now")
        session.approvePlan(permission, feedback: "Proceed now")
        try await waitUntil { modeMutations == 1 && promptTexts.count == 1 }
        await drainMainActor()

        #expect(planApprovalReplies == 1)
        #expect(modeMutations == 1)
        #expect(promptTexts == ["Proceed now"])
    }

    @Test func planRejectionFeedbackFlushesWhenTurnFinishesCancelled() async throws {
        @MainActor final class RejectCancelTransport {
            var promptCount = 0
            var receivedPrompts: [String] = []
            var firstPromptID: ACPRPC.RequestID?
            weak var client: ACPClient?

            func write(_ line: String) -> Bool {
                switch ACPRPC.decode(line: line) {
                case .serverRequest(let id, let method, let params)?:
                    switch method {
                    case "initialize":
                        let reply = ACPRPC.encodeResponse(id: id, result: .object([:]))!
                        Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    case "session/new":
                        let reply = ACPRPC.encodeResponse(id: id, result: .object(["sessionId": .string("sess_rej")]))!
                        Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    case "session/prompt":
                        promptCount += 1
                        if let text = params["prompt"]?.arrayValue?.first?["text"]?.stringValue {
                            receivedPrompts.append(text)
                        }
                        if promptCount == 1 {
                            firstPromptID = id
                            let perm = ACPRPC.encodeRequest(
                                id: .string("plan_rej"),
                                method: "session/request_permission",
                                params: .object([
                                    "sessionId": .string("sess_rej"),
                                    "toolCall": .object([
                                        "toolCallId": .string("c_rej"),
                                        "name": .string("ExitPlanMode"),
                                        "rawInput": .object(["plan": .string("# Original plan")])
                                    ]),
                                    "options": .array([
                                        .object(["optionId": .string("allow_once"), "name": .string("Approve"), "kind": .string("allow_once")]),
                                        .object(["optionId": .string("reject_once"), "name": .string("Reject"), "kind": .string("reject_once")])
                                    ])
                                ])
                            )!
                            Task { @MainActor [weak self] in self?.client?.receive(line: perm) }
                        } else {
                            let done = ACPRPC.encodeResponse(id: id, result: .object(["stopReason": .string("end_turn")]))!
                            Task { @MainActor [weak self] in self?.client?.receive(line: done) }
                        }
                    default:
                        break
                    }
                case .response(let id, _)? where id == .string("plan_rej"):
                    if let firstPromptID {
                        let cancelled = ACPRPC.encodeResponse(id: firstPromptID, result: .object(["stopReason": .string("cancelled")]))!
                        Task { @MainActor [weak self] in self?.client?.receive(line: cancelled) }
                    }
                default:
                    break
                }
                return true
            }
        }

        let transport = RejectCancelTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/plan-reject-cancel")
        try await waitUntil { session.isReady }

        session.submit(text: "Propose a plan")
        try await waitUntil { session.pendingPermissions.count == 1 }

        let permission = try #require(session.pendingPermissions.first)
        session.resolve(permission, with: .deny(message: PlanResolution.denialMessage(reason: "Use smaller steps")))
        try await waitUntil { transport.receivedPrompts.count == 2 && !session.isWorking }

        #expect(transport.receivedPrompts[1] == "Revise the proposed plan with this feedback:\n\nUse smaller steps")
    }

    @Test func supportsSendNowIsDisabledForAntigravityAndEnabledForOtherProviders() {
        #expect(!AgentProviderKind.antigravity.supportsSendNow)
        #expect(AgentProviderKind.claudeCode.supportsSendNow)
        #expect(AgentProviderKind.codex.supportsSendNow)

        let (antigravitySession, _) = makeSession()
        defer { cleanup(antigravitySession) }
        #expect(!antigravitySession.supportsSendNow)

        let headlessSession = HeadlessSession(
            tabID: UUID(),
            taskID: UUID(),
            statusEngine: StatusEngine(backgroundTasks: BackgroundTaskTracker())
        )
        #expect(headlessSession.supportsSendNow)

        let codexSession = CodexSession(
            tabID: UUID(),
            taskID: UUID(),
            client: CodexAppServerClient { _ in true }
        )
        #expect(codexSession.supportsSendNow)
    }

    @Test func composerSendNowGatingDisablesCommandForAntigravity() {
        #expect(!ChatComposer.supportsSendNow(provider: .antigravity, sessionSupportsSendNow: nil))
        #expect(!ChatComposer.supportsSendNow(provider: .antigravity, sessionSupportsSendNow: false))
        #expect(!ChatComposer.supportsSendNow(provider: .antigravity, sessionSupportsSendNow: true))
        #expect(!ChatComposer.supportsSendNow(provider: .claudeCode, sessionSupportsSendNow: false))
        #expect(ChatComposer.supportsSendNow(provider: .claudeCode, sessionSupportsSendNow: nil))
        #expect(ChatComposer.supportsSendNow(provider: .claudeCode, sessionSupportsSendNow: true))
        #expect(ChatComposer.supportsSendNow(provider: .codex, sessionSupportsSendNow: nil))
        #expect(ChatComposer.supportsSendNow(provider: .codex, sessionSupportsSendNow: true))

        #expect(!ChatComposer.canRunSendNowCommand(
            isVisible: true,
            isFocused: true,
            transport: .headless,
            provider: .antigravity,
            sessionSupportsSendNow: false,
            canSend: true,
            hasQueuedMessages: true
        ))
        #expect(!ChatComposer.canRunSendNowCommand(
            isVisible: true,
            isFocused: true,
            transport: .headless,
            provider: .antigravity,
            sessionSupportsSendNow: nil,
            canSend: true,
            hasQueuedMessages: false
        ))
        #expect(!ChatComposer.canRunSendNowCommand(
            isVisible: true,
            isFocused: true,
            transport: .headless,
            provider: .claudeCode,
            sessionSupportsSendNow: false,
            canSend: true,
            hasQueuedMessages: true
        ))
        #expect(ChatComposer.canRunSendNowCommand(
            isVisible: true,
            isFocused: true,
            transport: .headless,
            provider: .claudeCode,
            sessionSupportsSendNow: true,
            canSend: true,
            hasQueuedMessages: false
        ))
        #expect(ChatComposer.canRunSendNowCommand(
            isVisible: true,
            isFocused: true,
            transport: .headless,
            provider: .codex,
            sessionSupportsSendNow: true,
            canSend: false,
            hasQueuedMessages: true
        ))
        #expect(!ChatComposer.canRunSendNowCommand(
            isVisible: true,
            isFocused: true,
            transport: .headless,
            provider: .claudeCode,
            sessionSupportsSendNow: true,
            canSend: false,
            hasQueuedMessages: false
        ))
        #expect(!ChatComposer.canRunSendNowCommand(
            isVisible: false,
            isFocused: true,
            transport: .headless,
            provider: .claudeCode,
            sessionSupportsSendNow: true,
            canSend: true,
            hasQueuedMessages: true
        ))
        #expect(!ChatComposer.canRunSendNowCommand(
            isVisible: true,
            isFocused: false,
            transport: .headless,
            provider: .claudeCode,
            sessionSupportsSendNow: true,
            canSend: true,
            hasQueuedMessages: true
        ))
        #expect(!ChatComposer.canRunSendNowCommand(
            isVisible: true,
            isFocused: true,
            transport: .terminal,
            provider: .claudeCode,
            sessionSupportsSendNow: true,
            canSend: true,
            hasQueuedMessages: true
        ))
    }

    @Test func resumeDiscoversPlanFileFromBrainDirectoryFallback() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("plume-brain-\(UUID().uuidString)", isDirectory: true)
        let tempBrainDir = tempRoot.appendingPathComponent("brain", isDirectory: true)
        let sessionDir = tempBrainDir.appendingPathComponent("sess_brain_resume", isDirectory: true)
        let scratchDir = sessionDir.appendingPathComponent("scratch", isDirectory: true)
        let systemDir = sessionDir.appendingPathComponent(".system_generated", isDirectory: true)
        try fm.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: systemDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // Ignored entries: walkthrough.md, hidden file, non-.md file, scratch/plan.md, .system_generated/plan.md.
        try "# Walkthrough".write(to: sessionDir.appendingPathComponent("walkthrough.md"), atomically: true, encoding: .utf8)
        try "# Hidden".write(to: sessionDir.appendingPathComponent(".hidden_plan.md"), atomically: true, encoding: .utf8)
        try "not markdown".write(to: sessionDir.appendingPathComponent("plan.txt"), atomically: true, encoding: .utf8)
        try "# Scratch".write(to: scratchDir.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
        try "# System".write(to: systemDir.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)

        // Two candidate .md files: a newer non-"plan" file, an older *plan*.md, and a newer *plan*.md.
        let notesURL = sessionDir.appendingPathComponent("design_notes.md")
        let olderPlanURL = sessionDir.appendingPathComponent("old_plan.md")
        let newerPlanURL = sessionDir.appendingPathComponent("implementation_plan.md")
        try "# Notes".write(to: notesURL, atomically: true, encoding: .utf8)
        try "# Old Plan".write(to: olderPlanURL, atomically: true, encoding: .utf8)
        try "# New Plan".write(to: newerPlanURL, atomically: true, encoding: .utf8)

        let now = Date()
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-100)], ofItemAtPath: olderPlanURL.path)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: newerPlanURL.path)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: notesURL.path)

        let seeded = FakeACPServer.SeededSession(
            id: "sess_brain_resume",
            cwd: "/tmp/brain-resume",
            history: [.init(userText: "Make a plan", assistantText: "Wrote the plan.")]
        )
        let store = AntigravityItemStore()
        let client = FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default), seededSessions: [seeded])
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: store,
            catalogStore: AntigravityCatalogStore(),
            brainBaseDirectory: tempBrainDir
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/brain-resume", resumeSessionID: "sess_brain_resume")
        try await waitUntil { session.isReady && session.latestPlanFilePath != nil }

        let expectedPath = newerPlanURL.resolvingSymlinksInPath().path
        #expect(session.latestPlanFilePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == expectedPath)
        #expect(store.transcript(forTab: session.tabID)?.planFilePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == expectedPath)
    }

    @Test func brainDirectoryFallbackDoesNotOverwriteToolDetectedPlanFile() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("plume-brain-no-overwrite-\(UUID().uuidString)", isDirectory: true)
        let tempBrainDir = tempRoot.appendingPathComponent("brain", isDirectory: true)
        let sessionDir = tempBrainDir.appendingPathComponent("sess_tool_wins", isDirectory: true)
        try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let fallbackPlanURL = sessionDir.appendingPathComponent("fallback_plan.md")
        let toolPlanURL = sessionDir.appendingPathComponent("tool_plan.md")
        try "# Fallback".write(to: fallbackPlanURL, atomically: true, encoding: .utf8)
        try "# Tool Plan".write(to: toolPlanURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: fallbackPlanURL.path)

        @MainActor final class ReplayToolPlanTransport {
            let toolPlanPath: String
            weak var client: ACPClient?

            init(toolPlanPath: String) {
                self.toolPlanPath = toolPlanPath
            }

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                    return true
                }
                switch method {
                case "initialize":
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object(["loadSession": .bool(true)])
                    ]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                case "session/load":
                    let toolUpdate = ACPRPC.encodeNotification(method: "session/update", params: .object([
                        "sessionId": .string("sess_tool_wins"),
                        "update": .object([
                            "sessionUpdate": .string("tool_call"),
                            "toolCallId": .string("call_replayed_plan"),
                            "name": .string("write_file"),
                            "status": .string("completed"),
                            "rawInput": .object([
                                "Path": .string(toolPlanPath),
                                "ArtifactMetadata": .object(["RequestFeedback": .bool(true), "UserFacing": .bool(true)])
                            ])
                        ])
                    ]))!
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_tool_wins")
                    ]))!
                    Task { @MainActor [weak self] in
                        self?.client?.receive(line: toolUpdate)
                        self?.client?.receive(line: reply)
                    }
                default:
                    let err = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")!
                    Task { @MainActor [weak self] in self?.client?.receive(line: err) }
                }
                return true
            }
        }

        let transport = ReplayToolPlanTransport(toolPlanPath: toolPlanURL.path)
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let store = AntigravityItemStore()
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: store,
            catalogStore: AntigravityCatalogStore(),
            brainBaseDirectory: tempBrainDir
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/tool-wins", resumeSessionID: "sess_tool_wins")
        try await waitUntil { session.isReady }
        await session.waitForBrainPlanDiscovery()

        #expect(session.latestPlanFilePath == toolPlanURL.path)
        #expect(store.transcript(forTab: session.tabID)?.planFilePath == toolPlanURL.path)
    }

    @Test func launchModeResolutionUsesTabOverrideThenAppDefaultAndPreservesResumeMode() {
        #expect(AgentLauncher.resolvedAntigravityModeID(
            tabModeRaw: "accept-edits",
            resumeSessionID: nil,
            appDefault: .antigravityPlan
        ) == "accept-edits")

        #expect(AgentLauncher.resolvedAntigravityModeID(
            tabModeRaw: nil,
            resumeSessionID: nil,
            appDefault: .antigravityPlan
        ) == "plan")

        #expect(AgentLauncher.resolvedAntigravityModeID(
            tabModeRaw: "",
            resumeSessionID: nil,
            appDefault: .antigravityPlan
        ) == "plan")

        #expect(AgentLauncher.resolvedAntigravityModeID(
            tabModeRaw: nil,
            resumeSessionID: "sess_existing",
            appDefault: .antigravityPlan
        ) == nil)

        #expect(AgentLauncher.resolvedAntigravityModeID(
            tabModeRaw: nil,
            resumeSessionID: "sess_unused",
            isUnusedSession: true,
            appDefault: .antigravityPlan
        ) == "plan")

        #expect(AgentLauncher.resolvedAntigravityModeID(
            tabModeRaw: "accept-edits",
            resumeSessionID: "sess_existing",
            appDefault: .antigravityPlan
        ) == "accept-edits")

        #expect(AgentLauncher.resolvedAntigravityModeID(
            tabModeRaw: nil,
            resumeSessionID: nil,
            isChildSession: true,
            appDefault: .antigravityPlan
        ) == "default")
    }

    @Test func freshSessionWithPlanModeSwitchesToPlanAndDefaultModeIsNoOp() async throws {
        @MainActor final class ModeSpyTransport {
            var server = FakeACPServer(scenario: .default)
            var modeMutations: [String] = []
            weak var client: ACPClient?

            func write(_ line: String) -> Bool {
                if case .serverRequest(_, let method, let params)? = ACPRPC.decode(line: line) {
                    if method == "session/set_config_option",
                       params["configId"]?.stringValue == "mode",
                       let value = params["value"]?.stringValue {
                        modeMutations.append(value)
                    } else if method == "session/set_mode",
                              let value = params["modeId"]?.stringValue {
                        modeMutations.append(value)
                    }
                    let outbound = server.handle(line: line)
                    Task { @MainActor [weak self] in
                        for out in outbound { self?.client?.receive(line: out) }
                    }
                }
                return true
            }
        }

        // Launching fresh with modeID: "plan" switches the ACP session to plan during handshake.
        do {
            let spy = ModeSpyTransport()
            let client = ACPClient { spy.write($0) }
            spy.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/antigravity-plan-start", modeID: "plan")
            try await waitUntil { session.isReady }

            #expect(session.currentModePreset?.id == "plan")
            #expect(session.permissionMode == .plan)
            #expect(spy.modeMutations == ["plan"])
        }

        // Launching fresh with modeID: "default" is a no-op when the server already starts in "default".
        do {
            let spy = ModeSpyTransport()
            let client = ACPClient { spy.write($0) }
            spy.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/antigravity-default-start", modeID: "default")
            try await waitUntil { session.isReady }

            #expect(session.currentModePreset?.id == "default")
            #expect(session.permissionMode == .manual)
            #expect(spy.modeMutations.isEmpty)
        }
    }

    @Test func promptResponseCumulativeUsageDoesNotOverwriteUsageUpdateContextFill() async throws {
        @MainActor final class MultiToolUsageTransport {
            struct TurnScript {
                let used: Int
                let size: Int
                let usageUpdateCostUSD: Double?
                let promptInputTokens: Int
                let promptOutputTokens: Int
                let promptTotalTokens: Int
                let promptCostUSD: Double
            }

            let scripts: [TurnScript]
            var turnIndex = 0
            weak var client: ACPClient?

            init(scripts: [TurnScript]) {
                self.scripts = scripts
            }

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                    return true
                }
                switch method {
                case "initialize":
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([:]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                case "session/new":
                    let reply = ACPRPC.encodeResponse(id: id, result: .object(["sessionId": .string("sess_usage")]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                case "session/prompt":
                    let script = scripts[turnIndex]
                    turnIndex += 1
                    var update: [String: JSONValue] = [
                        "sessionUpdate": .string("usage_update"),
                        "used": .number(Double(script.used)),
                        "size": .number(Double(script.size))
                    ]
                    if let updateCost = script.usageUpdateCostUSD {
                        update["cost"] = .object([
                            "amount": .number(updateCost),
                            "currency": .string("USD")
                        ])
                    }
                    let usageNotif = ACPRPC.encodeNotification(
                        method: "session/update",
                        params: .object([
                            "sessionId": .string("sess_usage"),
                            "update": .object(update)
                        ])
                    )!
                    let promptReply = ACPRPC.encodeResponse(id: id, result: .object([
                        "stopReason": .string("end_turn"),
                        "usage": .object([
                            "inputTokens": .number(Double(script.promptInputTokens)),
                            "outputTokens": .number(Double(script.promptOutputTokens)),
                            "totalTokens": .number(Double(script.promptTotalTokens))
                        ]),
                        "cost": .object([
                            "amount": .number(script.promptCostUSD),
                            "currency": .string("USD")
                        ])
                    ]))!
                    Task { @MainActor [weak self] in
                        self?.client?.receive(line: usageNotif)
                        self?.client?.receive(line: promptReply)
                    }
                default:
                    break
                }
                return true
            }
        }

        let transport = MultiToolUsageTransport(scripts: [
            // Turn 1: 6-tool turn where cumulative turn tokens far exceed context window fill.
            .init(
                used: 48_000,
                size: 1_000_000,
                usageUpdateCostUSD: 0.04,
                promptInputTokens: 290_000,
                promptOutputTokens: 12_000,
                promptTotalTokens: 302_000,
                promptCostUSD: 0.11
            ),
            // Turn 2: context grows smoothly; prompt response cumulative sum is much larger.
            .init(
                used: 72_500,
                size: 1_000_000,
                usageUpdateCostUSD: nil,
                promptInputTokens: 430_000,
                promptOutputTokens: 9_000,
                promptTotalTokens: 439_000,
                promptCostUSD: 0.23
            ),
            // Turn 3: compaction drops context fill; prompt response cumulative sum must not spike it back up.
            .init(
                used: 19_200,
                size: 1_000_000,
                usageUpdateCostUSD: nil,
                promptInputTokens: 155_000,
                promptOutputTokens: 4_000,
                promptTotalTokens: 159_000,
                promptCostUSD: 0.29
            )
        ])
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/usage-no-jump")
        try await waitUntil { session.isReady }

        // Turn 1
        session.submit(text: "Run multi-tool investigation")
        try await waitUntil { transport.turnIndex == 1 && !session.isWorking }
        #expect(session.contextUsedTokens == 48_000)
        #expect(session.contextWindow == 1_000_000)
        #expect(session.sessionCostUSD == 0.11)

        // Turn 2
        session.submit(text: "Continue editing files")
        try await waitUntil { transport.turnIndex == 2 && !session.isWorking }
        #expect(session.contextUsedTokens == 72_500)
        #expect(session.contextWindow == 1_000_000)
        #expect(session.sessionCostUSD == 0.23)

        // Turn 3 (compaction)
        session.submit(text: "Compact and summarize")
        try await waitUntil { transport.turnIndex == 3 && !session.isWorking }
        #expect(session.contextUsedTokens == 19_200)
        #expect(session.contextWindow == 1_000_000)
        #expect(session.sessionCostUSD == 0.29)
    }

    @Test func promptResponseAndTotalTokensOnlyUsageUpdateNeverPopulateContextUsedTokens() async throws {
        var outboundLines: [String] = []
        var promptIDs: [ACPRPC.RequestID] = []
        let client = ACPClient { line in
            outboundLines.append(line)
            if case .serverRequest(let id, "session/prompt", _)? = ACPRPC.decode(line: line) {
                promptIDs.append(id)
            }
            return true
        }
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/usage-no-fallback")
        try await waitUntil { outboundLines.contains { $0.contains("initialize") } }
        client.receive(line: ACPRPC.encodeResponse(id: .number(1), result: .object([:]))!)
        try await waitUntil { outboundLines.contains { $0.contains("session/new") } }
        client.receive(line: ACPRPC.encodeResponse(id: .number(2), result: .object(["sessionId": .string("sess_nofb")]))!)
        try await waitUntil { session.isReady }

        // Turn 1: no usage_update at all; prompt response has cumulative usage + cost.
        session.submit(text: "First turn without usage_update")
        try await waitUntil { promptIDs.count == 1 }
        client.receive(line: ACPRPC.encodeResponse(id: promptIDs[0], result: .object([
            "stopReason": .string("end_turn"),
            "usage": .object([
                "inputTokens": .number(180_000),
                "outputTokens": .number(6_000),
                "totalTokens": .number(186_000)
            ]),
            "cost": .object([
                "amount": .number(0.09),
                "currency": .string("USD")
            ])
        ]))!)
        try await waitUntil { !session.isWorking }
        #expect(session.contextUsedTokens == nil)
        #expect(session.sessionCostUSD == 0.09)

        // A usage_update carrying only totalTokens (no used/contextUsedTokens) does not populate contextUsedTokens.
        client.receive(line: ACPRPC.encodeNotification(
            method: "session/update",
            params: .object([
                "sessionId": .string("sess_nofb"),
                "update": .object([
                    "sessionUpdate": .string("usage_update"),
                    "totalTokens": .number(250_000),
                    "size": .number(1_000_000)
                ])
            ])
        )!)
        #expect(session.contextUsedTokens == nil)
        #expect(session.contextWindow == 1_000_000)

        // Explicit `used` populates contextUsedTokens, and a later totalTokens-only update leaves it untouched.
        client.receive(line: ACPRPC.encodeNotification(
            method: "session/update",
            params: .object([
                "sessionId": .string("sess_nofb"),
                "update": .object([
                    "sessionUpdate": .string("usage_update"),
                    "used": .number(31_000),
                    "size": .number(1_000_000)
                ])
            ])
        )!)
        #expect(session.contextUsedTokens == 31_000)

        client.receive(line: ACPRPC.encodeNotification(
            method: "session/update",
            params: .object([
                "sessionId": .string("sess_nofb"),
                "update": .object([
                    "sessionUpdate": .string("usage_update"),
                    "totalTokens": .number(400_000)
                ])
            ])
        )!)
        #expect(session.contextUsedTokens == 31_000)
    }

    @Test func parsesACPPlanEntriesIntoTurnProgress() {
        let progress = CodexTurnProgress(acpEntries: [
            .object(["content": .string("  Read files  "), "status": .string("done")]),
            .object(["content": .string("Inspect diffs"), "status": .string("completed")]),
            .object(["content": .string("Skip optional lint"), "status": .string("skipped")]),
            .object(["content": .string("Run old check"), "status": .string("failed")]),
            .object(["content": .string("Implement fix"), "status": .string("in_progress")]),
            .object(["content": .string("Run tests"), "status": .string("pending")]),
            .object(["content": .string("Implicit pending")]),
            .object(["content": .string("Null status pending"), "status": .null]),
            .object(["content": .string("Camel inProgress"), "status": .string("inProgress")]),
            .object(["content": .string("   "), "status": .string("pending")]),
            .object(["content": .string("Unknown status"), "status": .string("mystery")]),
            .object(["content": .string("Non-string status"), "status": .number(42)])
        ])

        #expect(progress.steps == [
            .init(text: "Read files", status: .completed),
            .init(text: "Inspect diffs", status: .completed),
            .init(text: "Skip optional lint", status: .skipped),
            .init(text: "Run old check", status: .failed),
            .init(text: "Implement fix", status: .inProgress),
            .init(text: "Run tests", status: .pending),
            .init(text: "Implicit pending", status: .pending),
            .init(text: "Null status pending", status: .pending),
            .init(text: "Camel inProgress", status: .inProgress)
        ])
        #expect(progress.count == "2/9")
        #expect(progress.sidebarStep == .init(text: "Implement fix", status: .inProgress))
        #expect(CodexTurnProgress.Status.skipped.label == "Skipped")
        #expect(CodexTurnProgress.Status.failed.label == "Failed")

        // When no in-progress or pending step remains, sidebarStep is nil even with skipped/failed entries.
        let finished = CodexTurnProgress(acpEntries: [
            .object(["content": .string("Step 1"), "status": .string("completed")]),
            .object(["content": .string("Step 2"), "status": .string("skipped")]),
            .object(["content": .string("Step 3"), "status": .string("failed")])
        ])
        #expect(finished.count == "1/3")
        #expect(finished.sidebarStep == nil)

        // Codex wire initializer stays strict to Codex's three statuses.
        let codexOnly = CodexTurnProgress(plan: [
            .object(["step": .string("Codex step"), "status": .string("inProgress")]),
            .object(["step": .string("Not codex"), "status": .string("skipped")]),
            .object(["step": .string("Also not codex"), "status": .string("failed")])
        ])
        #expect(codexOnly.steps == [.init(text: "Codex step", status: .inProgress)])
    }

    @Test func turnProgressTracksFakeACPServerToolsAndDiffsAndClearsOnEndTurn() async throws {
        @MainActor final class StepByStepToolsAndDiffsTransport {
            var server = FakeACPServer(scenario: .toolsAndDiffs, streamsStepByStep: true)
            weak var client: ACPClient?

            func write(_ line: String) -> Bool {
                let immediate = server.handle(line: line)
                if !immediate.isEmpty {
                    Task { @MainActor [weak self] in
                        for out in immediate { self?.client?.receive(line: out) }
                    }
                }
                return true
            }

            func deliverNextFrame() -> Bool {
                guard let frame = server.nextStreamedLine() else { return false }
                client?.receive(line: frame)
                return true
            }
        }

        let transport = StepByStepToolsAndDiffsTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let store = AntigravityItemStore()
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: store,
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/tools-and-diffs")
        try await waitUntil { session.isReady }
        #expect(session.turnProgress == nil)

        session.submit(text: "Update config timeout")
        try await waitUntil { transport.server.hasQueuedStreamFrames }
        #expect(session.isWorking)
        #expect(session.turnProgress == nil)

        // Frame 1: initial plan update (1 in_progress, 2 pending).
        #expect(transport.deliverNextFrame())
        try await waitUntil { session.turnProgress != nil }
        let initial = try #require(session.turnProgress)
        let protocolSession: any AgentSession = session
        #expect(protocolSession.turnProgress == initial)
        #expect(initial.steps == [
            .init(text: "Read Package.swift", status: .inProgress),
            .init(text: "Check working tree status", status: .pending),
            .init(text: "Update timeout default in Sources/Config.swift", status: .pending)
        ])
        #expect(initial.count == "0/3")
        #expect(initial.sidebarStep == .init(text: "Read Package.swift", status: .inProgress))

        // Deliver frames until the second plan update marks all 3 steps completed.
        while session.turnProgress?.count != "3/3" {
            #expect(transport.deliverNextFrame())
            await Task.yield()
        }
        #expect(session.isWorking)
        #expect(session.turnProgress?.count == "3/3")
        #expect(session.turnProgress?.sidebarStep == nil)

        // Drain the rest of the turn (final reply, usage, end_turn) and confirm turnProgress clears.
        while transport.deliverNextFrame() {}
        try await waitUntil { !session.isWorking }
        #expect(session.turnProgress == nil)

        // Inline ## Plan rendering in AntigravityItemStore remains intact.
        let transcript = try #require(store.transcript(forTab: session.tabID))
        #expect(transcript.messages.contains { message in
            if case .markdown(let text)? = message.blocks.first {
                return text.hasPrefix("## Plan\n\n") && text.contains("- [x] Read Package.swift")
            }
            return false
        })
    }

    @Test func turnProgressIgnoresSessionLoadReplayIdleUpdatesAndForeignSession() async throws {
        var outboundLines: [String] = []
        let client = ACPClient { line in
            outboundLines.append(line)
            return true
        }
        let store = AntigravityItemStore()
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: store,
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/plan-replay", resumeSessionID: "sess_replay")
        try await waitUntil { outboundLines.contains { $0.contains("initialize") } }
        client.receive(line: ACPRPC.encodeResponse(id: .number(1), result: .object([
            "protocolVersion": .number(1),
            "agentCapabilities": .object(["loadSession": .bool(true)])
        ]))!)

        try await waitUntil { outboundLines.contains { $0.contains("session/load") } }
        #expect(session.isLoadingHistory)

        // Replayed plan update during session/load populates chat history but NOT live turnProgress.
        client.receive(line: ACPRPC.encodeNotification(method: "session/update", params: .object([
            "sessionId": .string("sess_replay"),
            "update": .object([
                "sessionUpdate": .string("plan"),
                "entries": .array([
                    .object(["content": .string("Historical step"), "status": .string("in_progress")])
                ])
            ])
        ]))!)
        #expect(session.turnProgress == nil)

        client.receive(line: ACPRPC.encodeResponse(id: .number(2), result: .object([
            "sessionId": .string("sess_replay")
        ]))!)
        try await waitUntil { session.isReady }
        #expect(store.transcript(forTab: session.tabID)?.messages.isEmpty == false)
        #expect(session.turnProgress == nil)

        // Stray plan update while idle is ignored.
        client.receive(line: ACPRPC.encodeNotification(method: "session/update", params: .object([
            "sessionId": .string("sess_replay"),
            "update": .object([
                "sessionUpdate": .string("plan"),
                "entries": .array([
                    .object(["content": .string("Stray idle step"), "status": .string("in_progress")])
                ])
            ])
        ]))!)
        #expect(session.turnProgress == nil)

        // Start a live turn, verify foreign session plan is ignored, live plan applies, and empty plan clears.
        session.submit(text: "Work now")
        try await waitUntil { outboundLines.contains { $0.contains("session/prompt") } }

        client.receive(line: ACPRPC.encodeNotification(method: "session/update", params: .object([
            "sessionId": .string("sess_other"),
            "update": .object([
                "sessionUpdate": .string("plan"),
                "entries": .array([
                    .object(["content": .string("Foreign step"), "status": .string("in_progress")])
                ])
            ])
        ]))!)
        #expect(session.turnProgress == nil)

        client.receive(line: ACPRPC.encodeNotification(method: "session/update", params: .object([
            "sessionId": .string("sess_replay"),
            "update": .object([
                "sessionUpdate": .string("plan"),
                "entries": .array([
                    .object(["content": .string("Live step"), "status": .string("in_progress")])
                ])
            ])
        ]))!)
        try await waitUntil { session.turnProgress?.steps.map(\.text) == ["Live step"] }

        client.receive(line: ACPRPC.encodeNotification(method: "session/update", params: .object([
            "sessionId": .string("sess_replay"),
            "update": .object([
                "sessionUpdate": .string("plan"),
                "entries": .array([])
            ])
        ]))!)
        try await waitUntil { session.turnProgress == nil }
    }

    @Test func turnProgressClearsOnCancelStopAndExit() async throws {
        func startWithLivePlan() async throws -> (AntigravitySession, ACPClient, ACPRPC.RequestID) {
            var promptRequestID: ACPRPC.RequestID?
            var outbound: [String] = []
            let client = ACPClient { line in
                outbound.append(line)
                if case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line),
                   method == "session/prompt" {
                    promptRequestID = id
                }
                return true
            }
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            session.start(workingDirectory: "/tmp/plan-clear")
            try await waitUntil { outbound.contains { $0.contains("initialize") } }
            client.receive(line: ACPRPC.encodeResponse(id: .number(1), result: .object([:]))!)
            try await waitUntil { outbound.contains { $0.contains("session/new") } }
            client.receive(line: ACPRPC.encodeResponse(id: .number(2), result: .object([
                "sessionId": .string("sess_clear")
            ]))!)
            try await waitUntil { session.isReady }

            session.submit(text: "Do work")
            try await waitUntil { promptRequestID != nil }
            client.receive(line: ACPRPC.encodeNotification(method: "session/update", params: .object([
                "sessionId": .string("sess_clear"),
                "update": .object([
                    "sessionUpdate": .string("plan"),
                    "entries": .array([
                        .object(["content": .string("Active step"), "status": .string("in_progress")]),
                        .object(["content": .string("Next step"), "status": .string("pending")])
                    ])
                ])
            ]))!)
            try await waitUntil { session.turnProgress?.steps.count == 2 }
            return (session, client, try #require(promptRequestID))
        }

        // 1. Cancelled turn clears turnProgress.
        do {
            let (session, client, promptID) = try await startWithLivePlan()
            defer { cleanup(session) }
            session.interrupt()
            client.receive(line: ACPRPC.encodeResponse(id: promptID, result: .object([
                "stopReason": .string("cancelled")
            ]))!)
            try await waitUntil { !session.isWorking }
            #expect(session.turnProgress == nil)
        }

        // 2. stop() clears turnProgress immediately.
        do {
            let (session, _, _) = try await startWithLivePlan()
            defer { cleanup(session) }
            session.stop()
            #expect(session.turnProgress == nil)
        }

        // 3. Process exit clears turnProgress.
        do {
            let (session, client, _) = try await startWithLivePlan()
            defer { cleanup(session) }
            client.simulateExit(status: 1, stderr: "ACP exited")
            try await waitUntil { session.hasExited }
            #expect(session.turnProgress == nil)
        }
    }

    @Test func offlineCacheSurvivesRelaunchAndReconcilesAcrossLoadResumeAndNewFallback() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plume-ag-session-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)

        // 1. Live session completes a turn and persists its history on turn end / stop.
        let tabID = UUID()
        let firstStore = AntigravityItemStore(cache: cache)
        let firstSession = AntigravitySession(
            tabID: tabID,
            taskID: UUID(),
            client: FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default)),
            itemStore: firstStore,
            catalogStore: AntigravityCatalogStore()
        )
        defer {
            firstSession.stop()
            firstStore.forget(tabID: tabID, removeCachedHistory: false)
            StatusEngine.shared.forget(tabID: tabID, taskID: firstSession.taskID)
            TabDirectoryStore.shared.forget(tabID: tabID)
            TitleStore.shared.beginNewConversation(forTab: tabID)
        }

        firstSession.start(workingDirectory: "/tmp/ag-cache-turn")
        try await waitUntil { firstSession.isReady }
        let originalSessionID = try #require(firstSession.sessionID)
        firstSession.submit(text: "Persist this turn")
        try await waitUntil { !firstSession.isWorking && firstSession.contextUsedTokens != nil }
        firstSession.stop()
        await firstStore.flush(tabID: tabID)

        // 2. Relaunch before reconnect: restored store renders cached copy immediately,
        // then live session/load supersedes it with authoritative server history.
        let loadStore = AntigravityItemStore(cache: cache)
        await loadStore.restore(tabID: tabID, sessionID: originalSessionID)
        #expect(loadStore.isSavedCopy(forTab: tabID))
        #expect(loadStore.transcript(forTab: tabID)?.messages.contains {
            $0.role == .user && $0.blocks == [.markdown("Persist this turn")]
        } == true)

        let seeded = FakeACPServer.SeededSession(
            id: originalSessionID,
            cwd: "/tmp/ag-cache-turn",
            history: [.init(userText: "Authoritative prompt", assistantText: "Authoritative reply")]
        )
        let loadSession = AntigravitySession(
            tabID: tabID,
            taskID: UUID(),
            client: FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default), seededSessions: [seeded]),
            itemStore: loadStore,
            catalogStore: AntigravityCatalogStore()
        )
        defer {
            loadSession.stop()
            loadStore.forget(tabID: tabID, removeCachedHistory: false)
            StatusEngine.shared.forget(tabID: tabID, taskID: loadSession.taskID)
            TabDirectoryStore.shared.forget(tabID: tabID)
            TitleStore.shared.beginNewConversation(forTab: tabID)
        }
        loadSession.start(workingDirectory: "/tmp/ag-cache-turn", resumeSessionID: originalSessionID)
        try await waitUntil { loadSession.isReady }
        await loadStore.flush(tabID: tabID)

        #expect(!loadStore.isSavedCopy(forTab: tabID))
        let loadedMessages = try #require(loadStore.transcript(forTab: tabID)?.messages)
        #expect(loadedMessages.count == 2)
        #expect(loadedMessages[0].blocks == [.markdown("Authoritative prompt")])
        #expect(loadedMessages[1].blocks == [.markdown("Authoritative reply")])

        // 3. session/resume (no replay frames) preserves restored cached copy and clears saved-copy banner.
        @MainActor final class ResumeOnlyTransport {
            let failResume: Bool
            let sessionID: String
            weak var client: ACPClient?

            init(sessionID: String, failResume: Bool) {
                self.sessionID = sessionID
                self.failResume = failResume
            }

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                let response: String?
                switch method {
                case "initialize":
                    response = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([
                            "loadSession": .bool(false),
                            "sessionCapabilities": .object(["resume": .object([:])])
                        ])
                    ]))
                case "session/resume":
                    if failResume {
                        response = ACPRPC.encodeError(id: id, code: -32602, message: "Unknown session")
                    } else {
                        response = ACPRPC.encodeResponse(id: id, result: .object([
                            "sessionId": .string(sessionID)
                        ]))
                    }
                case "session/new":
                    response = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_new_fallback")
                    ]))
                default:
                    response = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")
                }
                Task { @MainActor [weak self] in
                    if let response { self?.client?.receive(line: response) }
                }
                return true
            }
        }

        let resumeStore = AntigravityItemStore(cache: cache)
        let resumeTransport = ResumeOnlyTransport(sessionID: originalSessionID, failResume: false)
        let resumeClient = ACPClient { resumeTransport.write($0) }
        resumeTransport.client = resumeClient
        let resumeSession = AntigravitySession(
            tabID: tabID,
            taskID: UUID(),
            client: resumeClient,
            itemStore: resumeStore,
            catalogStore: AntigravityCatalogStore()
        )
        defer {
            resumeSession.stop()
            resumeStore.forget(tabID: tabID, removeCachedHistory: false)
            StatusEngine.shared.forget(tabID: tabID, taskID: resumeSession.taskID)
            TabDirectoryStore.shared.forget(tabID: tabID)
            TitleStore.shared.beginNewConversation(forTab: tabID)
        }
        resumeSession.start(workingDirectory: "/tmp/ag-cache-turn", resumeSessionID: originalSessionID)
        try await waitUntil { resumeSession.isReady }

        #expect(!resumeStore.isSavedCopy(forTab: tabID))
        let resumedMessages = try #require(resumeStore.transcript(forTab: tabID)?.messages)
        #expect(resumedMessages.count == 2)
        #expect(resumedMessages[0].blocks == [.markdown("Authoritative prompt")])
        #expect(resumedMessages[1].blocks == [.markdown("Authoritative reply")])

        // 4. session/resume failing and falling back to session/new clears stale cached history on memory and disk.
        let fallbackStore = AntigravityItemStore(cache: cache)
        await fallbackStore.restore(tabID: tabID, sessionID: originalSessionID)
        #expect(fallbackStore.isSavedCopy(forTab: tabID))
        let fallbackTransport = ResumeOnlyTransport(sessionID: originalSessionID, failResume: true)
        let fallbackClient = ACPClient { fallbackTransport.write($0) }
        fallbackTransport.client = fallbackClient
        let fallbackSession = AntigravitySession(
            tabID: tabID,
            taskID: UUID(),
            client: fallbackClient,
            itemStore: fallbackStore,
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(fallbackSession) }
        fallbackSession.start(workingDirectory: "/tmp/ag-cache-turn", resumeSessionID: originalSessionID)
        try await waitUntil { fallbackSession.isReady }
        await fallbackStore.flush(tabID: tabID)

        #expect(fallbackSession.sessionID == "sess_new_fallback")
        #expect(!fallbackStore.isSavedCopy(forTab: tabID))
        #expect(fallbackStore.transcript(forTab: tabID)?.messages.isEmpty == true)
        #expect(await cache.load(tabID: tabID, sessionID: originalSessionID) == nil)
    }

    @Test(arguments: ["session/load", "session/resume"])
    func reopenErrorKeepsHistoryWhenNoReplacementStarts(failingMethod: String) async throws {
        @MainActor final class SignedOutTransport {
            let loadsSession: Bool
            weak var client: ACPClient?

            init(loadsSession: Bool) {
                self.loadsSession = loadsSession
            }

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                var lines: [String?] = []
                if method == "initialize" {
                    lines.append(ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([
                            "loadSession": .bool(loadsSession),
                            "sessionCapabilities": .object(["resume": .object([:])])
                        ])
                    ])))
                } else {
                    if method == "session/load" {
                        lines.append(ACPRPC.encodeNotification(method: "session/update", params: .object([
                            "sessionId": .string("sess_saved"),
                            "update": .object([
                                "sessionUpdate": .string("user_message_chunk"),
                                "content": .object(["type": .string("text"), "text": .string("Partial replay")])
                            ])
                        ])))
                    }
                    lines.append(ACPRPC.encodeError(id: id, code: -32000, message: "Sign-in expired"))
                }
                Task { @MainActor [weak self] in
                    for case let line? in lines { self?.client?.receive(line: line) }
                }
                return true
            }
        }

        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plume-ag-reopen-error-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)
        let store = AntigravityItemStore(cache: cache)
        let transport = SignedOutTransport(loadsSession: failingMethod == "session/load")
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: store,
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }
        store.bind(tabID: session.tabID, sessionID: "sess_saved")
        store.recordUserMessage(tabID: session.tabID, blocks: [.text("Saved question")])
        await store.flush(tabID: session.tabID)

        var recordedIDs: [String] = []
        session.start(workingDirectory: "/tmp/reopen-error", resumeSessionID: "sess_saved") { recordedIDs.append($0) }
        session.submit(text: "Held message")
        try await waitUntil { session.hasExited }
        await store.flush(tabID: session.tabID)

        #expect(session.startFailure != nil)
        #expect(recordedIDs.isEmpty)
        #expect(session.queuedMessages == [[.text("Held message")]])
        #expect(store.transcript(forTab: session.tabID)?.messages.map(\.blocks) == [[.markdown("Saved question")]])
        #expect(await cache.load(tabID: session.tabID, sessionID: "sess_saved")?.order.count == 1)
    }

    @Test func sessionTracksBackgroundWorkAcrossTurnAndClearsOnNotificationAndStop() async throws {
        @MainActor final class BackgroundWorkTransport {
            weak var client: ACPClient?

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                    return true
                }
                switch method {
                case "initialize":
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object(["loadSession": .bool(true)]),
                    ]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                case "session/new":
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_bg_1"),
                    ]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                case "session/prompt":
                    let cmdStart = ACPRPC.encodeNotification(method: "session/update", params: .object([
                        "sessionId": .string("sess_bg_1"),
                        "update": .object([
                            "sessionUpdate": .string("tool_call"),
                            "toolCallId": .string("call_bg_cmd"),
                            "name": .string("run_command"),
                            "kind": .string("execute"),
                            "status": .string("in_progress"),
                            "rawInput": .object([
                                "CommandLine": .string("npm run dev"),
                                "toolSummary": .string("Dev server startup"),
                                "IsDaemon": .bool(true),
                            ]),
                        ]),
                    ]))!
                    let cmdBackgrounded = ACPRPC.encodeNotification(method: "session/update", params: .object([
                        "sessionId": .string("sess_bg_1"),
                        "update": .object([
                            "sessionUpdate": .string("tool_call_update"),
                            "toolCallId": .string("call_bg_cmd"),
                            "status": .string("completed"),
                            "rawOutput": .string(
                                "Tool is running as a background task with task id: bg-cmd-1\n"
                                    + "Task logs are available at: file:///tmp/bg-cmd-1.log"
                            ),
                        ]),
                    ]))!
                    let scheduleDone = ACPRPC.encodeNotification(method: "session/update", params: .object([
                        "sessionId": .string("sess_bg_1"),
                        "update": .object([
                            "sessionUpdate": .string("tool_call"),
                            "toolCallId": .string("call_sched"),
                            "name": .string("schedule"),
                            "status": .string("completed"),
                            "rawInput": .object([
                                "DurationSeconds": .number(300),
                                "Prompt": .string("Check deploy status"),
                            ]),
                            "rawOutput": .string("Scheduled timer with task id: sched-1"),
                        ]),
                    ]))!
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "stopReason": .string("end_turn"),
                    ]))!
                    Task { @MainActor [weak self] in
                        self?.client?.receive(line: cmdStart)
                        self?.client?.receive(line: cmdBackgrounded)
                        self?.client?.receive(line: scheduleDone)
                        self?.client?.receive(line: reply)
                    }
                default:
                    let err = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")!
                    Task { @MainActor [weak self] in self?.client?.receive(line: err) }
                }
                return true
            }
        }

        let transport = BackgroundWorkTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client

        let sharedTracker = BackgroundTaskTracker()
        let agTracker = AntigravityBackgroundTaskTracker(tracker: sharedTracker)
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore(),
            backgroundTaskTracker: agTracker
        )
        defer { cleanup(session) }

        session.start(workingDirectory: "/tmp/bg-work")
        try await waitUntil { session.isReady }

        session.submit(text: "Start dev server and timer")
        try await waitUntil { !session.isWorking && !sharedTracker.inFlight(tabID: session.tabID).isEmpty }

        // After the turn ends, both background items hold Stay Awake.
        let active = sharedTracker.inFlight(tabID: session.tabID)
        #expect(active.count == 2)
        let byID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
        #expect(byID["bg-cmd-1"]?.kind == .backgroundCommand)
        #expect(byID["bg-cmd-1"]?.description == "Dev server startup")
        #expect(byID["bg-cmd-1"]?.outputPath == "/tmp/bg-cmd-1.log")
        #expect(byID["sched-1"]?.kind == .monitor)
        #expect(byID["sched-1"]?.description == "Check deploy status")
        #expect(sharedTracker.tabsWithBackgroundTasks.contains { $0.tabID == session.tabID && $0.count == 2 && $0.monitors == 1 })

        // Incoming user_message_chunk completion notice retires bg-cmd-1 while sched-1 stays active.
        let finishedNotice = ACPRPC.encodeNotification(method: "session/update", params: .object([
            "sessionId": .string("sess_bg_1"),
            "update": .object([
                "sessionUpdate": .string("user_message_chunk"),
                "content": .object([
                    "type": .string("text"),
                    "text": .string("<SYSTEM_MESSAGE>\nTask id \"bg-cmd-1\" finished with exit code 0.\n</SYSTEM_MESSAGE>"),
                ]),
            ]),
        ]))!
        client.receive(line: finishedNotice)
        try await waitUntil { sharedTracker.inFlight(tabID: session.tabID).count == 1 }
        #expect(sharedTracker.inFlight(tabID: session.tabID).map(\.id) == ["sched-1"])
        #expect(sharedTracker.tabsWithBackgroundTasks.contains { $0.tabID == session.tabID && $0.kind == .monitor })

        // Stopping the session releases Stay Awake immediately.
        session.stop()
        #expect(sharedTracker.inFlight(tabID: session.tabID).isEmpty)
        #expect(!sharedTracker.tabsWithBackgroundTasks.contains { $0.tabID == session.tabID })
    }

    // MARK: - Linked folders & restart when idle

    @Test func handshakeForwardsAdditionalDirectoriesOnlyWhenCapabilityAdvertised() async throws {
        @MainActor final class RecordingTransport {
            let advertiseAdditionalDirs: Bool
            let loadSession: Bool
            let supportsResume: Bool
            weak var client: ACPClient?
            var recordedParams: [(method: String, params: JSONValue)] = []

            init(advertiseAdditionalDirs: Bool, loadSession: Bool = true, supportsResume: Bool = true) {
                self.advertiseAdditionalDirs = advertiseAdditionalDirs
                self.loadSession = loadSession
                self.supportsResume = supportsResume
            }

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, let params)? = ACPRPC.decode(line: line) else {
                    return true
                }
                recordedParams.append((method, params))
                switch method {
                case "initialize":
                    var sessionCaps: [String: JSONValue] = [:]
                    if supportsResume { sessionCaps["resume"] = .object([:]) }
                    if advertiseAdditionalDirs { sessionCaps["additionalDirectories"] = .object([:]) }
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([
                            "loadSession": .bool(loadSession),
                            "sessionCapabilities": .object(sessionCaps)
                        ])
                    ]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                case "session/new", "session/load", "session/resume":
                    let sessionID = params["sessionId"]?.stringValue ?? "sess_dirs_1"
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string(sessionID)
                    ]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                default:
                    let err = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")!
                    Task { @MainActor [weak self] in self?.client?.receive(line: err) }
                }
                return true
            }
        }

        // 1. session/new with capability advertised normalizes & drops workingDirectory.
        do {
            let transport = RecordingTransport(advertiseAdditionalDirs: true)
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(
                workingDirectory: "/tmp/repo",
                additionalDirectories: ["/tmp/repo", "/tmp/extra/", "/tmp/extra"]
            )
            try await waitUntil { session.isReady }

            #expect(session.agentCapabilities.supportsAdditionalDirectories)
            #expect(session.launchAdditionalDirectories == ["/tmp/extra"])
            let newCall = try #require(transport.recordedParams.first { $0.method == "session/new" })
            #expect(newCall.params["additionalDirectories"] == .array([.string("/tmp/extra")]))
        }

        // 2. session/load with capability advertised passes additionalDirectories.
        do {
            let transport = RecordingTransport(advertiseAdditionalDirs: true, loadSession: true)
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(
                workingDirectory: "/tmp/repo",
                resumeSessionID: "sess_existing",
                additionalDirectories: ["/tmp/a", "/tmp/b"]
            )
            try await waitUntil { session.isReady }

            let loadCall = try #require(transport.recordedParams.first { $0.method == "session/load" })
            #expect(loadCall.params["additionalDirectories"] == .array([.string("/tmp/a"), .string("/tmp/b")]))
        }

        // 3. session/resume with capability advertised passes additionalDirectories.
        do {
            let transport = RecordingTransport(advertiseAdditionalDirs: true, loadSession: false, supportsResume: true)
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(
                workingDirectory: "/tmp/repo",
                resumeSessionID: "sess_existing",
                additionalDirectories: ["/tmp/a"]
            )
            try await waitUntil { session.isReady }

            let resumeCall = try #require(transport.recordedParams.first { $0.method == "session/resume" })
            #expect(resumeCall.params["additionalDirectories"] == .array([.string("/tmp/a")]))
        }

        // 4. Without capability, additionalDirectories is recorded locally but omitted from RPC params.
        do {
            let transport = RecordingTransport(advertiseAdditionalDirs: false)
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/repo", additionalDirectories: ["/tmp/extra"])
            try await waitUntil { session.isReady }

            #expect(!session.agentCapabilities.supportsAdditionalDirectories)
            #expect(session.launchAdditionalDirectories == ["/tmp/extra"])
            let newCall = try #require(transport.recordedParams.first { $0.method == "session/new" })
            #expect(newCall.params["additionalDirectories"] == nil)
        }
    }

    @Test func restartWhenIdleFiresImmediatelyWhenIdleAndDefersWhileWorking() async throws {
        // 1. Idle session restarts immediately.
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .default))
            defer { cleanup(session) }
            session.start(workingDirectory: "/tmp/idle-restart")
            try await waitUntil { session.isReady }

            var restarts = 0
            session.restartWhenIdle { restarts += 1; return true }
            #expect(restarts == 1)
            #expect(!session.isRestartPending)
        }

        // 2. Busy session defers until end_turn and keeps queued messages for the new process.
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .permissions))
            defer { cleanup(session) }
            session.start(workingDirectory: "/tmp/busy-restart")
            try await waitUntil { session.isReady }

            session.submit(text: "Run tests")
            try await waitUntil { !session.pendingPermissions.isEmpty }
            #expect(session.restartBlockers == [.turn])

            var restarts = 0
            session.restartWhenIdle { restarts += 1; return true }
            #expect(session.isRestartPending)
            #expect(restarts == 0)

            // Queue a follow-up while busy; the restart must fire before flushing it.
            #expect(session.submit(blocks: [.text("Follow up")]) == .queued)

            let permission = try #require(session.pendingPermissions.first)
            session.resolve(permission, with: .allow(updatedInput: permission.input))
            try await waitUntil { !session.isWorking }

            #expect(restarts == 1)
            #expect(!session.isRestartPending)
            #expect(session.queuedMessages == [[.text("Follow up")]])
        }

        // 3. Busy session also fires pending restart on cancelled turn.
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .permissions))
            defer { cleanup(session) }
            session.start(workingDirectory: "/tmp/cancel-restart")
            try await waitUntil { session.isReady }

            session.submit(text: "Run tests")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            var restarts = 0
            session.restartWhenIdle { restarts += 1; return true }
            #expect(restarts == 0)

            session.interrupt()
            try await waitUntil { !session.isWorking }

            #expect(restarts == 1)
            #expect(!session.isRestartPending)
        }

        // 4. Cancelling pending restart lets queued messages run on the current process.
        do {
            let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .permissions))
            defer { cleanup(session) }
            session.start(workingDirectory: "/tmp/revert-restart")
            try await waitUntil { session.isReady }

            session.submit(text: "Run tests")
            try await waitUntil { !session.pendingPermissions.isEmpty }

            var restarts = 0
            session.restartWhenIdle { restarts += 1; return true }
            #expect(session.isRestartPending)

            session.cancelPendingRestart()
            #expect(!session.isRestartPending)

            let permission = try #require(session.pendingPermissions.first)
            session.resolve(permission, with: .allow(updatedInput: permission.input))
            try await waitUntil { !session.isWorking }

            #expect(restarts == 0)
        }
    }

    @Test func restartWhenIdleWaitsForSubagentsAndSupportsRestartNow() async throws {
        let tracker = BackgroundTaskTracker()
        let engine = StatusEngine(backgroundTasks: tracker)
        let client = FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default))
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore(),
            statusEngine: engine,
            backgroundTasks: tracker
        )
        engine.register(tabID: session.tabID, taskID: session.taskID)
        defer {
            cleanup(session)
            engine.forget(tabID: session.tabID, taskID: session.taskID)
        }

        session.start(workingDirectory: "/tmp/subagent-restart")
        try await waitUntil { session.isReady }

        engine.setSubagentActivity(tabID: session.tabID, working: true)
        var restarts = 0
        session.restartWhenIdle { restarts += 1; return true }
        #expect(restarts == 0)
        #expect(session.isRestartPending)
        #expect(session.restartBlockers == [.subagents])
        #expect(AdditionalDirectoryStore.canRestartNow(session))

        engine.setSubagentActivity(tabID: session.tabID, working: false)
        try await waitUntil { restarts == 1 }
        #expect(!session.isRestartPending)
    }

    @Test func stopForRestartQueuesGapMessagesWithoutMarkingExited() async throws {
        let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .default))
        defer { cleanup(session) }
        session.start(workingDirectory: "/tmp/stop-for-restart")
        try await waitUntil { session.isReady }

        _ = session.stopForRestart()
        #expect(session.isRestarting)
        #expect(!session.hasExited)

        let delivery = session.submit(blocks: [.text("sent in gap")])
        #expect(delivery == .queued)
        #expect(session.queuedMessages == [[.text("sent in gap")]])
    }

    @Test func stopForRestartReleasesBackgroundWork() async throws {
        let backgroundTasks = BackgroundTaskTracker()
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default), seededSessions: []),
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore(),
            backgroundTaskTracker: AntigravityBackgroundTaskTracker(tracker: backgroundTasks),
            backgroundTasks: backgroundTasks
        )
        defer { cleanup(session) }
        session.start(workingDirectory: "/tmp/stop-for-restart-background")
        try await waitUntil { session.isReady }

        session.backgroundTaskTracker.receiveToolCall(tabID: session.tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_server"),
            "name": .string("run_command"),
            "status": .string("completed"),
            "rawInput": .object(["CommandLine": .string("npm run dev")]),
            "rawOutput": .string("Tool is running as a background task with task id: server-1"),
        ]))
        #expect(session.restartBlockers == [.backgroundTasks])

        _ = session.stopForRestart()
        #expect(backgroundTasks.inFlight(tabID: session.tabID).isEmpty)

        @MainActor final class ReplayingTransport {
            weak var client: ACPClient?

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                var lines: [String?] = []
                if method == "session/load" {
                    lines.append(ACPRPC.encodeNotification(method: "session/update", params: .object([
                        "sessionId": .string("sess_background"),
                        "update": .object([
                            "sessionUpdate": .string("tool_call"),
                            "toolCallId": .string("call_server"),
                            "name": .string("run_command"),
                            "status": .string("completed"),
                            "rawInput": .object(["CommandLine": .string("npm run dev")]),
                            "rawOutput": .string("Tool is running as a background task with task id: server-1"),
                        ])
                    ])))
                }
                lines.append(ACPRPC.encodeResponse(id: id, result: .object([
                    "agentCapabilities": .object(["loadSession": .bool(true)])
                ])))
                Task { @MainActor [weak self] in
                    for case let line? in lines { self?.client?.receive(line: line) }
                }
                return true
            }
        }

        let transport = ReplayingTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let reloaded = AntigravitySession(
            tabID: session.tabID,
            taskID: session.taskID,
            client: client,
            itemStore: session.itemStore,
            catalogStore: session.catalogStore,
            backgroundTaskTracker: session.backgroundTaskTracker,
            backgroundTasks: backgroundTasks
        )
        defer { cleanup(reloaded) }
        reloaded.start(workingDirectory: "/tmp/stop-for-restart-background", resumeSessionID: "sess_background")
        try await waitUntil { reloaded.isReady }

        #expect(reloaded.itemStore.transcript(forTab: reloaded.tabID)?.messages.isEmpty == false)
        #expect(backgroundTasks.inFlight(tabID: reloaded.tabID).isEmpty)
        #expect(!reloaded.isBusy)
    }

    @Test func additionalDirectoryStoreRestartsAntigravitySessionAndCancelsWhenReverted() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("plume-agy-dirs-\(UUID().uuidString)", isDirectory: true)
        let extraDir = tempRoot.appendingPathComponent("extra", isDirectory: true)
        try FileManager.default.createDirectory(at: extraDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let task = WorkTask(title: "Antigravity dirs", orderIndex: 0)
        let tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        task.tabs = [tab]
        tab.provider = .antigravity
        tab.transport = .headless
        tab.workingDirectoryPath = tempRoot.path

        let prevFactory = ACPClient.debugClientFactory
        defer {
            ACPClient.debugClientFactory = prevFactory
            AgentSessionManager.shared.closeSession(for: tab.id)
            AntigravityItemStore.shared.forget(tabID: tab.id)
            AntigravityCatalogStore.shared.forget(tabID: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
            TabDirectoryStore.shared.forget(tabID: tab.id)
        }

        // 1. Busy session: adding sets isRestartPending, removing back cancels it.
        do {
            let busySession = AntigravitySession(
                tabID: tab.id,
                taskID: task.id,
                client: FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .permissions))
            )
            AgentSessionManager.shared.debugHold(busySession)
            busySession.start(workingDirectory: tempRoot.path) { tab.agentSessionID = $0 }
            try await waitUntil { busySession.isReady }

            busySession.submit(text: "Run command")
            try await waitUntil { !busySession.pendingPermissions.isEmpty }

            let scratchName = "plume-agy-dirs-test-\(UUID().uuidString)"
            let defaults = ScratchDefaults.make(suiteName: scratchName)!
            defer { ScratchDefaults.remove(scratchName) }

            await AdditionalDirectoryStore.add([extraDir.path], to: tab, history: defaults)
            #expect(busySession.isRestartPending)
            #expect(!AdditionalDirectoryStore.canRestartNow(busySession))

            AdditionalDirectoryStore.remove(extraDir.path, from: tab)
            #expect(!busySession.isRestartPending)
            AgentSessionManager.shared.closeSession(for: tab.id)
        }

        // 2. Idle session: adding restarts via AgentLauncher.restartHeadless, preserving sessionID and passing the new folder.
        do {
            let seeded = FakeACPServer.SeededSession(id: "sess_keep_id", cwd: tempRoot.path)
            ACPClient.debugClientFactory = {
                FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default), seededSessions: [seeded])
            }
            let initialSession = AntigravitySession(
                tabID: tab.id,
                taskID: task.id,
                client: FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default), seededSessions: [seeded])
            )
            AgentSessionManager.shared.debugHold(initialSession)
            initialSession.start(workingDirectory: tempRoot.path, resumeSessionID: "sess_keep_id") {
                tab.agentSessionID = $0
            }
            try await waitUntil { initialSession.isReady }
            #expect(tab.agentSessionID == "sess_keep_id")

            let scratchName = "plume-agy-dirs-restart-\(UUID().uuidString)"
            let defaults = ScratchDefaults.make(suiteName: scratchName)!
            defer { ScratchDefaults.remove(scratchName) }

            await AdditionalDirectoryStore.add([extraDir.path], to: tab, history: defaults)
            try await waitUntil {
                guard let current = AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession else {
                    return false
                }
                return current !== initialSession && current.isReady
            }

            let restarted = try #require(AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession)
            #expect(restarted !== initialSession)
            #expect(restarted.sessionID == "sess_keep_id")
            #expect(restarted.launchAdditionalDirectories == [AdditionalDirectories.normalized(extraDir.path)!])
        }
    }

    @Test func promptRPCErrorWithPendingRestartPreservesParentDrivenOutcome() async throws {
        @MainActor final class DeferredPromptErrorTransport {
            weak var client: ACPClient?
            var pendingPromptID: ACPRPC.RequestID?

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                    return true
                }
                switch method {
                case "initialize":
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([
                            "loadSession": .bool(true),
                            "sessionCapabilities": .object(["additionalDirectories": .object([:])])
                        ])
                    ]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                case "session/new":
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_err_restart")
                    ]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                case "session/prompt":
                    pendingPromptID = id
                default:
                    let err = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")!
                    Task { @MainActor [weak self] in self?.client?.receive(line: err) }
                }
                return true
            }

            func failPendingPrompt(message: String) {
                guard let id = pendingPromptID else { return }
                pendingPromptID = nil
                let err = ACPRPC.encodeError(id: id, code: -32000, message: message)!
                client?.receive(line: err)
            }
        }

        let transport = DeferredPromptErrorTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        var outcomes: [AgentTurnOutcome] = []
        var returnedHosts: [HostMessage] = []
        session.onTurnFinished = { outcomes.append($0) }
        session.onHostMessagesReturned = { messages, _ in returnedHosts += messages }

        session.start(workingDirectory: "/tmp/err-restart")
        try await waitUntil { session.isReady }

        let brief = HostMessage(
            display: [.text("Parent brief")],
            wire: [.text("Parent brief")],
            origin: .fromParent(text: "Parent brief")
        )
        #expect(session.submit(QueuedMessage(parts: [.host(brief)])) == .sent)
        try await waitUntil { session.isWorking && transport.pendingPromptID != nil }

        var restarts = 0
        session.restartWhenIdle {
            restarts += 1
            _ = session.stopForRestart()
            return true
        }
        #expect(session.isRestartPending)
        #expect(restarts == 0)

        transport.failPendingPrompt(message: "Simulated prompt RPC error")
        try await waitUntil { !outcomes.isEmpty }

        #expect(restarts == 1)
        #expect(session.isRestarting)
        #expect(!session.isRestartPending)
        #expect(returnedHosts.isEmpty)
        let outcome = try #require(outcomes.first)
        #expect(outcome.isError)
        #expect(outcome.isHostDriven)
        #expect(outcome.isParentDriven)
        #expect(outcome.text == "Simulated prompt RPC error")
    }

    @Test func undeliveredPromptFailureFiresPendingRestartBeforeReentrantHostReturn() async throws {
        @MainActor final class RefusingPromptTransport {
            weak var client: ACPClient?
            var promptWriteAttempts = 0

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                    return true
                }
                switch method {
                case "initialize":
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([
                            "loadSession": .bool(true),
                            "sessionCapabilities": .object(["additionalDirectories": .object([:])])
                        ])
                    ]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    return true
                case "session/new":
                    let reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_undelivered_restart")
                    ]))!
                    Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    return true
                case "session/prompt":
                    promptWriteAttempts += 1
                    return false
                default:
                    let err = ACPRPC.encodeError(id: id, code: -32601, message: "Unexpected \(method)")!
                    Task { @MainActor [weak self] in self?.client?.receive(line: err) }
                    return true
                }
            }
        }

        let transport = RefusingPromptTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: AntigravityItemStore(),
            catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }

        let brief = HostMessage(
            display: [.text("Initial brief")],
            wire: [.text("Initial brief")],
            origin: .fromParent(text: "Initial brief")
        )
        let reentered = HostMessage(
            display: [.text("Re-entered note")],
            wire: [.text("Re-entered note")],
            origin: .fromParent(text: "Re-entered note")
        )

        var outcomes: [AgentTurnOutcome] = []
        var returnedHosts: [HostMessage] = []
        var reentrantDelivery: AgentDelivery?
        var events: [String] = []
        session.onHostMessagesReturned = { [weak session] messages, _ in
            returnedHosts += messages
            events.append("returned")
            reentrantDelivery = session?.submit(QueuedMessage(parts: [.host(reentered)]))
        }
        session.onTurnFinished = { outcome in
            outcomes.append(outcome)
            events.append("finished")
        }

        session.start(workingDirectory: "/tmp/undelivered-restart")
        try await waitUntil { session.isReady }

        #expect(session.submit(QueuedMessage(parts: [.host(brief)])) == .sent)
        #expect(session.isWorking)

        var restarts = 0
        session.restartWhenIdle {
            restarts += 1
            events.append("restarted")
            _ = session.stopForRestart()
            return true
        }
        #expect(session.isRestartPending)
        #expect(restarts == 0)

        try await waitUntil { !outcomes.isEmpty }

        #expect(restarts == 1)
        #expect(session.isRestarting)
        #expect(!session.isRestartPending)
        #expect(transport.promptWriteAttempts == 1)
        #expect(returnedHosts == [brief])
        #expect(reentrantDelivery == .queued)
        #expect(session.queue.map(\.parts) == [[.host(reentered)]])
        #expect(events == ["restarted", "returned", "finished"])
        let outcome = try #require(outcomes.first)
        #expect(outcome.isError)
        #expect(!outcome.isHostDriven)
        #expect(!outcome.isParentDriven)
    }

    @Test func rejectedFolderChangeKeepsConversationAndHeldMessages() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow, delayMS: 30), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        let sessionID = try #require(previous.sessionID)
        previous.submit(text: "Before the folder change")
        previous.submit(text: "Held message")
        restart.addFolder()
        #expect(previous.isRestartPending)

        try await waitUntil { restart.current !== previous && restart.hasSettled }
        let rejected = try #require(restart.current)
        #expect(rejected.startFailure != nil)
        #expect(rejected.queuedMessages == [[.text("Held message")]])
        #expect(restart.tab.agentSessionID == sessionID)
        #expect(restart.shows("Before the folder change"))

        AgentLauncher.relaunchHeadless(task: restart.task, tab: restart.tab)
        try await waitUntil { restart.current !== rejected && restart.hasSettled }
        #expect(restart.current?.queuedMessages == [[.text("Held message")]])
        #expect(restart.tab.agentSessionID == sessionID)
        #expect(restart.shows("Before the folder change"))

        AgentSessionManager.shared.moveHeldMessagesToDrafts()
        #expect(DraftStore.shared.draft(forTab: restart.tab.id) == "Held message")
    }

    @Test(arguments: ["session/load", "a crash, then session/load"])
    func reopeningAUsedConversationNeverReplacesIt(failure: String) async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        let sessionID = try #require(previous.sessionID)
        previous.submit(text: "Before the relaunch")

        if failure == "session/load" {
            restart.launchAgain()
        } else {
            previous.client.simulateExit(status: 1, stderr: "agy crashed")
            AgentLauncher.relaunchHeadless(task: restart.task, tab: restart.tab)
        }
        restart.current?.submit(text: "Held message")
        try await waitUntil { restart.current !== previous && restart.hasSettled }

        let rejected = try #require(restart.current)
        #expect(rejected.startFailure?.offersNewChat == true)
        #expect(restart.tab.agentSessionID == sessionID)
        #expect(restart.shows("Before the relaunch"))
        #expect(rejected.queuedMessages == [[.text("Held message")]])

        TaskStore.startNewChat(restart.tab)
        #expect(restart.current == nil)
        #expect(restart.tab.agentSessionID == nil)
        // The relaunch cut off the first message's turn, so it goes back too.
        #expect(DraftStore.shared.draft(forTab: restart.tab.id) == "Before the relaunch\n\nHeld message")
    }

    @Test(arguments: [-32603, -32002])
    func startNewChatReturnsAFirstMessageAntigravityNeverSaved(reopenCode: Int) async throws {
        var knobs = FakeACPKnobs(failingMethods: ["session/prompt"])
        knobs.failureCode = reopenCode
        let restart = try ReopenedTab(knobs: knobs, failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        restart.session.submit(text: "Never saved")
        try await waitUntil { !restart.session.isWorking }

        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(restart.current?.startFailure?.offersNewChat == true)
        restart.current?.submit(text: "Held message")

        #expect(!TaskStore.newChatDeletesHistory(of: restart.tab))
        TaskStore.startNewChat(restart.tab)
        #expect(DraftStore.shared.draft(forTab: restart.tab.id) == "Never saved\n\nHeld message")
    }

    @Test(arguments: [false, true])
    func aMessageMissingFromAReopenedChatGoesBackToTheComposer(isSaved: Bool) async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(failingMethods: ["session/prompt"]))
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        restart.session.submit(text: "First message")
        try await waitUntil { !restart.session.isWorking }
        let sessionID = try #require(restart.tab.agentSessionID)
        DraftStore.shared.setDraft("A draft", forTab: restart.tab.id)
        // As after a relaunch, only the saved copy knows about the message.
        await AntigravityItemStore.shared.flush(tabID: restart.tab.id)
        AgentSessionManager.shared.closeSession(for: restart.tab.id)
        AntigravityItemStore.shared.forget(tabID: restart.tab.id, removeCachedHistory: false)
        ACPClient.debugClientFactory = {
            FakeACPBackend.makeClient(knobs: FakeACPKnobs(), seededSessions: [.init(
                id: sessionID, history: isSaved ? [.init(userText: "First message", assistantText: "")] : []
            )])
        }

        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(restart.current?.startFailure == nil)
        #expect(restart.shows("First message") == isSaved)
        #expect(DraftStore.shared.draft(forTab: restart.tab.id) == (isSaved ? "A draft" : "First message\n\nA draft"))
    }

    @Test(arguments: [false, true])
    func aStoppedMessageCountsAsAnsweredOnlyAfterSomeOutput(waitsForOutput: Bool) async throws {
        let (session, store) = makeSession(knobs: FakeACPKnobs(scenario: .slow, delayMS: waitsForOutput ? 40 : 400))
        defer { cleanup(session) }
        session.start(workingDirectory: "/tmp/stopped")
        try await waitUntil { session.isReady }
        var items: Int { store.transcript(forTab: session.tabID)?.messages.count ?? 0 }

        session.submit(text: "Stop this")
        if waitsForOutput { try await waitUntil { items > 1 } }
        // A cancel sent before the prompt itself is ignored.
        try await waitUntil {
            session.interrupt()
            return !session.isWorking
        }

        #expect(StatusEngine.shared.agentStatus(forTab: session.tabID) == .interrupted)
        #expect((items > 1) == waitsForOutput)
        #expect(store.unansweredMessages(forTab: session.tabID) == (waitsForOutput ? [] : [[.text("Stop this")]]))
    }

    /// The dialog can still be up when a relaunch brings the chat back.
    @Test func confirmingANewChatSparesAChatThatReopened() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        restart.session.submit(text: "Answered")
        try await waitUntil { !restart.session.isWorking }
        let sessionID = try #require(restart.tab.agentSessionID)

        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(StartNewChatConfirmation.isOffered(for: restart.tab))
        let refusing = ACPClient.debugClientFactory

        ACPClient.debugClientFactory = {
            FakeACPBackend.makeClient(knobs: FakeACPKnobs(), seededSessions: [.init(
                id: sessionID, history: [.init(userText: "Answered", assistantText: "Reply")]
            )])
        }
        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(!StartNewChatConfirmation.isOffered(for: restart.tab))
        StartNewChatConfirmation.confirm(for: restart.tab)
        #expect(restart.current?.isReady == true)
        #expect(restart.tab.agentSessionID == sessionID)
        #expect(restart.shows("Answered"))

        ACPClient.debugClientFactory = refusing
        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        StartNewChatConfirmation.confirm(for: restart.tab)
        #expect(restart.current == nil)
        #expect(restart.tab.agentSessionID == nil)
    }

    @Test func theNewChatDialogSaysWhatGoesBackToTheComposer() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        restart.session.submit(text: "Answered")
        try await waitUntil { !restart.session.isWorking }
        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        let deletion = "This deletes \(AppIdentity.displayName)'s saved copy of this conversation. It can't be recovered, so copy anything you need first."
        #expect(StartNewChatConfirmation.message(for: restart.tab) == deletion)

        restart.current?.submit(blocks: [.image(ChatImage(mediaType: "image/png", base64: "abc"))])
        #expect(StartNewChatConfirmation.message(for: restart.tab)
            == deletion + " Anything Antigravity didn't answer goes back to the composer.")
    }

    /// A session object can outlive Start Fresh, so its history must not reach
    /// the next conversation.
    @Test func startFreshOverADeadSessionNeverCarriesItsHistoryOver() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        restart.session.submit(text: "Old question")
        try await waitUntil { !restart.session.isWorking }
        let oldID = try #require(restart.tab.agentSessionID)
        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(restart.current?.hasExited == true)
        await AntigravityItemStore.shared.flush(tabID: restart.tab.id)
        #expect(await AntigravityHistoryCache.shared.load(tabID: restart.tab.id, sessionID: oldID) != nil)

        TaskStore.startFresh(restart.tab)
        #expect(restart.tab.agentSessionID == nil)
        await AntigravityItemStore.shared.flush(tabID: restart.tab.id)
        #expect(await AntigravityHistoryCache.shared.load(tabID: restart.tab.id, sessionID: oldID) == nil)

        ACPClient.debugClientFactory = {
            FakeACPBackend.makeClient(knobs: FakeACPKnobs(), seededSessions: [.init(id: oldID)])
        }
        AgentLauncher.relaunchHeadless(task: restart.task, tab: restart.tab)
        try await waitUntil { restart.hasSettled }
        #expect(restart.tab.agentSessionID != nil)
        #expect(restart.tab.agentSessionID != oldID)
        #expect(!restart.shows("Old question"))
    }

    /// The dialog says the saved copy is gone, while the live chat keeps going.
    @Test func startFreshOnALiveSessionStopsSavingItsConversation() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs())
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        restart.session.submit(text: "Old question")
        try await waitUntil { !restart.session.isWorking }
        let tabID = restart.tab.id
        let oldID = try #require(restart.tab.agentSessionID)
        func saved(_ id: String) async -> Bool {
            await AntigravityItemStore.shared.flush(tabID: tabID)
            return await AntigravityHistoryCache.shared.load(tabID: tabID, sessionID: id) != nil
        }
        #expect(await saved(oldID))

        TaskStore.startFresh(restart.tab)
        restart.session.submit(text: "Still talking")
        try await waitUntil { !restart.session.isWorking }
        #expect(restart.shows("Still talking"))
        #expect(await !saved(oldID))

        ACPClient.debugClientFactory = {
            FakeACPBackend.makeClient(knobs: FakeACPKnobs(), seededSessions: [.init(id: oldID)])
        }
        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        let newID = try #require(restart.tab.agentSessionID)
        #expect(newID != oldID)
        restart.current?.submit(text: "New question")
        try await waitUntil { restart.current?.isWorking == false }
        #expect(await saved(newID))
    }

    /// A turn answers only what it sent, so an earlier failure stays returnable.
    @Test func aTurnLeavesAnEarlierFailedMessageUnanswered() async throws {
        let (session, store) = makeSession(knobs: FakeACPKnobs())
        defer { cleanup(session) }
        session.start(workingDirectory: "/tmp/earlier-failure")
        try await waitUntil { session.isReady }
        store.recordUserMessage(tabID: session.tabID, blocks: [.text("Failed")], written: [.text("Failed")])

        session.submit(QueuedMessage(parts: [.host(HostMessage(display: [.text("Note")], wire: [.text("Note")]))]))
        try await waitUntil { !session.isWorking }
        #expect(store.unansweredMessages(forTab: session.tabID) == [[.text("Failed")]])
        session.submit(text: "Answered")
        try await waitUntil { !session.isWorking }
        #expect(store.unansweredMessages(forTab: session.tabID) == [[.text("Failed")]])
    }

    @Test func aRefusalForAMissingSignInOffersOnlyReconnect() async throws {
        var knobs = FakeACPKnobs()
        knobs.failureCode = ACPRPC.ErrorCode.authenticationRequired
        let restart = try ReopenedTab(knobs: knobs, failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        restart.session.submit(text: "Saved")
        try await waitUntil { !restart.session.isWorking }

        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(restart.current?.startFailure?.remedy == .retry)
        #expect(restart.current?.startFailure?.offersNewChat == false)
    }

    /// The fake's saved conversation has a turn that this tab never sent, as
    /// one continued in the `agy` CLI would.
    @Test func aConversationContinuedElsewhereIsNeverReplaced() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs())
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        let sessionID = try #require(restart.tab.agentSessionID)
        #expect(restart.tab.unusedAgentSessionID == sessionID)

        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(restart.shows("Long turn"))
        #expect(restart.tab.unusedAgentSessionID == nil)

        ACPClient.debugClientFactory = {
            FakeACPBackend.makeClient(knobs: FakeACPKnobs(failingMethods: ["session/load"]))
        }
        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(restart.current?.startFailure != nil)
        #expect(restart.tab.agentSessionID == sessionID)
        #expect(restart.shows("Long turn"))
    }

    @Test func aReplacementConversationTakesTheDefaultEffort() async throws {
        let expected = AppSettings.shared.resolvedDefaultEffort(for: .antigravity)
        var knobs = FakeACPKnobs()
        knobs.newSessionThoughtLevel = expected == .low ? "high" : "low"
        let restart = try ReopenedTab(knobs: knobs, failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        #expect(restart.session.effort == expected)

        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(restart.current?.startFailure == nil)
        #expect(restart.current?.effort == expected)
    }

    @Test func anAnsweredMessageIsNotReturnedByStartNewChat() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        restart.session.submit(text: "Answered")
        try await waitUntil { !restart.session.isWorking }

        #expect(TaskStore.newChatDeletesHistory(of: restart.tab))
        TaskStore.startNewChat(restart.tab)
        #expect(!TaskStore.newChatDeletesHistory(of: restart.tab))
        #expect(DraftStore.shared.draft(forTab: restart.tab.id).isEmpty)
    }

    @Test func anEmptyConversationThatReopensStaysUnused() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs())
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }
        let sessionID = try #require(restart.tab.agentSessionID)
        ACPClient.debugClientFactory = {
            FakeACPBackend.makeClient(knobs: FakeACPKnobs(), seededSessions: [.init(id: sessionID)])
        }

        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(restart.tab.agentSessionID == sessionID)
        #expect(restart.tab.unusedAgentSessionID == sessionID)
        #expect(!TaskStore.newChatDeletesHistory(of: restart.tab))
    }

    @Test func folderAddedWhileConnectingStillSendsTheFirstMessage() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        restart.session.submit(text: "First message")
        restart.addFolder()
        #expect(restart.session.isRestartPending)

        try await waitUntil { restart.current !== restart.session && restart.hasSettled }
        #expect(restart.current?.startFailure == nil)
        #expect(restart.shows("First message"))
        #expect(restart.current?.queuedMessages.isEmpty == true)
    }

    @Test func unusedConversationMayBeReplacedAfterARelaunch() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        try await waitUntil { restart.session.isReady }

        restart.launchAgain()
        restart.current?.submit(text: "First message")
        try await waitUntil { restart.hasSettled }
        #expect(restart.current?.startFailure == nil)
        #expect(restart.shows("First message"))

        let replacementID = restart.tab.agentSessionID
        restart.launchAgain()
        try await waitUntil { restart.hasSettled }
        #expect(restart.current?.startFailure != nil)
        #expect(restart.tab.agentSessionID == replacementID)
        #expect(restart.shows("First message"))
    }

    @Test func stoppingAsTheReplacementOpensKeepsHistory() async throws {
        @MainActor final class StoppingTransport {
            weak var client: ACPClient?
            var onNewSession: (() -> Void)?

            func write(_ line: String) -> Bool {
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                Task { @MainActor [weak self] in
                    switch method {
                    case "initialize":
                        self?.client?.receive(line: ACPRPC.encodeResponse(id: id, result: .object([
                            "protocolVersion": .number(1),
                            "agentCapabilities": .object(["loadSession": .bool(true)]),
                        ]))!)
                    case "session/new":
                        self?.client?.receive(line: ACPRPC.encodeResponse(id: id, result: .object([
                            "sessionId": .string("sess_replacement"),
                        ]))!)
                        self?.onNewSession?()
                    default:
                        self?.client?.receive(line: ACPRPC.encodeError(id: id, code: -32602, message: "Unknown session")!)
                    }
                }
                return true
            }
        }

        let transport = StoppingTransport()
        let client = ACPClient { transport.write($0) }
        transport.client = client
        let store = AntigravityItemStore()
        let session = AntigravitySession(
            tabID: UUID(), taskID: UUID(), client: client, itemStore: store, catalogStore: AntigravityCatalogStore()
        )
        defer { cleanup(session) }
        store.bind(tabID: session.tabID, sessionID: "sess_saved")
        store.recordUserMessage(tabID: session.tabID, blocks: [.text("Saved question")])
        var hasStopped = false
        transport.onNewSession = {
            session.stop()
            hasStopped = true
        }

        session.start(workingDirectory: "/tmp/stop-on-replacement", resumeSessionID: "sess_saved")
        try await waitUntil { hasStopped }
        for _ in 0..<20 { await Task.yield() }

        #expect(store.transcript(forTab: session.tabID)?.messages.map(\.blocks) == [[.markdown("Saved question")]])
    }

    @Test func pausedRestartDoesNotCountAsWorking() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow))
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        previous.submit(text: "Long turn")
        try await waitUntil { restart.isStreaming }
        let brief = HostMessage(display: [.text("Brief")], wire: [.text("Brief")], origin: .fromParent(text: "Brief"))
        previous.submit(QueuedMessage(parts: [.host(brief), .user([.text("Paused message")])]))
        restart.addFolder()
        previous.interrupt()

        try await waitUntil { restart.current !== previous && restart.current?.isReady == true }
        let resumed = try #require(restart.current)
        #expect(resumed.queue.count == 1)
        #expect(resumed.workingSince == nil)
    }

    @Test func stopDuringPendingRestartLeavesQueuePausedInNewSession() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow))
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        previous.submit(text: "Long turn")
        try await waitUntil { restart.isStreaming }
        previous.submit(text: "Paused message")
        restart.addFolder()
        previous.interrupt()

        try await waitUntil { restart.current !== previous && restart.current?.isReady == true }
        let resumed = try #require(restart.current)
        #expect(resumed.queuedMessages == [[.text("Paused message")]])
        #expect(!resumed.isWorking)
        #expect(StatusEngine.shared.status(forTab: restart.tab.id) == .awaitingReply)

        resumed.submit(text: "Next message")
        #expect(resumed.isWorking)
        #expect(restart.shows("Next message"))
        #expect(resumed.queuedMessages == [[.text("Paused message")]])
    }

    @Test func messageSentWhileAPausedRestartReconnectsGoesFirst() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow))
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        previous.submit(text: "Long turn")
        try await waitUntil { restart.isStreaming }
        previous.submit(text: "Paused message")
        restart.addFolder()
        previous.interrupt()

        try await waitUntil { previous.isRestarting }
        restart.current?.submit(text: "Next message")
        try await waitUntil { restart.current !== previous && restart.current?.isWorking == true }
        #expect(restart.shows("Next message"))
        #expect(restart.current?.queuedMessages == [[.text("Paused message")]])
    }

    @Test func sendNowDuringPendingRestartStillMergesTheQueue() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow))
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        previous.submit(text: "Long turn")
        try await waitUntil { restart.isStreaming }
        previous.submit(text: "First queued")
        previous.submit(text: "Second queued")
        restart.addFolder()
        previous.sendNow(appending: [])

        try await waitUntil { restart.current !== previous && restart.current?.isWorking == true }
        #expect(restart.current?.queuedMessages.isEmpty == true)
    }

    @Test(.hangGuard) func rejectedFolderChangeKeepsUnappliedFolderPendingInInfoPane() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        #expect(previous.appliedAdditionalDirectories.isEmpty)

        previous.submit(text: "Before folder change")
        let extraDir = restart.addFolder()
        try await waitUntil { restart.current !== previous && restart.hasSettled }

        let rejected = try #require(restart.current)
        #expect(rejected.hasExited)
        #expect(!rejected.isReady)
        #expect(rejected.appliedAdditionalDirectories.isEmpty)

        let input = ChatTabView.antigravityFolderRowsInput(
            session: rejected,
            workingDirectory: restart.tab.workingDirectoryPath,
            added: restart.tab.additionalDirectories
        )
        let rows = input.rows()
        let extraRow = try #require(rows.first { $0.kind == .added && $0.path == extraDir })
        #expect(extraRow.pending == .addsAfterTurn)
    }

    @Test(.hangGuard) func stopAddAndRemoveDuringFolderRestartKeepsPausedMessagePaused() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow))
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        previous.submit(text: "Long turn")
        try await waitUntil { restart.isStreaming }
        previous.submit(text: "Paused M1")
        restart.addFolder()
        previous.interrupt()

        try await waitUntil { previous.isRestarting }
        // Add M2 during the restart/reconnect gap, then remove M2 before the new session finishes connecting.
        let target = try #require(restart.current)
        target.submit(text: "Added M2")
        #expect(target.queuedMessages == [[.text("Added M2")], [.text("Paused M1")]])
        _ = target.removeQueuedMessage(at: 0, .undelivered)
        #expect(target.queuedMessages == [[.text("Paused M1")]])

        try await waitUntil { restart.current !== previous && restart.current?.isReady == true }
        let resumed = try #require(restart.current)
        await drainMainActor()
        #expect(!resumed.isWorking)
        #expect(resumed.queuedMessages == [[.text("Paused M1")]])
    }

    @Test(.hangGuard) func stopAddTwoAndRemoveFirstDuringFolderRestartSendsSecondWhilePausedStaysPaused() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow))
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        previous.submit(text: "Long turn")
        try await waitUntil { restart.isStreaming }
        previous.submit(text: "Paused M1")
        restart.addFolder()
        previous.interrupt()

        try await waitUntil { previous.isRestarting }
        let target = try #require(restart.current)
        target.submit(text: "Added M2")
        target.submit(text: "Added M3")
        #expect(target.queuedMessages == [[.text("Added M2")], [.text("Added M3")], [.text("Paused M1")]])
        _ = target.removeQueuedMessage(at: 0, .undelivered)
        #expect(target.queuedMessages == [[.text("Added M3")], [.text("Paused M1")]])

        try await waitUntil { restart.current !== previous && restart.current?.isWorking == true }
        let resumed = try #require(restart.current)
        #expect(restart.shows("Added M3"))
        #expect(resumed.queuedMessages == [[.text("Paused M1")]])
    }

    @Test(.hangGuard) func crashMidTurnDoesNotPauseQueuedMessageOnReconnect() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow))
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        previous.submit(text: "Long turn")
        try await waitUntil { restart.isStreaming }
        previous.submit(text: "Waiting behind crash")
        #expect(previous.queuedMessages == [[.text("Waiting behind crash")]])

        previous.client.simulateExit(status: 1, stderr: "agy crashed mid-turn")
        #expect(previous.hasExited)
        #expect(previous.queuedMessages == [[.text("Waiting behind crash")]])

        AgentLauncher.relaunchHeadless(task: restart.task, tab: restart.tab)
        try await waitUntil { restart.current !== previous && restart.current?.isWorking == true }
        #expect(restart.shows("Waiting behind crash"))
        #expect(restart.current?.queuedMessages.isEmpty == true)
    }

    @Test(.hangGuard) func reconnectAfterRejectedFolderChangeSendsSendNowQueueAsOneTurn() async throws {
        let restart = try ReopenedTab(knobs: FakeACPKnobs(scenario: .slow), failingMethods: ["session/load"])
        defer { restart.cleanUp() }
        let previous = restart.session
        try await waitUntil { previous.isReady }
        let sessionID = try #require(previous.sessionID)
        previous.submit(text: "Long turn")
        try await waitUntil { restart.isStreaming }
        previous.submit(text: "First part")
        previous.submit(text: "Second part")
        restart.addFolder()
        previous.sendNow(appending: [])

        // Folder-change restart fails on session/load before becoming ready.
        try await waitUntil { restart.current !== previous && restart.hasSettled }
        let rejected = try #require(restart.current)
        #expect(rejected.hasExited)
        #expect(rejected.queuedMessages == [[.text("First part")], [.text("Second part")]])

        // Next reconnect succeeds: record prompts sent to the reconnected process.
        var sentPrompts: [String] = []
        let seeded = FakeACPServer.SeededSession(
            id: sessionID,
            cwd: restart.tab.workingDirectoryPath ?? "/tmp",
            history: [.init(userText: "Long turn", assistantText: "Stopped")]
        )
        var server = FakeACPServer(knobs: FakeACPKnobs(scenario: .default), seededSessions: [seeded])
        ACPClient.debugClientFactory = {
            var clientBox: ACPClient?
            let client = ACPClient { line in
                if case .serverRequest(_, let method, let params)? = ACPRPC.decode(line: line),
                   method == "session/prompt",
                   let text = params["prompt"]?.arrayValue?.first?["text"]?.stringValue {
                    sentPrompts.append(text)
                }
                let out = server.handle(line: line)
                Task { @MainActor in
                    for reply in out { clientBox?.receive(line: reply) }
                }
                return true
            }
            clientBox = client
            return client
        }

        AgentLauncher.relaunchHeadless(task: restart.task, tab: restart.tab)
        try await waitUntil { restart.current !== rejected && sentPrompts.count == 1 && restart.current?.isWorking == false }
        #expect(sentPrompts == ["First part\n\nSecond part"])
        #expect(restart.current?.queuedMessages.isEmpty == true)
    }

    @Test(.hangGuard) func serverWithoutLoadOrResumeRefusesFolderChangeAndRefreshWithoutStopping() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "plume-agy-noreopen-\(UUID().uuidString)")
        let extraFolder = folder.appending(path: "extra")
        try FileManager.default.createDirectory(at: extraFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        tab.provider = .antigravity
        tab.transport = .headless
        tab.workingDirectoryPath = folder.path

        let previousFactory = ACPClient.debugClientFactory
        var launchCount = 0
        ACPClient.debugClientFactory = {
            launchCount += 1
            var clientBox: ACPClient?
            let client = ACPClient { line in
                guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                let reply: String
                switch method {
                case "initialize":
                    reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "protocolVersion": .number(1),
                        "agentCapabilities": .object([
                            "loadSession": .bool(false),
                            "sessionCapabilities": .object([:])
                        ])
                    ]))!
                case "session/new":
                    reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "sessionId": .string("sess_noreopen")
                    ]))!
                case "session/prompt":
                    reply = ACPRPC.encodeResponse(id: id, result: .object([
                        "stopReason": .string("end_turn")
                    ]))!
                default:
                    reply = ACPRPC.encodeResponse(id: id, result: .object([:]))!
                }
                Task { @MainActor in clientBox?.receive(line: reply) }
                return true
            }
            clientBox = client
            return client
        }
        defer {
            ACPClient.debugClientFactory = previousFactory
            AgentSessionManager.shared.closeSession(for: tab.id)
            AntigravityItemStore.shared.forget(tabID: tab.id)
            AntigravityCatalogStore.shared.forget(tabID: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
            TabDirectoryStore.shared.forget(tabID: tab.id)
        }

        AgentLauncher.launch(blocks: [], task: task, tab: tab, resumeSessionID: nil)
        let session = try #require(AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession)
        try await waitUntil { session.isReady }

        // Use the conversation so restarting would lose it.
        session.submit(text: "Working chat message")
        try await waitUntil { !session.isWorking && !session.isConversationUnused }
        #expect(launchCount == 1)

        // 1. Folder change refuses permanently without stopping the live process or leaving a retry loop.
        _ = await AdditionalDirectoryStore.add([extraFolder.path], to: tab)
        #expect(session.restartRefusal == .cannotReopenConversation)
        #expect(!session.hasExited)
        #expect(!session.isRestarting)
        #expect(!session.isRestartPending)
        #expect(launchCount == 1)
        #expect(AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession === session)

        // Unapplied folder remains pending in info pane rows.
        let rows = ChatTabView.antigravityFolderRowsInput(
            session: session,
            workingDirectory: folder.path,
            added: tab.additionalDirectories
        ).rows()
        #expect(rows.first { $0.path == extraFolder.path }?.pending == .addsAfterTurn)

        // A later turn completes without triggering an infinite retry loop.
        session.dismissRestartRefusal()
        session.submit(text: "Another turn")
        try await waitUntil { !session.isWorking }
        await drainMainActor()
        #expect(session.restartRefusal == nil)
        #expect(launchCount == 1)

        // 2. Refresh Conversation also refuses without killing the live process.
        AgentLauncher.refresh(task: task, tab: tab)
        #expect(session.restartRefusal == .cannotReopenConversation)
        #expect(!session.hasExited)
        #expect(!session.isRestarting)
        #expect(launchCount == 1)

        // 3. Permanent refusal cancels any pending restart, auto-flushing a queued
        // follow-up without wiping the refusal toast until the user explicitly sends.
        session.dismissRestartRefusal()
        session.restartWhenIdle { false }
        #expect(session.isRestartPending)
        session.requeue([QueuedMessage(parts: [.user([.text("Queued follow-up")])])])
        AgentLauncher.refresh(task: task, tab: tab)
        #expect(!session.isRestartPending)
        #expect(session.restartRefusal == .cannotReopenConversation)
        try await waitUntil { !session.isWorking && session.queuedMessages.isEmpty }
        #expect(session.restartRefusal == .cannotReopenConversation)

        // Explicit user submit clears the refusal toast.
        session.submit(text: "Explicit follow-up")
        #expect(session.restartRefusal == nil)
        try await waitUntil { !session.isWorking }
    }

    @Test(.hangGuard) func defaultModeSurvivesEarlyDeathAndSetsNonPlanReturnModeOnNewSessionFallback() async throws {
        // 1. Process death while applyModeID is in flight must not revert currentModePreset to "default".
        do {
            @MainActor final class DieOnSetModeTransport {
                weak var client: ACPClient?
                var sawSetMode = false

                func write(_ line: String) -> Bool {
                    guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else { return true }
                    switch method {
                    case "initialize":
                        let reply = ACPRPC.encodeResponse(id: id, result: .object([
                            "protocolVersion": .number(1),
                            "agentCapabilities": .object(["loadSession": .bool(true)])
                        ]))!
                        Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    case "session/new":
                        let reply = ACPRPC.encodeResponse(id: id, result: .object([
                            "sessionId": .string("sess_early_death"),
                            "configOptions": .array([
                                .object([
                                    "id": .string("mode"),
                                    "category": .string("mode"),
                                    "currentValue": .string("default"),
                                    "options": .array([
                                        .object(["value": .string("default"), "name": .string("Default")]),
                                        .object(["value": .string("plan"), "name": .string("Plan")]),
                                        .object(["value": .string("accept-edits"), "name": .string("Accept Edits")])
                                    ])
                                ])
                            ])
                        ]))!
                        Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    case "session/set_config_option", "session/set_mode":
                        sawSetMode = true
                        Task { @MainActor [weak self] in
                            self?.client?.simulateExit(status: 1, stderr: "process died during set_mode")
                        }
                    default:
                        break
                    }
                    return true
                }
            }

            let transport = DieOnSetModeTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(workingDirectory: "/tmp/early-death", modeID: "plan")
            try await waitUntil { transport.sawSetMode && session.hasExited }
            await drainMainActor()
            #expect(session.currentModePreset?.id == "plan")
        }

        // 2. Falling back from session/load to session/new applies replacementSettings.modeID
        // and records requestedNonPlanModeID so approving a later plan returns to it.
        do {
            @MainActor final class FallbackModeTransport {
                weak var client: ACPClient?
                var setModeValues: [String] = []

                func write(_ line: String) -> Bool {
                    guard case .serverRequest(let id, let method, let params)? = ACPRPC.decode(line: line) else { return true }
                    switch method {
                    case "initialize":
                        let reply = ACPRPC.encodeResponse(id: id, result: .object([
                            "protocolVersion": .number(1),
                            "agentCapabilities": .object(["loadSession": .bool(true)])
                        ]))!
                        Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    case "session/load":
                        let err = ACPRPC.encodeError(id: id, code: -32602, message: "Session not found")!
                        Task { @MainActor [weak self] in self?.client?.receive(line: err) }
                    case "session/new":
                        let reply = ACPRPC.encodeResponse(id: id, result: .object([
                            "sessionId": .string("sess_fallback"),
                            "configOptions": .array([
                                .object([
                                    "id": .string("mode"),
                                    "category": .string("mode"),
                                    "currentValue": .string("default"),
                                    "options": .array([
                                        .object(["value": .string("default"), "name": .string("Default")]),
                                        .object(["value": .string("plan"), "name": .string("Plan")]),
                                        .object(["value": .string("accept-edits"), "name": .string("Accept Edits")])
                                    ])
                                ])
                            ])
                        ]))!
                        Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    case "session/set_config_option":
                        if let value = params["value"]?.stringValue { setModeValues.append(value) }
                        let reply = ACPRPC.encodeResponse(id: id, result: .object([:]))!
                        Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    default:
                        let reply = ACPRPC.encodeResponse(id: id, result: .object([:]))!
                        Task { @MainActor [weak self] in self?.client?.receive(line: reply) }
                    }
                    return true
                }
            }

            let transport = FallbackModeTransport()
            let client = ACPClient { transport.write($0) }
            transport.client = client
            let session = AntigravitySession(
                tabID: UUID(),
                taskID: UUID(),
                client: client,
                itemStore: AntigravityItemStore(),
                catalogStore: AntigravityCatalogStore()
            )
            defer { cleanup(session) }

            session.start(
                workingDirectory: "/tmp/fallback-mode",
                resumeSessionID: "sess_gone",
                modeID: nil,
                keepsConversation: false,
                replacementSettings: .init(model: nil, modeID: "accept-edits", effort: nil)
            )
            try await waitUntil { session.isReady }
            #expect(session.currentModePreset?.id == "accept-edits")

            // Switch to plan, receive a plan approval request, and approve it -> returns to accept-edits.
            session.setPermissionPreset(.antigravityPlan)
            try await waitUntil { transport.setModeValues == ["accept-edits", "plan"] }
            client.receive(line: ACPRPC.encodeRequest(
                id: .string("plan_req"),
                method: "session/request_permission",
                params: .object([
                    "sessionId": .string("sess_fallback"),
                    "toolCall": .object([
                        "toolCallId": .string("c_plan"),
                        "name": .string("ExitPlanMode"),
                        "rawInput": .object(["plan": .string("# Plan")])
                    ]),
                    "options": .array([.object(["optionId": .string("allow_once"), "name": .string("Approve"), "kind": .string("allow_once")])])
                ])
            )!)
            try await waitUntil { session.pendingPermissions.count == 1 }
            session.approvePlan(try #require(session.pendingPermissions.first))
            try await waitUntil { transport.setModeValues == ["accept-edits", "plan", "accept-edits"] }
            #expect(session.currentModePreset?.id == "accept-edits")
        }
    }

    @Test(.hangGuard) func emptyChatViewShowsQueuedMessageAfterEmptyReload() async throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        tab.provider = .antigravity
        tab.transport = .headless
        tab.agentSessionID = "sess_empty_reload"

        let client = FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .slow))
        let previousFactory = ACPClient.debugClientFactory
        ACPClient.debugClientFactory = { client }
        defer {
            ACPClient.debugClientFactory = previousFactory
            AgentSessionManager.shared.closeSession(for: tab.id)
            AntigravityItemStore.shared.forget(tabID: tab.id)
            AntigravityCatalogStore.shared.forget(tabID: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
            TabDirectoryStore.shared.forget(tabID: tab.id)
        }

        let session = try #require(
            AgentSessionManager.shared.session(for: tab.id, taskID: task.id, provider: .antigravity) as? AntigravitySession
        )
        session.submit(text: "Queued after empty reload")
        #expect(AntigravityItemStore.shared.transcript(forTab: tab.id) == nil)

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: 500),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil }
        window.contentView = NSHostingView(
            rootView: ChatTabView(task: task, tab: tab, isVisible: true, isFocused: true)
                .modelContainer(container)
                .environment(\.theme, Snapshot.fixedTheme(.light))
        )

        let deadline = ContinuousClock.now + .seconds(5)
        var found = false
        while ContinuousClock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if ControlRegistry.shared.entries(id: AccessibilityID.queuedMessage)
                .map(\.entry)
                .contains(where: { $0.window === window && $0.label == "Queued after empty reload" }) {
                found = true
                break
            }
            try await Task.sleep(for: .milliseconds(16))
        }
        if !found {
            let ids = ControlRegistry.shared.entries()
                .map(\.entry)
                .filter { $0.window === window }
                .map { "\($0.id)(\($0.label ?? ""))" }
            Issue.record("Queued chip not found in empty chat view; registered IDs: \(ids)")
        }
    }

    /// A live tab whose first process uses `knobs`, and whose later ones share
    /// its conversations but reject `failingMethods`.
    @MainActor private final class ReopenedTab {
        let task: WorkTask
        let tab: TaskTab
        let session: AntigravitySession
        private let context: ModelContext
        private let folder: URL
        private let previousFactory = ACPClient.debugClientFactory

        init(knobs: FakeACPKnobs, failingMethods: Set<String> = []) throws {
            folder = FileManager.default.temporaryDirectory
                .appending(path: "plume-agy-restart-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            context = ModelContext(try ModelContainer(
                for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            ))
            task = TaskStore.createTask(in: context, siblings: [])
            tab = try #require(task.tabs.first)
            tab.provider = .antigravity
            tab.transport = .headless
            tab.workingDirectoryPath = folder.path

            ACPClient.debugClientFactory = { FakeACPBackend.makeClient(knobs: knobs) }
            AgentLauncher.launch(blocks: [], task: task, tab: tab, resumeSessionID: nil)
            session = try #require(
                AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession
            )
            var laterKnobs = knobs
            laterKnobs.failingMethods = failingMethods
            let seeded = FakeACPServer.SeededSession(
                id: "sess_fake_1",
                cwd: folder.path,
                history: [.init(userText: "Long turn", assistantText: "Stopped")]
            )
            ACPClient.debugClientFactory = {
                FakeACPBackend.makeClient(knobs: laterKnobs, seededSessions: [seeded])
            }
        }

        var current: AntigravitySession? {
            AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession
        }

        var hasSettled: Bool { current?.isReady == true || current?.hasExited == true }

        /// Reopens the tab's conversation with no session left to inherit from.
        func launchAgain() {
            AgentSessionManager.shared.closeSession(for: tab.id)
            AgentLauncher.launch(blocks: [], task: task, tab: tab, resumeSessionID: tab.agentSessionID)
        }

        @discardableResult
        func addFolder() -> String {
            let extra = folder.appending(path: "extra").path
            tab.additionalDirectories = [extra]
            session.restartWhenIdle { [task, tab] in
                AgentLauncher.restartHeadless(task: task, tab: tab) == .restarting
            }
            return extra
        }

        var isStreaming: Bool {
            AntigravityItemStore.shared.transcript(forTab: tab.id)?.messages.contains { $0.role == .assistant } == true
        }

        func shows(_ text: String) -> Bool {
            AntigravityItemStore.shared.transcript(forTab: tab.id)?.messages.contains {
                $0.role == .user && $0.blocks == [.markdown(text)]
            } == true
        }

        func cleanUp() {
            ACPClient.debugClientFactory = previousFactory
            AgentSessionManager.shared.closeSession(for: tab.id)
            AntigravityItemStore.shared.forget(tabID: tab.id)
            AntigravityCatalogStore.shared.forget(tabID: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
            TabDirectoryStore.shared.forget(tabID: tab.id)
            TitleStore.shared.beginNewConversation(forTab: tab.id)
            DraftStore.shared.setDraft("", forTab: tab.id)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func drainMainActor() async {
        for _ in 0..<10 {
            await Task.yield()
        }
    }

    /// Polls with no deadline: several conditions read plain test state that
    /// observation cannot see, and a loaded run can starve any fixed budget.
    private func waitUntil(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
