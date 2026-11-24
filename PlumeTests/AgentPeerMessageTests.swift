import Foundation
import Testing
@testable import Plume

/// A message between agents splits into its bubble and one row for the other
/// agent: the recipient's row after a run of sends to it, the sender's row
/// above a message received. A failed send stays a plain tool row.
@MainActor
struct AgentPeerMessageTests {
    private let dimensions = Dimensions(bodySize: 13)

    private func pieces(_ messages: [ChatMessage], expanded: Set<String> = []) -> [ChatPiece] {
        ChatPieceSplitter.pieces(
            for: messages,
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedAgentMessages: expanded,
            dimensions: dimensions
        )
    }

    private func message(_ id: String, _ role: ChatMessage.Role, _ blocks: [ChatBlock]) -> ChatMessage {
        ChatMessage(id: id, role: role, blocks: blocks, timestamp: nil)
    }

    private func send(_ id: String, to: String, _ text: String, name: String = "SendMessage", didFail: Bool = false) -> ChatBlock {
        var call = ToolCall(id: id, name: name, summary: ToolCallSummary(name: name), input: .json("{}"))
        call.agentMessageSend = AgentMessageSend(name: name, input: ["to": .string(to), "message": .string(text)])
        call.didFail = didFail
        return .toolCall(call)
    }

    private func recipients(_ result: [ChatPiece]) -> [AgentPeerLink] {
        result.compactMap { piece in
            if case .agentPeer(let link) = piece.content { return link }
            return nil
        }
    }

    // A real `SendMessage` line, trimmed.
    private static let sendLine = #"""
    {"type":"assistant","uuid":"a1","isSidechain":false,"message":{"role":"assistant","id":"m1","content":[{"type":"tool_use","id":"toolu_1","name":"SendMessage","input":{"to":"a99f80afc9f6d451a","summary":"Rerun the five failing tests in isolation","message":"Thanks. Re-run only the five failures."}}]}}
    """#

    @Test func theParserReadsASendOffItsCall() throws {
        let transcript = TranscriptParser.parse(Data(Self.sendLine.utf8))
        let block = try #require(transcript.messages.first?.blocks.first)
        guard case .toolCall(let call) = block else {
            Issue.record("expected a tool call")
            return
        }
        #expect(call.agentMessageSend?.channel == .subagent)
        #expect(call.agentMessageSend?.to == "a99f80afc9f6d451a")
        #expect(call.agentMessageSend?.message == "Thanks. Re-run only the five failures.")
    }

    @Test func plumesSendToolsReachSessions() {
        let input: [String: JSONValue] = ["to": .string("parent"), "message": .string("Done")]
        #expect(AgentMessageSend(name: "mcp__plume__send_message", input: input)?.channel == .session)
        #expect(AgentMessageSend(name: "plume_send_message", input: input)?.channel == .session)
        #expect(AgentMessageSend(name: "Read", input: input) == nil)
        #expect(AgentMessageSend(name: "SendMessage", input: ["to": .string("a1")]) == nil)
    }

    @Test func oneSendIsItsBubbleThenTheRecipientsRow() {
        let result = pieces([message("m", .assistant, [.markdown("Asking."), send("t1", to: "a1", "Re-run it.")])])
        #expect(result.map(\.id) == ["m/0/0", "m/1/0", "m/1/recipient"])
        #expect(result[1].wash == .agentBubble)
        #expect(result[1].segment == .single)
        #expect(result[2].wash == ChatPiece.Wash.none)
        #expect(result[2].topInset == 0)
        #expect(recipients(result) == [AgentPeerLink(direction: .to, peer: .subagent("a1"), name: "a1")])
    }

    @Test func sendsToOneRecipientShareOneRowAfterTheLast() {
        let result = pieces([message("m", .assistant, [
            send("t1", to: "a1", "First."),
            send("t2", to: "a1", "Second."),
        ])])
        #expect(result.map(\.id) == ["m/0/0", "m/1/0", "m/0/recipient"])
        #expect(recipients(result).count == 1)
    }

    @Test func sendsToDifferentRecipientsEachGetARow() {
        let result = pieces([message("m", .assistant, [
            send("t1", to: "a1", "First."),
            send("t2", to: "a2", "Second."),
            send("t3", to: "a1", "Third."),
        ])])
        #expect(result.map(\.id) == ["m/0/0", "m/0/recipient", "m/1/0", "m/1/recipient", "m/2/0", "m/2/recipient"])
        #expect(Set(result.map(\.id)).count == result.count)
    }

    @Test func aSendToTheParentNamesTheParent() {
        let result = pieces([message("m", .assistant, [send("t1", to: "parent", "Done.", name: "mcp__plume__send_message")])])
        let link = recipients(result).first
        #expect(link?.peer == .session("parent", isParent: true))
        #expect(link?.relation() == "To parent")
    }

    @Test func aFailedSendStaysAToolRow() {
        let result = pieces([message("m", .assistant, [send("t1", to: "a1", "Re-run it.", didFail: true)])])
        #expect(result.map(\.kindName) == ["toolCall"])
    }

    @Test func aLongSendCollapsesAboveItsRow() {
        let long = (1...20).map { "Line \($0)." }.joined(separator: "\n\n")
        let collapsed = pieces([message("m", .assistant, [send("t1", to: "a1", long)])])
        #expect(collapsed.map(\.id) == (0..<5).map { "m/0/\($0)" } + ["m/0/toggle", "m/0/recipient"])
        #expect(collapsed.dropLast().allSatisfy { $0.agentMessageKey == "m/0" })
        #expect(collapsed.last?.agentMessageKey == nil)

        let expanded = pieces([message("m", .assistant, [send("t1", to: "a1", long)])], expanded: ["m/0"])
        #expect(expanded.count == 22)
        #expect(expanded[20].content == .agentMessageToggle(isExpanded: true))
    }

    @Test func aChildsNoteIsItsRowThenItsText() {
        let event = SideSessionEvent(
            kind: .turnFinished, sessionID: "6F1C", name: "fix-login", text: "Tests pass\(ChildSessionFormats.newlineMark)Pushed"
        )
        let result = pieces([message("m", .user, [.injected(.sideSessionEvent(event), text: event.footer)])])
        #expect(result.map(\.id) == ["m/0", "m/0/0"])
        #expect(recipients(result) == [AgentPeerLink(
            direction: .from, peer: .session("6F1C", isParent: false), name: "fix-login", event: "Finished a turn"
        )])
        #expect(recipients(result).first?.relation() == "From child session")
        #expect(result[1].wash == .agentBubble)
        #expect(result[1].copySource == "Tests pass\nPushed")
    }

    @Test func aNoteWithNoTextIsOnlyItsRow() {
        let event = SideSessionEvent(kind: .proposalStarted, sessionID: "6F1C", name: "fix-login", text: "")
        let result = pieces([message("m", .user, [.injected(.sideSessionEvent(event), text: event.footer)])])
        #expect(result.count == 1)
        #expect(recipients(result).first?.joinsMessage == false)
    }

    @Test func aParentsNoteComesFromTheParent() {
        let event = SideSessionEvent(kind: .message, sessionID: "P1", name: "main", text: "Go ahead", fromParent: true)
        let link = AgentPeerLink(receiving: .sideSessionEvent(event))
        #expect(link?.relation() == "From parent")
        #expect(link?.event == "Message")
    }

    /// The user's own words after a note keep their bubble, apart from the
    /// note's.
    @Test func aNoteBeforeTheUsersTextKeepsItsOwnBubble() {
        let event = SideSessionEvent(kind: .message, sessionID: "6F1C", name: "fix-login", text: "Hi")
        let result = pieces([message("m", .user, [
            .injected(.sideSessionEvent(event), text: event.footer),
            .markdown("And my question."),
        ])])
        #expect(result.map(\.wash) == [.none, .agentBubble, .bubble])
        #expect(result.map(\.segment) == [.single, .single, .single])
    }

    @Test func aSubagentIsFoundByIdOrByDescription() {
        let first = SubagentTranscript(id: "a1", transcript: Transcript(), modifiedAt: nil)
        #expect(ChatSubagentOpener.subagent(named: "a1", in: [first])?.id == "a1")
        #expect(ChatSubagentOpener.subagent(named: "nope", in: [first]) == nil)
    }
}
