import Foundation
import SwiftData
import Testing
@testable import Plume

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

/// The Codex tools for `plume agent` and `plume quota watch` answer as the
/// commands do, for the tab they were called from. Outside Full Access each
/// call waits for the user, as the sandboxed command would.
@MainActor
struct CodexAgentToolsTests {
    private let context: ModelContext
    private let coordinator = ChildSessionCoordinator(scheduleCheck: { _, _ in {} })
    private let handler = CLICommandHandler()

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        handler.modelContext = context
        handler.agentCoordinator = coordinator
        handler.quotaWatches = QuotaWatchCoordinator()
    }

    private final class Lines { var all: [String] = [] }

    /// An open agent tab in a task of its own, its session writing to `lines`.
    private func agent(_ name: String, provider: AgentProviderKind = .claudeCode, lines: Lines = Lines()) throws -> TaskTab {
        let task = TaskStore.createTask(in: context, title: "Task of \(name)", siblings: [])
        let tab = try #require(task.tabs.first)
        tab.title = name
        tab.provider = provider
        tab.transport = .headless
        try context.save()
        if provider == .claudeCode {
            let session = try #require(AgentSessionManager.shared.session(for: tab.id, taskID: task.id) as? HeadlessSession)
            session.debugLineSink = { lines.all.append($0) }
            coordinator.attach(to: session, task: task, tab: tab)
        }
        return tab
    }

    private func forget(_ tabs: TaskTab...) {
        for tab in tabs {
            _ = AgentSessionManager.shared.detachSession(for: tab.id)
            coordinator.tabForgotten(tab.id)
            if let task = tab.task { StatusEngine.shared.forget(tabID: tab.id, taskID: task.id) }
        }
    }

    private func tools(_ tab: TaskTab) -> CodexAgentTools { CodexAgentTools(tab: tab, handler: handler) }

    private func refusal(_ result: Result<CodexAgentTools.Call, CodexAgentTools.Refusal>) -> String? {
        if case .failure(let refusal) = result { refusal.message } else { nil }
    }

    // MARK: - Definitions

    @Test func aTabGetsAllFourAndASubagentOnlyWhatItsCommandsAllow() throws {
        let tab = try agent("Cody", provider: .codex)
        defer { forget(tab) }
        #expect(tools(tab).definitions.compactMap { $0["name"]?.stringValue } == [
            "plume_list_agents", "plume_message_agent", "plume_watch_quota", "plume_unwatch_quota"
        ])
        let message = try #require(tools(tab).definitions.first { $0["name"] == .string("plume_message_agent") })
        #expect(message["inputSchema"]?["required"] == .array([.string("to"), .string("text")]))

        let subagent = PlumeSubagentStore.shared.add(to: tab, provider: .codex)
        defer { PlumeSubagentStore.shared.forget(subagent) }
        #expect(tools(subagent).definitions.compactMap { $0["name"]?.stringValue } == ["plume_list_agents", "plume_message_agent"])
        for tool in [CodexAgentTool.watchQuota, .unwatchQuota] {
            #expect(refusal(tools(subagent).parse(tool, nil)) == QuotaWatchCommand.subagentRefusal)
        }
    }

    @Test func noOtherProviderGetsThem() {
        #expect(!PlumeMCPTool.allCases.contains { CodexAgentTool(rawValue: $0.codexName) != nil })
    }

    // MARK: - Arguments

    @Test func argumentsParseAsTheCommandsDo() throws {
        let tab = try agent("Cody", provider: .codex)
        defer { forget(tab) }
        let tools = tools(tab)
        #expect(tools.parse(.listAgents, nil) == .success(.list))
        #expect(tools.parse(.messageAgent, json(#"{"to": " Ben ", "text": "\nHi\n"}"#)) == .success(.message(to: "Ben", text: "Hi", quiet: false)))
        #expect(tools.parse(.messageAgent, json(#"{"to": "Ben", "text": "Hi", "quiet": true}"#)) == .success(.message(to: "Ben", text: "Hi", quiet: true)))
        #expect(tools.parse(.watchQuota, json(#"{}"#)) == .success(.watchQuota(thresholds: nil, quiet: false)))
        #expect(tools.parse(.watchQuota, json(#"{"at": null}"#)) == .success(.watchQuota(thresholds: nil, quiet: false)))
        #expect(tools.parse(.watchQuota, json(#"{"at": [90, 70, 90], "quiet": true}"#)) == .success(.watchQuota(thresholds: [70, 90], quiet: true)))
        #expect(tools.parse(.unwatchQuota, json(#"{}"#)) == .success(.unwatchQuota))
    }

    @Test(arguments: [
        (CodexAgentTool.messageAgent, #"{"text": "Hi"}"#, "an agent's name or id is required"),
        (.messageAgent, #"{"to": "  ", "text": "Hi"}"#, "an agent's name or id is required"),
        (.messageAgent, #"{"to": "Ben"}"#, "a message is required"),
        (.messageAgent, #"{"to": "Ben", "text": " \n"}"#, "a message is required"),
        (.messageAgent, #"{"to": "Ben", "text": "Hi", "quiet": "yes"}"#, "quiet takes true or false"),
        (.messageAgent, #"{"to": "Ben", "text": "Hi", "from": "Ana"}"#, "unexpected argument 'from'"),
        (.watchQuota, #"{"at": []}"#, "at takes percentages"),
        (.watchQuota, #"{"at": [0]}"#, "at takes percentages"),
        (.watchQuota, #"{"at": [70, 101]}"#, "at takes percentages"),
        (.watchQuota, #"{"at": [1e30]}"#, "at takes percentages"),
        (.watchQuota, #"{"at": [70.5]}"#, "at takes percentages"),
        (.watchQuota, #"{"at": "70"}"#, "at takes percentages"),
        (.listAgents, #"{"json": true}"#, "unexpected argument 'json'"),
    ])
    func badArgumentsAreRefused(tool: CodexAgentTool, arguments: String, expected: String) throws {
        let tab = try agent("Cody", provider: .codex)
        defer { forget(tab) }
        #expect(refusal(tools(tab).parse(tool, json(arguments)))?.contains(expected) == true)
    }

    // MARK: - Answers

    @Test func theListMarksTheCaller() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        let result = tools(cody).run(.list)
        #expect(!result.isError)
        #expect(result.text == AgentListText.text(try #require(handler.listAgents(.init(tabID: cody.id)).agents)))
        #expect(result.text.contains("* \(cody.id.uuidString)"))
        #expect(result.text.contains("  \(ben.id.uuidString)"))
    }

    @Test func aMessageArrivesMarkedAsTheCommandMarksIt() throws {
        let (toolLines, commandLines) = (Lines(), Lines())
        let cody = try agent("Cody", provider: .codex)
        let (ben, dan) = (try agent("Ben", lines: toolLines), try agent("Dan", lines: commandLines))
        defer { forget(cody, ben, dan) }

        let sent = tools(cody).run(.message(to: "ben", text: "Schema is final", quiet: false))
        #expect(sent == .success("Sent to \"Ben\" (\(ben.id.uuidString))."))
        #expect(handler.messageAgent(.init(tabID: cody.id, to: "Dan", text: "Schema is final", quiet: false)).ok)

        func content(_ lines: Lines) throws -> JSONValue {
            let line = try #require(lines.all.first { $0.contains("Schema is final") })
            return try #require(try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))["message"]?["content"])
        }
        #expect(try content(toolLines) == content(commandLines))
        #expect(toolLines.all.contains { $0.contains("Cody") && $0.contains(cody.id.uuidString) })
    }

    @Test func aQuietMessageIsHeldAndSaysWhy() throws {
        let lines = Lines()
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben", lines: lines))
        defer { forget(cody, ben) }
        let result = tools(cody).run(.message(to: "Ben", text: "Later", quiet: true))
        #expect(!result.isError)
        #expect(result.text.hasPrefix("Held for \"Ben\""))
        #expect(result.text.contains("because you sent it with quiet;"))
        #expect(!lines.all.contains { $0.contains("Later") })
    }

    @Test func refusalsNameTheToolAndNotTheCommand() throws {
        let cody = try agent("Cody", provider: .codex)
        let (one, two, terminal) = (try agent("Twin"), try agent("Twin"), try agent("TUI"))
        terminal.transport = .terminal
        defer { forget(cody, one, two, terminal) }
        func refused(_ to: String) -> String {
            let result = tools(cody).run(.message(to: to, text: "Hi", quiet: false))
            #expect(result.isError)
            #expect(!result.text.contains("plume agent"))
            return result.text
        }
        #expect(refused("Zed").contains("call plume_list_agents"))
        #expect(refused("Twin").contains(one.id.uuidString))
        #expect(refused("cody").contains("can't message itself"))
        #expect(refused("TUI").contains("it runs in a terminal"))
        #expect(handler.messageAgent(.init(tabID: cody.id, to: "Zed", text: "Hi", quiet: false)).error?.contains("run 'plume agent list'") == true)
    }

    @Test func aSubagentsMessageIsFromTheAgentThatStartedIt() throws {
        let lines = Lines()
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben", lines: lines))
        let subagent = PlumeSubagentStore.shared.add(to: cody, provider: .codex)
        defer { PlumeSubagentStore.shared.forget(subagent); forget(cody, ben) }
        #expect(!tools(subagent).run(.message(to: "Ben", text: "Schema is final", quiet: false)).isError)
        #expect(lines.all.contains { $0.contains("Schema is final") && $0.contains(cody.id.uuidString) })
        #expect(!lines.all.contains { $0.contains(subagent.id.uuidString) })
        #expect(tools(subagent).run(.message(to: "Cody", text: "Hi", quiet: false)).text.contains("can't message itself"))
    }

    @Test func watchingAndUnwatchingAnswerAsTheCommandDoes() throws {
        let cody = try agent("Cody", provider: .codex)
        defer { forget(cody) }
        let watched = tools(cody).run(.watchQuota(thresholds: [80], quiet: true))
        #expect(watched.text.hasPrefix("Watching the Codex quota for this tab."))
        #expect(watched.text.contains("Quiet:"))
        #expect(handler.quotaWatches.watches[cody.id]?.thresholds == [80])
        #expect(tools(cody).run(.unwatchQuota) == .success("Stopped watching the quota for this tab."))
        #expect(tools(cody).run(.unwatchQuota) == .success("This tab wasn't watching the quota."))
    }

    @Test func aClosedTabIsRefused() throws {
        let cody = try agent("Cody", provider: .codex)
        defer { forget(cody) }
        cody.task?.isArchived = true
        #expect(tools(cody).run(.list) == .failure("This session's tab is closed."))
    }

    // MARK: - Permission

    private enum Expected { case allow, ask, refuse }

    @Test(arguments: [
        (":danger-full-access" as String?, ":danger-full-access" as String?, #""on-request""# as String?, Expected.allow),
        (":danger-full-access", ":danger-full-access", #""never""#, .allow),
        (":danger-full-access", ":danger-full-access", #"{"granular":{"sandbox_approval":false}}"#, .allow),
        (":danger-full-access", ":danger-full-access", #""untrusted""#, .ask),
        (":danger-full-access", ":danger-full-access", nil, .ask),
        (":danger-full-access", ":workspace", #""on-request""#, .ask),
        (":workspace", ":danger-full-access", #""on-request""#, .ask),
        (nil, ":danger-full-access", #""on-request""#, .ask),
        (":workspace", ":workspace", #""on-request""#, .ask),
        (":read-only", ":read-only", #""on-request""#, .ask),
        (":read-only", ":read-only", #""untrusted""#, .ask),
        ("custom", "custom", #""on-request""#, .ask),
        (":workspace", ":workspace", #"{"granular":{"sandbox_approval":true}}"#, .ask),
        (":workspace", ":workspace", #"{"granular":{"sandbox_approval":false}}"#, .refuse),
        (":workspace", ":workspace", #""never""#, .refuse),
        (":read-only", ":read-only", #""never""#, .refuse),
    ])
    private func onlyFullAccessRunsWithoutAsking(active: String?, selected: String?, policy: String?, expected: Expected) {
        let gate = CodexAgentTools.gate(activeProfile: active, selectedProfile: selected, approvalPolicy: policy.map(json))
        switch expected {
        case .allow: #expect(gate == .allow)
        case .ask: #expect(gate == .ask)
        case .refuse: if case .refuse = gate {} else { Issue.record("expected a refusal, got \(gate)") }
        }
    }

    @Test func theApprovalNamesTheRecipientAndKeepsIt() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        let approval = tools(cody).approval(for: .message(to: "ben", text: "Hi", quiet: true))
        #expect(approval.description == "To “Ben”, in the task “Task of Ben”")
        #expect(approval.call == .message(to: ben.id.uuidString, text: "Hi", quiet: true))
    }

    @Test func aMessageToNoSingleAgentKeepsTheRefusalFromTheCard() throws {
        let lines = Lines()
        let cody = try agent("Cody", provider: .codex)
        let (one, two) = (try agent("Twin", lines: lines), try agent("Twin", lines: lines))
        let tools = tools(cody)
        let unknown = tools.approval(for: .message(to: "Zed", text: "Hi", quiet: false))
        let ambiguous = tools.approval(for: .message(to: "Twin", text: "Hi", quiet: false))
        for approval in [unknown, ambiguous] {
            #expect(approval.title == "Message another agent")
            #expect(approval.description == "No single open agent matches this name or ID, so nothing will be sent.")
        }

        let zed = try agent("Zed", lines: lines)
        defer { forget(cody, one, two, zed) }
        two.title = "Other"
        #expect(tools.run(unknown) == .failure("no open agent is called \"Zed\"; \(AgentCommandSurface.codexTool.listAgents)"))
        #expect(tools.run(ambiguous).isError)
        #expect(tools.run(ambiguous).text.hasPrefix("2 agents are called \"Twin\""))
        #expect(!lines.all.contains { $0.contains("Hi") })
        #expect(!tools.run(.message(to: "Zed", text: "Hi", quiet: false)).isError)
    }

    /// The recipient closed while the card waited, and another agent took its ID as a name.
    @Test func anIDNeverMatchesAName() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        let id = UUID().uuidString
        ben.title = id
        #expect(tools(cody).run(.message(to: id, text: "Hi", quiet: false)).isError)
    }

    // MARK: - Through the session

    @MainActor private final class Server {
        var client: CodexAppServerClient!
        var responses: [JSONValue] = []
        var threadParameters: [JSONValue] = []

        init(approvalPolicy: String) {
            client = CodexAppServerClient { [weak self] line in
                guard let self, let value = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { return false }
                guard let method = value["method"]?.stringValue else { responses.append(value); return true }
                guard let id = value["id"] else { return true }
                let result: JSONValue
                switch method {
                case "initialize": result = .object([:])
                case "thread/start", "thread/resume":
                    threadParameters.append(value["params"] ?? .null)
                    result = json(#"{"thread":{"id":"thread"},"approvalPolicy":"\#(approvalPolicy)"}"#)
                case "turn/start": result = json(#"{"turn":{"id":"turn"}}"#)
                case "permissionProfile/list":
                    result = json(#"{"data":[{"id":":workspace","allowed":true},{"id":":danger-full-access","allowed":true}]}"#)
                default: result = json(#"{"data":[]}"#)
                }
                let data = try! JSONEncoder().encode(JSONValue.object(["id": id, "result": result]))
                client.receive(String(decoding: data, as: UTF8.self))
                return true
            }
        }

        func call(_ id: Int, _ tool: String, _ arguments: String, thread: String = "thread") {
            client.receive(#"{"id":\#(id),"method":"item/tool/call","params":{"threadId":"\#(thread)","turnId":"turn","callId":"call-\#(id)","tool":"\#(tool)","arguments":\#(arguments)}}"#)
        }

        func reply(_ id: Int) -> JSONValue? { responses.first { $0["id"] == .number(Double(id)) } }
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() { await Task.yield() }
    }

    private func start(_ tab: TaskTab, on server: Server, profile: AgentPermissionPreset, resuming thread: String? = nil) async throws -> CodexSession {
        let session = CodexSession(tabID: tab.id, taskID: try #require(tab.task?.id), client: server.client)
        session.agentTools = tools(tab)
        session.start(
            workingDirectory: nil, resumeThreadID: thread, model: nil, permissionProfile: profile.id, environment: [:]
        )
        session.submit(text: "Go")
        await waitFor { session.isWorking && session.sessionID == "thread" }
        server.client.receive(#"{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"turn"}}}"#)
        return session
    }

    @Test(arguments: [CodexCollaborationMode.default, .plan])
    func aWorkspaceAgentsMessageWaitsForTheUser(mode: CodexCollaborationMode) async throws {
        let lines = Lines()
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben", lines: lines))
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        defer { session.stop(); forget(cody, ben) }
        session.setCollaborationMode(mode)
        #expect(server.threadParameters.first?["approvalPolicy"] == nil)
        #expect(server.threadParameters.first?["dynamicTools"]?.arrayValue?.count == 5)

        server.call(1, "plume_message_agent", #"{"to":"Ben","text":"Declined text"}"#)
        let declined = try #require(session.pendingPermissions.first)
        #expect(declined.displayName == "Message another agent")
        #expect(declined.toolUseID == "turn#call-1")
        session.resolve(declined, with: .deny(message: PlanResolution.denialMessage(reason: " Ask Dan instead ")))
        #expect(server.reply(1)?["result"] == CodexPresenceTool.result(
            "The user declined to send this message. The user's reason: Ask Dan instead", success: false
        ))

        server.call(2, "plume_message_agent", #"{"to":"Ben","text":"Allowed text"}"#)
        #expect(server.reply(2) == nil)
        session.resolve(try #require(session.pendingPermissions.first), with: .allow(updatedInput: [:]))
        await waitFor { server.reply(2) != nil }
        #expect(server.reply(2)?["result"]?["success"] == .bool(true))
        #expect(lines.all.contains { $0.contains("Allowed text") })
        #expect(!lines.all.contains { $0.contains("Declined text") })

        server.call(3, "plume_message_agent", #"{"to":"Ben","text":"From a native subagent"}"#, thread: "other")
        #expect(server.reply(3)?["result"] == nil)
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test(arguments: [
        ("plume_list_agents", "{}", "The user declined to list the agents."),
        ("plume_message_agent", #"{"to":"Ben","text":"Hi"}"#, "The user declined to send this message."),
        ("plume_watch_quota", "{}", "The user declined to watch the quota."),
        ("plume_unwatch_quota", "{}", "The user declined to stop watching the quota."),
    ])
    func aDeniedCallTellsTheAgentWhy(tool: String, arguments: String, declined: String) async throws {
        let cody = try agent("Cody", provider: .codex)
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        defer { session.stop(); forget(cody) }
        for (id, reason, expected) in [(1, "", declined), (2, "Not now", "\(declined) The user's reason: Not now")] {
            server.call(id, tool, arguments)
            session.resolve(
                try #require(session.pendingPermissions.first), with: .deny(message: PlanResolution.denialMessage(reason: reason))
            )
            #expect(server.reply(id)?["result"] == CodexPresenceTool.result(expected, success: false))
        }
    }

    @Test func fullAccessSendsAtOnceUntilTheUserLeavesIt() async throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexDangerFullAccess)
        defer { session.stop(); forget(cody, ben) }
        server.call(1, "plume_list_agents", "{}")
        await waitFor { server.reply(1) != nil }
        #expect(server.reply(1)?["result"]?["success"] == .bool(true))
        #expect(session.pendingPermissions.isEmpty)

        session.setPermissionProfile(.codexWorkspace)
        server.call(2, "plume_list_agents", "{}")
        #expect(server.reply(2) == nil)
        #expect(session.pendingPermissions.count == 1)
    }

    @Test func aPolicyThatNeverAsksRefuses() async throws {
        let cody = try agent("Cody", provider: .codex)
        let server = Server(approvalPolicy: "never")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        defer { session.stop(); forget(cody) }
        server.call(1, "plume_list_agents", "{}")
        #expect(server.reply(1)?["result"]?["success"] == .bool(false))
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func aResumedThreadIsOfferedNoTools() async throws {
        let cody = try agent("Cody", provider: .codex)
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexWorkspace, resuming: "thread")
        defer { session.stop(); forget(cody) }
        #expect(server.threadParameters.count == 1)
        #expect(server.threadParameters.first?["dynamicTools"] == nil)
    }

    // MARK: - The blocked command

    @Test(arguments: CodexAgentTool.allCases)
    func aCommandInCodexsSandboxNamesItsTool(tool: CodexAgentTool) {
        let codex = CLISocket.blockedMessage("Operation not permitted", tool: tool, environment: ["CODEX_SANDBOX": "seatbelt"])
        #expect(codex.contains("blocked the connection to Plume (Operation not permitted)"))
        #expect(codex.contains("Call your \(tool.rawValue) tool"))
        #expect(codex.contains("outside the sandbox"))
        #expect(codex.contains("new conversation"))
        let other = CLISocket.blockedMessage("Operation not permitted", tool: tool, environment: [:])
        #expect(other == CLISocket.ClientError.notPermitted("Operation not permitted").localizedDescription)
        #expect(!other.contains("plume_"))
    }

    // MARK: - In the chat

    private func toolCall(_ tool: String, _ arguments: String, result: String, success: Bool = true) throws -> ToolCall {
        var item: [String: JSONValue] = [
            "type": .string("dynamicToolCall"), "id": .string("call"), "tool": .string(tool), "arguments": json(arguments)
        ]
        item["contentItems"] = .array([.object(["type": .string("inputText"), "text": .string(result)])])
        item["success"] = .bool(success)
        let tabID = UUID()
        let store = CodexItemStore()
        store.bind(tabID: tabID, threadID: "thread")
        defer { store.forget(tabID: tabID) }
        store.upsert(tabID: tabID, item: .object(item), turnID: "turn")
        let blocks = store.transcript(forTab: tabID)?.messages.flatMap(\.blocks) ?? []
        #expect(blocks.count == 1)
        guard case .toolCall(let call) = try #require(blocks.first) else { throw CancellationError() }
        return call
    }

    @Test func rowsReadAsSentencesWithoutJSON() throws {
        let list = try toolCall("plume_list_agents", "{}", result: "* A")
        #expect(list.summary.description == "List the agents open in Plume")
        #expect(list.input == .json("{}"))
        #expect(list.result == "* A")
        let watch = try toolCall("plume_watch_quota", #"{"at":[70,90],"quiet":true}"#, result: "Watching")
        #expect(watch.summary.description == "Watch the quota")
        #expect(watch.summary.specifics == "At 70%, 90% · Quiet")
        #expect(watch.input == .json("{}"))
        #expect(try toolCall("plume_watch_quota", #"{"at":[1e30]}"#, result: "no", success: false).summary.description == "Watch the quota")
        #expect(try toolCall("plume_unwatch_quota", "{}", result: "Stopped").summary.description == "Stop watching the quota")
    }

    @Test func aSentMessageIsOneBubbleAndItsRecipient() throws {
        let id = UUID()
        let receipt = AgentMessageReceipt(id: id, name: "Fix \"it\" (now)", delivery: .queued).text(for: .codexTool)
        let call = try toolCall("plume_message_agent", #"{"to":"fix it","text":"Schema is final"}"#, result: receipt)
        #expect(call.agentMessageSend?.to == id.uuidString)
        #expect(call.agentMessageSend?.message == "Schema is final")
        let pieces = ChatPieceSplitter.pieces(
            for: [ChatMessage(id: "m", role: .assistant, blocks: [.toolCall(call)], timestamp: nil)],
            status: .awaitingReply, hiddenToolUseIDs: [], expandedAgentMessages: [], dimensions: Dimensions(bodySize: 13)
        )
        #expect(pieces.count == 2)
        #expect(pieces.first?.wash == .agentBubble)
        guard case .agentPeer(let link) = pieces.last?.content else {
            Issue.record("expected the recipient's row")
            return
        }
        #expect(link.fallbackTitle == "Fix \"it\" (now)")
        #expect(link.direction == .to)
    }

    @Test func aRefusedMessageStaysARowWithItsText() throws {
        let refused = try toolCall(
            "plume_message_agent", #"{"to":"Zed","text":"Schema is final\nMore"}"#, result: "no open agent", success: false
        )
        #expect(refused.didFail)
        #expect(refused.summary.description == "Message Zed")
        #expect(refused.summary.specifics == "Schema is final")
        #expect(refused.input == .code(language: "markdown", text: "Schema is final\nMore"))
        let byID = try toolCall("plume_message_agent", #"{"to":"\#(UUID().uuidString)","text":"Hi"}"#, result: "no", success: false)
        #expect(byID.summary.description == "Message another agent")
    }

    @Test(arguments: [AgentDeliveryState.sent, .soon, .queued, .held])
    func everyReceiptNamesItsRecipient(delivery: AgentDeliveryState) {
        let id = UUID()
        let receipt = AgentMessageReceipt(id: id, name: "A\nB", delivery: delivery, holdReason: delivery == .held ? .quiet : nil)
        let found = AgentMessageReceipt.recipient(in: receipt.text(for: .codexTool))
        #expect(found?.id == id)
        #expect(found?.name == "A\nB")
        #expect(AgentMessageReceipt.recipient(in: "no open agent is called \"x\"") == nil)
    }
}
