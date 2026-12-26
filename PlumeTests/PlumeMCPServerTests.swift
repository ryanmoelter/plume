import Foundation
import Testing
@testable import Plume

/// Plume's MCP server answers the JSON-RPC a headless Claude session sends
/// over `mcp_message`: the handshake, the tool list for its role, tool calls
/// routed to the coordinator, and errors. A notification gets no reply.
/// Message shapes come from probing `claude -p` 2.1.321.
@MainActor
struct PlumeMCPServerTests {
    private final class Calls {
        var received: [PlumeMCPServer.ToolCall] = []
    }

    private func makeServer(
        role: PlumeMCPServer.Role = .parent,
        result: PlumeMCPServer.ToolResult = .success("done")
    ) -> (PlumeMCPServer, Calls) {
        let calls = Calls()
        let server = PlumeMCPServer(role: { role }) { call in
            calls.received.append(call)
            return result
        }
        return (server, calls)
    }

    private func request(_ id: Int, _ method: String, _ params: [String: JSONValue] = [:]) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": .object(params)])
    }

    private func toolNames(_ reply: JSONValue?) -> [String] {
        reply?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    }

    @Test func initializeEchoesTheVersionAndCarriesInstructions() async throws {
        let (server, _) = makeServer()
        let reply = try #require(await server.handle(request(0, "initialize", [
            "protocolVersion": .string("2025-03-26"),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("claude-code")])
        ])))

        #expect(reply["id"] == .number(0))
        let result = try #require(reply["result"])
        #expect(result["protocolVersion"]?.stringValue == "2025-03-26")
        #expect(result["capabilities"]?["tools"]?.objectValue == [:])
        #expect(result["serverInfo"]?["name"]?.stringValue == "plume")
        let instructions = try #require(result["instructions"]?.stringValue)
        #expect(instructions.contains("mcp__plume__start_session"))
        #expect(instructions.contains("mcp__plume__send_message"))
    }

    @Test func aParentListsEveryTool() async {
        let (server, _) = makeServer()
        let reply = await server.handle(request(1, "tools/list"))
        #expect(toolNames(reply) == ["start_session", "send_message", "dismiss_task", "close_session"])
        let tools = reply?["result"]?["tools"]?.arrayValue ?? []
        // A start by proposal_id carries nothing else, so no argument is required.
        let start = tools.first { $0["name"]?.stringValue == "start_session" }
        #expect(start?["inputSchema"]?["required"] == nil)
        #expect(start?["inputSchema"]?["properties"]?["proposal_id"] != nil)
        let dismiss = tools.first { $0["name"]?.stringValue == "dismiss_task" }
        #expect(dismiss?["inputSchema"]?["required"]?.arrayValue == [.string("task_id")])
        #expect(dismiss?["description"]?.stringValue?.hasPrefix("Withdraw a proposal you made with start_session") == true)
        let close = tools.first { $0["name"]?.stringValue == "close_session" }
        #expect(close?["inputSchema"]?["required"]?.arrayValue == [.string("session_id")])
        #expect(close?["inputSchema"]?["properties"]?["force"]?["type"] == .string("boolean"))
    }

    @Test func instructionsOfferClosingAFinishedSession() async throws {
        let (server, _) = makeServer()
        let instructions = try #require(await server.handle(request(0, "initialize"))?["result"]?["instructions"]?.stringValue)
        #expect(instructions.contains("mcp__plume__close_session"))
    }

    @Test func aSubagentCannotCloseSessions() async {
        let (server, calls) = makeServer(role: .subagent(parentID: "p"))
        let reply = await server.handle(request(5, "tools/call", [
            "name": .string("close_session"), "arguments": .object(["session_id": .string("p")])
        ]))
        #expect(calls.received.isEmpty)
        #expect(reply?["result"]?["isError"] == .bool(true))
    }

    @Test(arguments: [PermissionMode.manual, .plan, nil])
    func closingASessionIsAllowedWithoutAsking(mode: PermissionMode?) {
        let (server, _) = makeServer()
        let input: [String: JSONValue] = ["session_id": .string("s"), "force": .bool(true)]
        #expect(server.decision(toolName: PlumeMCPTool.closeSession.qualifiedName, input: input, permissionMode: mode)
            == .allow(updatedInput: input))
    }

    @Test func instructionsExplainProposals() async throws {
        let (server, _) = makeServer()
        let instructions = try #require(await server.handle(request(0, "initialize"))?["result"]?["instructions"]?.stringValue)
        #expect(instructions.contains("\"own_initiative\""))
        #expect(instructions.contains("proposal_id"))
        #expect(instructions.contains("mcp__plume__dismiss_task"))
    }

    @Test func aSubagentCannotDismissProposals() async {
        let (server, calls) = makeServer(role: .subagent(parentID: "p"))
        let reply = await server.handle(request(5, "tools/call", [
            "name": .string("dismiss_task"), "arguments": .object(["task_id": .string("task_00000000")])
        ]))
        #expect(calls.received.isEmpty)
        #expect(reply?["result"]?["isError"] == .bool(true))
    }

    @Test func planModeAllowsAProposalButNotAStartOrAnOffer() {
        let (server, _) = makeServer()
        let start = PlumeMCPTool.startSession.qualifiedName
        let proposal: [String: JSONValue] = ["initiation": .string("own_initiative"), "title": .string("T"), "prompt": .string("P")]
        let offer: [String: JSONValue] = ["initiation": .string("offer"), "title": .string("T"), "prompt": .string("P")]
        let byID: [String: JSONValue] = ["proposal_id": .string("task_0000abcd")]
        let asked: [String: JSONValue] = ["initiation": .string("user_asked"), "title": .string("T"), "prompt": .string("P")]

        #expect(server.decision(toolName: start, input: proposal, permissionMode: .plan) == .allow(updatedInput: proposal))
        #expect(server.decision(toolName: start, input: offer, permissionMode: .plan) == .deny(message: ChildSessionError.parentInPlanMode.message))
        #expect(server.decision(toolName: start, input: byID, permissionMode: .plan) == .deny(message: ChildSessionError.parentInPlanMode.message))
        #expect(server.decision(toolName: start, input: asked, permissionMode: .plan) == .deny(message: ChildSessionError.parentInPlanMode.message))
        let dismiss = PlumeMCPTool.dismissTask.qualifiedName
        #expect(server.decision(toolName: dismiss, input: [:], permissionMode: .plan) == .allow(updatedInput: [:]))
    }

    @Test func aSubagentListsOnlySendMessageAndLearnsItsParent() async {
        let role = PlumeMCPServer.Role.subagent(parentID: "PARENT-ID")
        let (server, _) = makeServer(role: role)
        let codex = CodexChildSessionTools(role: role) { _, _ in .success("done") }
        #expect(codex.definitions.compactMap { $0["name"]?.stringValue } == ["plume_send_message"])
        #expect(codex.call(.object(["tool": .string("plume_start_session"), "arguments": .object([:])]), toolUseID: nil) == nil)
        #expect(toolNames(await server.handle(request(1, "tools/list"))) == ["send_message"])
        let instructions = await server.handle(request(0, "initialize"))?["result"]?["instructions"]?.stringValue
        #expect(instructions?.contains("PARENT-ID") == true)
        #expect(instructions?.contains("mcp__plume__send_message") == true)
    }

    @Test func aCallReachesTheHandlerWithItsArgumentsAndToolUseID() async throws {
        let (server, calls) = makeServer(result: .success("Started"))
        let reply = await server.handle(request(3, "tools/call", [
            "name": .string("send_message"),
            "arguments": .object(["to": .string("abc"), "message": .string("hi")]),
            "_meta": .object(["claudecode/toolUseId": .string("toolu_1")])
        ]))

        let call = try #require(calls.received.first)
        #expect(call.tool == .sendMessage)
        #expect(call.arguments["to"] == .string("abc"))
        #expect(call.toolUseID == "toolu_1")
        #expect(reply?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue == "Started")
        #expect(reply?["result"]?["isError"] == nil)
    }

    @Test func aFailedCallIsAToolErrorNotAProtocolError() async {
        let (server, _) = makeServer(result: .failure("nope"))
        let reply = await server.handle(request(4, "tools/call", ["name": .string("start_session")]))
        #expect(reply?["error"] == nil)
        #expect(reply?["result"]?["isError"] == .bool(true))
        #expect(reply?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue == "nope")
    }

    @Test func aSubagentCannotStartSessions() async {
        let (server, calls) = makeServer(role: .subagent(parentID: "p"))
        let reply = await server.handle(request(5, "tools/call", ["name": .string("start_session")]))
        #expect(calls.received.isEmpty)
        #expect(reply?["result"]?["isError"] == .bool(true))
    }

    @Test func anUnknownToolOrMethodIsAProtocolError() async {
        let (server, _) = makeServer()
        #expect(await server.handle(request(6, "tools/call", ["name": .string("nope")]))?["error"]?["code"] == .number(-32602))
        #expect(await server.handle(request(7, "resources/list"))?["error"]?["code"] == .number(-32601))
        #expect(await server.handle(.string("garbage"))?["error"]?["code"] == .number(-32600))
    }

    @Test func aNotificationGetsNoReply() async {
        let (server, _) = makeServer()
        let notification: JSONValue = .object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")])
        #expect(await server.handle(notification) == nil)
    }

    @Test func onlyPlumesOwnToolsAreAnswered() {
        #expect(PlumeMCPServer.isPlumeTool("mcp__plume__start_session"))
        #expect(PlumeMCPServer.isPlumeTool("mcp__plume__send_message"))
        #expect(PlumeMCPServer.isPlumeTool("mcp__plume__dismiss_task"))
        #expect(!PlumeMCPServer.isPlumeTool("mcp__other__start_session"))
        #expect(!PlumeMCPServer.isPlumeTool("Bash"))
        for mode in [PermissionMode.auto, .bypassPermissions] {
            #expect(PlumeMCPServer.decision(toolName: "Bash", input: [:], permissionMode: mode, showsBypassPermissions: true) == nil)
            #expect(PlumeMCPServer.decision(toolName: "mcp__other__start_session", input: [:], permissionMode: mode, showsBypassPermissions: true) == nil)
        }
    }

    @Test func aStartWithoutARecognizedInitiationAsksInManualMode() {
        for input: [String: JSONValue] in [[:], ["initiation": .string("whenever")], ["title": .string("Fix")]] {
            #expect(PlumeMCPServer.decision(toolName: "mcp__plume__start_session", input: input, permissionMode: .manual, showsBypassPermissions: true) == nil)
        }
    }

    @Test(arguments: [PermissionMode.manual, nil])
    func aStartAsksInManualMode(mode: PermissionMode?) {
        let input: [String: JSONValue] = ["title": .string("Fix"), "prompt": .string("Go"), "initiation": .string("user_asked")]
        #expect(PlumeMCPServer.decision(toolName: "mcp__plume__start_session", input: input, permissionMode: mode, showsBypassPermissions: true) == nil)
    }

    @Test(arguments: [PermissionMode.auto, .acceptEdits, .bypassPermissions])
    func aStartIsAllowedInMorePermissiveModes(mode: PermissionMode) {
        let input: [String: JSONValue] = ["initiation": .string("user_asked")]
        #expect(PlumeMCPServer.decision(toolName: "mcp__plume__start_session", input: input, permissionMode: mode, showsBypassPermissions: true)
            == .allow(updatedInput: input))
    }

    @Test func aCallThatStartsNothingIsAllowedInManualMode() {
        for initiation in ["own_initiative", "offer"] {
            let input: [String: JSONValue] = ["initiation": .string(initiation)]
            #expect(PlumeMCPServer.decision(toolName: "mcp__plume__start_session", input: input, permissionMode: .manual, showsBypassPermissions: true)
                == .allow(updatedInput: input))
        }
        let message: [String: JSONValue] = ["to": .string("parent"), "message": .string("hi")]
        #expect(PlumeMCPServer.decision(toolName: "mcp__plume__send_message", input: message, permissionMode: .manual, showsBypassPermissions: true)
            == .allow(updatedInput: message))
    }

    private static func startDecision(
        _ input: [String: JSONValue], parent: PermissionMode, proposed: PermissionMode? = nil, bypass: Bool = true
    ) -> PermissionDecision? {
        PlumeMCPServer.decision(
            toolName: PlumeMCPTool.startSession.qualifiedName, input: input, permissionMode: parent,
            proposedMode: proposed, showsBypassPermissions: bypass
        )
    }

    private static let bypassStart: [String: JSONValue] = [
        "title": .string("Fix"), "prompt": .string("Go"), "initiation": .string("user_asked"),
        "permission_mode": .string("bypassPermissions")
    ]

    @Test(arguments: [PermissionMode.auto, .acceptEdits])
    func aStartAskingForBypassTheParentLacksAsks(parent: PermissionMode) {
        #expect(Self.startDecision(Self.bypassStart, parent: parent) == nil)
    }

    @Test func aBypassParentStartsABypassChildWithoutAsking() {
        #expect(Self.startDecision(Self.bypassStart, parent: .bypassPermissions) == .allow(updatedInput: Self.bypassStart))
        let inherits: [String: JSONValue] = ["initiation": .string("user_asked")]
        #expect(Self.startDecision(inherits, parent: .bypassPermissions) == .allow(updatedInput: inherits))
    }

    @Test func aStartAskingForNoModeOrALesserOneIsAllowed() {
        let inherits: [String: JSONValue] = ["initiation": .string("user_asked")]
        #expect(Self.startDecision(inherits, parent: .auto) == .allow(updatedInput: inherits))
        let raises: [String: JSONValue] = ["initiation": .string("user_asked"), "permission_mode": .string("auto")]
        #expect(Self.startDecision(raises, parent: .acceptEdits) == .allow(updatedInput: raises))
    }

    @Test func withoutTheBypassSettingABypassStartIsAllowed() {
        #expect(Self.startDecision(Self.bypassStart, parent: .auto, bypass: false) == .allow(updatedInput: Self.bypassStart))
    }

    @Test func startingABypassProposalTheParentLacksAsks() {
        let byID: [String: JSONValue] = ["proposal_id": .string("task_0000abcd")]
        #expect(Self.startDecision(byID, parent: .auto, proposed: .bypassPermissions) == nil)
        #expect(Self.startDecision(byID, parent: .auto, proposed: .acceptEdits) == .allow(updatedInput: byID))
        #expect(Self.startDecision(byID, parent: .bypassPermissions, proposed: .bypassPermissions) == .allow(updatedInput: byID))
    }

    @Test func aBypassProposalOrOfferIsAllowedSinceItStartsNothing() {
        for initiation in ["own_initiative", "offer"] {
            var input = Self.bypassStart
            input["initiation"] = .string(initiation)
            #expect(Self.startDecision(input, parent: .auto) == .allow(updatedInput: input))
        }
    }

    @Test func theServerReadsAProposalsModeFromItsStore() {
        var asked: [String] = []
        let server = PlumeMCPServer(
            role: { .parent },
            proposalPermissionMode: { id in
                asked.append(id)
                return .bypassPermissions
            },
            callTool: { _ in .success("ok") }
        )
        let byID: [String: JSONValue] = ["proposal_id": .string(" task_0000abcd ")]
        _ = server.decision(toolName: PlumeMCPTool.startSession.qualifiedName, input: byID, permissionMode: .auto)
        #expect(asked == ["task_0000abcd"])
    }

    @Test func startingAProposalAsksInManualMode() {
        let input: [String: JSONValue] = ["proposal_id": .string("task_0000abcd")]
        #expect(PlumeMCPServer.decision(toolName: "mcp__plume__start_session", input: input, permissionMode: .manual, showsBypassPermissions: true) == nil)
    }

    /// The CLI cancels a pending call this way when the user interrupts.
    @Test func aCancelledNotificationEndsItsCall() async throws {
        let calls = Calls()
        let server = PlumeMCPServer(role: { .parent }) { call in
            calls.received.append(call)
            do {
                try await Task.sleep(for: .neverInATest)
                return .success("answered")
            } catch {
                return .failure("cancelled")
            }
        }
        let reply = Task {
            await server.handle(request(7, "tools/call", ["name": .string("start_session"), "arguments": .object([:])]))
        }
        while calls.received.isEmpty { await Task.yield() }
        let cancel: JSONValue = .object([
            "jsonrpc": .string("2.0"), "method": .string("notifications/cancelled"),
            "params": .object(["requestId": .number(7), "reason": .string("AbortError: remote-cancel")])
        ])
        #expect(await server.handle(cancel) == nil)

        let result = try #require(await reply.value?["result"])
        #expect(result["isError"] == .bool(true))
        #expect(result["content"]?.arrayValue?.first?["text"]?.stringValue == "cancelled")
    }

    @Test func planModeRefusesAStart() {
        let input: [String: JSONValue] = ["initiation": .string("user_asked")]
        #expect(PlumeMCPServer.decision(toolName: "mcp__plume__start_session", input: input, permissionMode: .plan, showsBypassPermissions: true)
            == .deny(message: ChildSessionError.parentInPlanMode.message))
    }

    @Test func anUnknownServerAnswersRequestsOnly() {
        let reply = PlumeMCPServer.unknownServerReply(to: request(1, "tools/list"), named: "other")
        #expect(reply?["error"]?["code"] == .number(-32601))
        let notification: JSONValue = .object(["method": .string("notifications/initialized")])
        #expect(PlumeMCPServer.unknownServerReply(to: notification, named: "other") == nil)
    }
}
