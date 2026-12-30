import Foundation
import Observation
import SwiftData
import Testing
@testable import Plume

@MainActor
struct AntigravityChildSessionTests {
    private func makeSession(
        knobs: FakeACPKnobs = FakeACPKnobs(scenario: .default),
        client: ACPClient? = nil
    ) -> (AntigravitySession, AntigravityItemStore) {
        let store = AntigravityItemStore()
        let catalogStore = AntigravityCatalogStore()
        let client = client ?? FakeACPBackend.makeClient(knobs: knobs)
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: client,
            itemStore: store,
            catalogStore: catalogStore
        )
        return (session, store)
    }

    private func cleanup(_ session: AntigravitySession) {
        session.stop()
        session.itemStore.forget(tabID: session.tabID)
        session.catalogStore.forget(tabID: session.tabID)
        StatusEngine.shared.forget(tabID: session.tabID, taskID: session.taskID)
        TabDirectoryStore.shared.forget(tabID: session.tabID)
        TitleStore.shared.beginNewConversation(forTab: session.tabID)
    }

    @Observable final class Outcomes {
        var values: [AgentTurnOutcome] = []
    }

    // MARK: - Stopping a turn

    @Test func stoppingATurnHoldsWhatNobodyAskedForInTheQueue() async throws {
        let (session, _) = makeSession(knobs: FakeACPKnobs(scenario: .permissions))
        defer { cleanup(session) }
        let alert = HostMessage(display: [.text("shown")], wire: [.text("ALERT")], origin: .outsideNotes([]))
        let brief = HostMessage(display: [.text("shown")], wire: [.text("BRIEF")], origin: .fromParent(text: "BRIEF"))
        var returned: [HostMessage] = []
        session.onHostMessagesReturned = { messages, _ in returned += messages }
        session.start(workingDirectory: "/tmp/stop-queue")
        await waitForObservedCondition { session.isReady }
        session.submit(text: "Run tests")
        await waitForObservedCondition { !session.pendingPermissions.isEmpty }
        session.submit(QueuedMessage(parts: [.host(alert)]))
        session.submit(QueuedMessage(parts: [.host(brief)]))

        session.interrupt()
        await waitForObservedCondition { !session.isWorking }

        #expect(returned == [alert])
        #expect(session.queue.map(\.parts) == [[.host(brief)]])
    }

    // MARK: - A parent's message its child never got

    enum Failure: String, CaseIterable { case handshake, exit, prompt }

    /// A client whose server is ready but takes no prompt.
    private func clientRefusingPrompts() -> ACPClient {
        final class Server {
            var fake = FakeACPServer(knobs: .init())
            weak var client: ACPClient?
        }
        let server = Server()
        let client = ACPClient { line in
            guard !line.contains("session\\/prompt"), !line.contains("session/prompt") else { return false }
            Task { @MainActor in
                for reply in server.fake.handle(line: line) { server.client?.receive(line: reply) }
            }
            return true
        }
        server.client = client
        return client
    }

    /// The note the parent holds once `change` ran on a child whose queue has
    /// the parent's message.
    private func parentsNote(
        client: ACPClient? = nil, after change: (AntigravitySession, TaskTab) async throws -> Void
    ) async throws -> String {
        let context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let parentSession = HeadlessSession(tabID: parent.id, taskID: task.id)
        let (childSession, _) = makeSession(client: client)
        ChildSessionCoordinator.shared.attach(to: parentSession, task: task, tab: parent)
        ChildSessionCoordinator.shared.attach(to: childSession, tab: child)
        defer {
            cleanup(childSession)
            ChildSessionCoordinator.shared.tabForgotten(child.id)
            ChildSessionCoordinator.shared.tabForgotten(parent.id)
        }
        childSession.submit(QueuedMessage(parts: [.host(
            HostMessage(display: [.text("Run the tests")], wire: [.text("framed")], origin: .fromParent(text: "Run the tests"))
        )]))
        try await change(childSession, child)
        return try #require(parentSession.userMessagePreamble?()?.wire.plainText)
    }

    @Test(arguments: Failure.allCases)
    func aFailedDeliveryIsNotReportedAsARemoval(failure: Failure) async throws {
        let client = switch failure {
        case .handshake: FakeACPBackend.makeClient(knobs: .init(failingMethods: ["initialize"]))
        case .exit: FakeACPBackend.makeClient(knobs: .init())
        case .prompt: clientRefusingPrompts()
        }
        let note = try await parentsNote(client: client) { session, _ in
            switch failure {
            case .handshake:
                session.start(workingDirectory: "/tmp/undelivered")
            case .exit:
                session.failBeforeLaunch(status: 1, stderr: "gone")
            case .prompt:
                session.start(workingDirectory: "/tmp/undelivered")
            }
            await waitForObservedCondition { session.lastError != nil && !session.isWorking }
        }
        #expect(note.contains("could not be delivered") && note.contains("has not read it"))
        #expect(note.contains("Run the tests"))
        #expect(!note.contains("The user") && !note.contains("Don't send it again"))
    }

    @Test func aMessageSendNowDropsIsNotReportedAsARemoval() async throws {
        let note = try await parentsNote { session, _ in session.removeQueuedMessage(at: 0, .undelivered) }
        #expect(note.contains("could not be delivered") && !note.contains("The user"))
    }

    @Test func closingAChildTellsTheParentOnce() async throws {
        let note = try await parentsNote { _, tab in
            let live = AgentSessionManager.shared.session(for: tab.id, taskID: UUID(), provider: .antigravity)
            let session = try #require(live as? AntigravitySession)
            ChildSessionCoordinator.shared.attach(to: session, tab: tab)
            session.submit(QueuedMessage(parts: [.host(
                HostMessage(display: [.text("Run the tests")], wire: [.text("framed")], origin: .fromParent(text: "Fix the build"))
            )]))
            TaskStore.closeTab(tab, in: try #require(tab.modelContext))
        }
        #expect(note.contains("The user closed the session") && note.contains("Fix the build"))
        #expect(!note.contains("could not be delivered"))
    }

    @Test func aMessageTheUserRemovesIsReportedAsARemoval() async throws {
        let note = try await parentsNote { session, _ in session.removeQueuedMessage(at: 0) }
        #expect(note.contains("The user removed your message to the session"))
        #expect(note.contains("before its agent read it: \"Run the tests\" Don't send it again unless the user asks you to."))
    }

    // MARK: - Provider Capabilities & Request Validation

    @Test func startSessionRequestAcceptsAntigravityAndRejectsForkAndPermissionMode() throws {
        let base: [String: JSONValue] = [
            "title": .string("Review UI"),
            "prompt": .string("Check layout"),
            "initiation": .string("user_asked"),
            "provider": .string("antigravity")
        ]
        var validArgs = base
        validArgs["model"] = .string("gemini-helium")
        validArgs["effort"] = .string("xhigh")
        let valid = try StartSessionRequest.parse(validArgs).get()
        #expect(valid.provider == .antigravity)
        #expect(valid.model?.id == "gemini-helium")
        #expect(valid.effort == .xhigh)

        var forkArgs = base
        forkArgs["context"] = .string("fork")
        guard case .failure(.invalid(let forkError)) = StartSessionRequest.parse(forkArgs) else {
            Issue.record("expected Antigravity fork to be refused")
            return
        }
        #expect(forkError == StartSessionRequest.forkRefusalError(for: .antigravity))

        var permArgs = base
        permArgs["permission_mode"] = .string("plan")
        guard case .failure(.invalid) = StartSessionRequest.parse(permArgs) else {
            Issue.record("expected Antigravity permission_mode to be refused")
            return
        }

        var badProvider = base
        badProvider["provider"] = .string("other")
        guard case .failure(.invalid(let providerError)) = StartSessionRequest.parse(badProvider) else {
            Issue.record("expected unknown provider to be refused")
            return
        }
        #expect(providerError == "provider must be claude-code, codex, or antigravity")
    }

    // MARK: - ACPRPC Eager MCP Servers

    @Test func acprpcEncodesEagerMcpServersAndPreservesSystemPrompt() {
        let mcpConfig: JSONValue = .object([
            "type": .string("http"),
            "name": .string("plume"),
            "url": .string("http://127.0.0.1:12345/mcp")
        ])

        let newParams = ACPRPC.sessionNewParams(
            cwd: "/tmp/repo",
            mcpServers: [mcpConfig],
            systemPromptAppend: "Follow Plume rules.",
            eagerMcpServers: ["plume"]
        )
        #expect(newParams["mcpServers"] == .array([mcpConfig]))
        #expect(newParams["_meta"]?["antigravity"]?["systemPrompt"]?["append"] == .string("Follow Plume rules."))
        #expect(newParams["_meta"]?["antigravity"]?["eagerMcpServers"] == .array([.string("plume")]))

        let loadParams = ACPRPC.sessionLoadParams(
            sessionID: "sess_1",
            cwd: "/tmp/repo",
            mcpServers: [mcpConfig],
            eagerMcpServers: ["plume"]
        )
        #expect(loadParams["mcpServers"] == .array([mcpConfig]))
        #expect(loadParams["_meta"]?["antigravity"]?["eagerMcpServers"] == .array([.string("plume")]))

        let resumeParams = ACPRPC.sessionResumeParams(
            sessionID: "sess_1",
            cwd: "/tmp/repo",
            mcpServers: [mcpConfig],
            eagerMcpServers: ["plume"]
        )
        #expect(resumeParams["mcpServers"] == .array([mcpConfig]))
        #expect(resumeParams["_meta"]?["antigravity"]?["eagerMcpServers"] == .array([.string("plume")]))
    }

    // MARK: - Host Message Lifecycle

    @Test func parentBriefLifecycleFiresWrittenAndTurnFinished() async throws {
        let (session, _) = makeSession()
        defer { cleanup(session) }

        var written: [[HostMessage]] = []
        let outcomes = Outcomes()
        session.onHostMessagesWritten = { written.append($0) }
        session.onTurnFinished = { outcomes.values.append($0) }

        let opening = HostMessage(
            display: [.text("Investigate bug")],
            wire: [.text("Task:\nInvestigate bug")],
            origin: .fromParent(text: "Investigate bug")
        )
        session.start(workingDirectory: "/tmp/ag-child")
        let delivery = session.submit(QueuedMessage(parts: [.host(opening)]))
        #expect(delivery == .queued)
        #expect(session.hasPendingParentBrief)
        #expect(session.workingSince != nil)

        await waitForObservedCondition { session.isReady }
        await waitForObservedCondition { !outcomes.values.isEmpty }

        #expect(written == [[opening]])
        let outcome = try #require(outcomes.values.first)
        #expect(outcome.isHostDriven)
        #expect(outcome.isParentDriven)
        #expect(!outcome.isError)
        #expect(!outcome.wasInterrupted)
        #expect(!outcome.exitedMidTurn)
        #expect(outcome.text?.isEmpty == false)
        #expect(outcome.replyID != nil)
    }

    @Test func userMessageAttachesPreambleWithoutMarkingHostDriven() async throws {
        let (session, _) = makeSession()
        defer { cleanup(session) }

        let preamble = HostMessage(
            display: [.text("Child note")],
            wire: [.text("<system-reminder>\nChild finished\n</system-reminder>")],
            origin: .preamble(.init(held: [], waking: []))
        )
        var preambleProvided = false
        var written: [[HostMessage]] = []
        let outcomes = Outcomes()

        session.userMessagePreamble = {
            defer { preambleProvided = true }
            return preambleProvided ? nil : preamble
        }
        session.onHostMessagesWritten = { written.append($0) }
        session.onTurnFinished = { outcomes.values.append($0) }

        session.start(workingDirectory: "/tmp/ag-parent")
        await waitForObservedCondition { session.isReady }

        _ = session.submit(blocks: [.text("Continue")])
        await waitForObservedCondition { !outcomes.values.isEmpty }

        #expect(written == [[preamble]])
        let outcome = try #require(outcomes.values.first)
        #expect(!outcome.isHostDriven)
        #expect(!outcome.isParentDriven)
    }

    @Test func plumesOwnWordsCarryNoPreamble() async {
        let (session, _) = makeSession()
        defer { cleanup(session) }
        var asked = 0
        let outcomes = Outcomes()
        session.userMessagePreamble = {
            asked += 1
            return nil
        }
        session.onTurnFinished = { outcomes.values.append($0) }
        session.start(workingDirectory: "/tmp/ag-parent")
        await waitForObservedCondition { session.isReady }

        _ = session.submit(QueuedMessage(parts: [.plume([.text("Continue")])]))
        await waitForObservedCondition { !outcomes.values.isEmpty }
        #expect(asked == 0)
    }

    @Test func removingQueuedMessageAndStopReturnUnsentHostMessages() {
        let (session, _) = makeSession()
        var returned: [[HostMessage]] = []
        session.onHostMessagesReturned = { messages, _ in returned.append(messages) }

        let first = HostMessage(display: [.text("One")], wire: [.text("One")], origin: .fromParent(text: "One"))
        let second = HostMessage(display: [.text("Two")], wire: [.text("Two")], origin: .fromParent(text: "Two"))

        _ = session.submit(QueuedMessage(parts: [.host(first)]))
        _ = session.submit(QueuedMessage(parts: [.host(second)]))
        #expect(session.unreadHostMessages == [first, second])

        session.removeQueuedMessage(at: 0)
        #expect(returned == [[first]])
        #expect(session.unreadHostMessages == [second])

        session.stop()
        #expect(returned == [[first], [second]])
        #expect(session.unreadHostMessages.isEmpty)
    }

    // MARK: - Cross-Provider Coordinator Attachment

    @Test func coordinatorAttachesMCPServerAndInstructionsToAntigravityTabs() async throws {
        let context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        let task = WorkTask(title: "Cross-provider", orderIndex: 0)
        context.insert(task)
        let parent = TaskTab(kind: .agent, orderIndex: 0, task: task)
        parent.provider = .antigravity
        parent.transport = .headless
        let child = TaskTab(kind: .agent, orderIndex: 1, task: task)
        child.provider = .antigravity
        child.transport = .headless
        child.parentTabIDRaw = parent.id.uuidString
        context.insert(parent)
        context.insert(child)
        try context.save()

        let (parentSession, _) = makeSession()
        let (childSession, _) = makeSession()
        defer {
            cleanup(parentSession)
            cleanup(childSession)
        }

        ChildSessionCoordinator.shared.attach(to: parentSession, tab: parent)
        ChildSessionCoordinator.shared.attach(to: childSession, tab: child)

        func listedToolNames(_ server: PlumeMCPServer) async -> [String] {
            let reply = await server.handle(.object([
                "jsonrpc": .string("2.0"),
                "id": .number(1),
                "method": .string("tools/list")
            ]))
            return reply?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
        }

        let parentServer = try #require(parentSession.mcpServer)
        let childServer = try #require(childSession.mcpServer)
        #expect(await listedToolNames(parentServer) == PlumeMCPTool.allCases.map(\.rawValue))
        #expect(await listedToolNames(childServer) == PlumeMCPTool.allCases.map(\.rawValue))
        #expect(PlumeMCPServer.Role.subagent(parentID: parent.id.uuidString).tools == [.sendMessage])
        #expect(parentSession.childSessionInstructions?.contains("start_session") == true)
        #expect(parentSession.childSessionInstructions?.contains("ToolSearch") == false)
        #expect(childSession.childSessionInstructions?.contains(parent.id.uuidString) == true)
        #expect(parentSession.userMessagePreamble != nil)
        #expect(parentSession.onHostMessagesWritten != nil)
        #expect(parentSession.onTurnFinished != nil)
        #expect(parentSession.onHostMessagesReturned != nil)

        // Cross-provider Plume subagent backed by Antigravity attaches with `.subagent` role
        // and surfaces its AntigravityItemStore transcript through AntigravitySubagentStore.shared.
        let subagentTab = PlumeSubagentStore.shared.add(to: parent, provider: .antigravity)
        defer {
            PlumeSubagentStore.shared.forget(subagentTab)
            AntigravityItemStore.shared.forget(tabID: subagentTab.id)
        }
        let subagentSession = AntigravitySession(
            tabID: subagentTab.id,
            taskID: task.id,
            client: ACPClient { _ in true },
            itemStore: AntigravityItemStore.shared,
            catalogStore: AntigravityCatalogStore(),
            subagentStore: AntigravitySubagentStore()
        )
        defer { cleanup(subagentSession) }
        ChildSessionCoordinator.shared.attach(to: subagentSession, tab: subagentTab)
        let subagentServer = try #require(subagentSession.mcpServer)
        #expect(await listedToolNames(subagentServer) == [PlumeMCPTool.sendMessage.rawValue])
        #expect(subagentSession.childSessionInstructions?.contains("cannot start sessions") == true)

        AntigravityItemStore.shared.recordUserMessage(tabID: subagentTab.id, blocks: [.text("Check subagent")])
        let surfaced = AntigravitySubagentStore.shared.subagents(forTab: parent.id)
        let matching = try #require(surfaced.first(where: { $0.id == subagentTab.id.uuidString }))
        #expect(matching.provider == .antigravity)
        #expect(matching.transcript.messages.count == 1)
    }
}
