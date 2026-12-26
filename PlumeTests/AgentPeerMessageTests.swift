import Foundation
import Testing
@testable import Plume

/// A message between agents splits into its bubble and one row for the other
/// agent. The parent's row sits above the bubble and a child's below it,
/// whichever way the message travels, with the arrowhead at the row for a send
/// and at the bubble for a receipt. A sibling's row sits above a message
/// received. A run of sends to one recipient shares one row, before the first
/// bubble for the parent and after the last for anyone else. A failed send
/// stays a plain tool row.
@MainActor
struct AgentPeerMessageTests {
    private let dimensions = Dimensions(bodySize: 13)

    private func pieces(_ messages: [ChatMessage], status: TaskStatus = .awaitingReply, expanded: Set<String> = []) -> [ChatPiece] {
        ChatPieceSplitter.pieces(
            for: messages,
            status: status,
            hiddenToolUseIDs: [],
            expandedAgentMessages: expanded,
            dimensions: dimensions
        )
    }

    private func message(_ id: String, _ role: ChatMessage.Role, _ blocks: [ChatBlock]) -> ChatMessage {
        ChatMessage(id: id, role: role, blocks: blocks, timestamp: nil)
    }

    private func send(
        _ id: String, to: String, _ text: String, name: String = "SendMessage", didFail: Bool = false, result: String? = "Sent."
    ) -> ChatBlock {
        var call = ToolCall(id: id, name: name, summary: ToolCallSummary(name: name), input: .json("{}"), result: result)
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
        #expect(result.map(\.segment) == [.single, .single, .single])
        #expect(result[1].topInset == dimensions.blockSpacing)
    }

    @Test func aSendWithoutAResultStaysAToolRow() {
        let result = pieces([message("m", .assistant, [send("t1", to: "a1", "Re-run it.", result: nil)])])
        #expect(result.map(\.kindName) == ["toolCall"])
        #expect(ChatBlockSpacing.kind(of: send("t1", to: "a1", "Re-run it.", result: nil)) == .toolCall)
    }

    /// A trailing pending send is a plain row, so the send before it closes
    /// its own run with the recipient's row.
    @Test func aSendBeforeAPendingOneKeepsItsRow() {
        let result = pieces([message("m", .assistant, [
            send("t1", to: "a1", "First."),
            send("t2", to: "a1", "Second."),
        ])], status: .permissionNeeded)
        #expect(result.map(\.id) == ["m/0/0", "m/0/recipient", "m/1"])
        #expect(result.last?.kindName == "toolCall")
    }

    @Test func aPendingSendStaysAToolRow() {
        let result = pieces([message("m", .assistant, [send("t1", to: "a1", "Re-run it.")])], status: .permissionNeeded)
        #expect(result.map(\.kindName) == ["toolCall"])
    }

    /// Only the pending block of a reply that needs attention takes the
    /// attention wash; a send before it keeps its bubble.
    @Test func aSendInsideAnAttentionReplyKeepsItsBubble() {
        let result = pieces([message("m", .assistant, [
            .markdown("Sending."),
            send("t1", to: "a1", "Re-run it."),
            .markdown("Approve this?"),
        ])], status: .permissionNeeded)
        #expect(result.map(\.id) == ["m/0/0", "m/1/0", "m/1/recipient", "m/2/0"])
        #expect(result.map(\.wash) == [.none, .agentBubble, .none, .attention])
    }

    @Test func aMessageWithoutASenderIsFromASubagent() {
        let link = AgentPeerLink(receiving: .agentMessage(name: nil, subagentID: ""))
        #expect(link?.peer == .subagent(nil))
        #expect(link?.name == nil)
        #expect(link?.fallbackTitle == "A subagent")
        #expect(link?.relation() == "From subagent")
        #expect(AgentPeerLink(receiving: .agentMessage(name: nil, subagentID: "a1"))?.peer == .subagent("a1"))
        #expect(AgentPeerLink(receiving: .agentMessage(name: "Ana"))?.peer == .unknown)
    }

    @Test func aSessionIsNeverTitledByItsID() {
        let id = "6F1C2B3A-0000-4000-8000-000000000001"
        let link = AgentPeerLink(sending: AgentMessageSend(
            name: "mcp__plume__send_message", input: ["to": .string(id), "message": .string("Hi")]
        )!)
        #expect(link.name == nil)
        #expect(link.fallbackTitle == "Another session")
        #expect(link.relation(isParent: false, isRelated: false) == "To another session")
        #expect(link.relation(isParent: false) == "To child session")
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
        #expect(collapsed.map(\.id) == (0..<3).map { "m/0/\($0)" } + ["m/0/toggle", "m/0/recipient"])
        #expect(collapsed.dropLast().allSatisfy { $0.agentMessageKey == "m/0" })
        #expect(collapsed.last?.agentMessageKey == nil)

        let expanded = pieces([message("m", .assistant, [send("t1", to: "a1", long)])], expanded: ["m/0"])
        #expect(expanded.count == 22)
        #expect(expanded[20].content == .agentMessageToggle(isExpanded: true))
    }

    @Test func aChildsNoteIsItsTextThenItsRow() {
        let event = SideSessionEvent(
            kind: .turnFinished, sessionID: "6F1C", name: "fix-login", text: "Tests pass\(ChildSessionFormats.newlineMark)Pushed"
        )
        let result = pieces([message("m", .user, [.injected(.sideSessionEvent(event), text: event.footer)])])
        #expect(result.map(\.id) == ["m/0/0", "m/0"])
        #expect(recipients(result) == [AgentPeerLink(
            direction: .from, peer: .session("6F1C", isParent: false), name: "fix-login", event: "Finished a turn"
        )])
        #expect(recipients(result).first?.relation() == "From child session")
        #expect(result[0].wash == .agentBubble)
        #expect(result[0].copySource == "Tests pass\nPushed")
    }

    private func kinds(_ result: [ChatPiece]) -> [String] {
        result.map { $0.kindName == "agentPeer" ? "row" : "bubble" }
    }

    private func sideNote(fromParent: Bool, text: String = "Hello") -> ChatBlock {
        let event = SideSessionEvent(kind: .message, sessionID: "6F1C", name: "peer", text: text, fromParent: fromParent)
        return .injected(.sideSessionEvent(event), text: event.footer)
    }

    @Test func aParentsNoteIsItsRowThenItsText() {
        let result = pieces([message("m", .user, [sideNote(fromParent: true)])])
        #expect(kinds(result) == ["row", "bubble"])
        #expect(result.map(\.id) == ["m/0", "m/0/0"])
        let link = recipients(result).first
        #expect(link?.sitsAbove == true)
        #expect(link?.direction == .from)
    }

    @Test func aSendToTheParentIsItsRowThenItsBubble() {
        let result = pieces([message("m", .assistant, [send("t1", to: "parent", "Done.", name: "mcp__plume__send_message")])])
        #expect(kinds(result) == ["row", "bubble"])
        #expect(result.map(\.id) == ["m/0/recipient", "m/0/0"])
        let link = recipients(result).first
        #expect(link?.sitsAbove == true)
        #expect(link?.direction == .to)
    }

    @Test func sendsToTheParentShareOneRowBeforeTheFirst() {
        let result = pieces([message("m", .assistant, [
            send("t1", to: "parent", "First.", name: "mcp__plume__send_message"),
            send("t2", to: "parent", "Second.", name: "mcp__plume__send_message"),
        ])])
        #expect(kinds(result) == ["row", "bubble", "bubble"])
        #expect(result.map(\.id) == ["m/0/recipient", "m/0/0", "m/1/0"])
        #expect(result[1].topInset == 0)
        #expect(result[2].topInset == dimensions.blockSpacing)
    }

    @Test func aChildsNoteSitsBelowItsText() {
        let result = pieces([message("m", .user, [sideNote(fromParent: false)])])
        #expect(kinds(result) == ["bubble", "row"])
        let link = recipients(result).first
        #expect(link?.sitsAbove == false)
        #expect(link?.direction == .from)
    }

    @Test func aSubagentsMessageSitsBelowItsText() {
        let text = "<agent-message from=\"a1\">\nDone.\n</agent-message>"
        let result = pieces([message("m", .user, [.injected(.agentMessage(name: "Explore", subagentID: "a1"), text: text)])])
        #expect(kinds(result) == ["bubble", "row"])
        let link = recipients(result).first
        #expect(link?.sitsAbove == false)
        #expect(link?.direction == .from)
    }

    @Test func aSendToAChildSitsBelowItsBubble() {
        let id = "6F1C2B3A-0000-4000-8000-000000000001"
        let toSubagent = pieces([message("m", .assistant, [send("t1", to: "a1", "Go.")])])
        let toSession = pieces([message("m", .assistant, [send("t1", to: id, "Go.", name: "mcp__plume__send_message")])])
        for result in [toSubagent, toSession] {
            #expect(kinds(result) == ["bubble", "row"])
            #expect(result.map(\.id) == ["m/0/0", "m/0/recipient"])
            let link = recipients(result).first
            #expect(link?.sitsAbove == false)
            #expect(link?.direction == .to)
        }
    }

    @Test func aSiblingsMessageIsItsRowThenItsText() {
        let text = "<cross-session-message from-name=\"plume-8b\">\nHi.\n</cross-session-message>"
        let result = pieces([message("m", .user, [.injected(.agentMessage(name: "plume-8b"), text: text)])])
        #expect(kinds(result) == ["row", "bubble"])
        let link = recipients(result).first
        #expect(link?.peer == .unknown)
        #expect(link?.sitsAbove == true)
        #expect(link?.direction == .from)
    }

    // MARK: - `plume agent message`

    private static let agentNote = ChildSessionFormats.messageFromAgentNote(
        sender: .init(sessionID: "6F1C", title: "Fix login", name: nil), relation: .unrelated, canReply: true,
        text: "Ready to merge.\n\n- one"
    )

    private func expectAgentsMessage(_ messages: [ChatMessage]) {
        let result = pieces(messages)
        #expect(kinds(result).first == "row")
        #expect(recipients(result) == [AgentPeerLink(
            direction: .from, peer: .unrelatedSession("6F1C"), name: "Fix login", event: "Message"
        )])
        #expect(recipients(result).first?.sitsAbove == true)
        #expect(recipients(result).first?.relation() == "From another session")
        #expect(result.contains { $0.wash == .agentBubble })
        #expect(!result.contains { $0.wash == .bubble })
        #expect(!result.contains { $0.copySource?.contains("system-reminder") == true })
    }

    @Test func anAgentsMessageReadsBackFromClaudesTranscript() throws {
        expectAgentsMessage(try parsed(.object([
            "type": .string("user"), "uuid": .string("u1"), "isSidechain": .bool(false),
            "message": .object(["role": .string("user"), "content": .string(Self.agentNote)])
        ])))
    }

    @Test func anAgentsMessageReadsBackFromCodexsItems() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.upsert(tabID: tabID, item: .object([
            "id": .string("u"), "type": .string("userMessage"),
            "content": .array([.object(["type": .string("text"), "text": .string(Self.agentNote)])])
        ]), turnID: "one", lifecycle: .completed)
        expectAgentsMessage(try #require(store.transcript(forTab: tabID)).messages)
    }

    /// Antigravity echoes nothing, so its live row is what Plume records and
    /// its reloaded one is the wire text, in chunks.
    @Test func anAgentsMessageDrawsTheSameLiveAndReloadedInAntigravity() throws {
        let store = AntigravityItemStore()
        let (live, reloaded) = (UUID(), UUID())
        let turn = OutgoingTurn(parts: [.host(HostMessage(
            display: [.text("Fix login sent a message")], wire: [.text(Self.agentNote)], origin: .outsideNotes([])
        ))])
        store.recordUserMessage(tabID: live, blocks: turn.transcriptBlocks)
        for chunk in [Self.agentNote.prefix(40), Self.agentNote.dropFirst(40)] {
            store.applySessionUpdate(tabID: reloaded, update: .object([
                "sessionUpdate": .string("user_message_chunk"),
                "content": .object(["type": .string("text"), "text": .string(String(chunk))])
            ]))
        }
        for tabID in [live, reloaded] {
            expectAgentsMessage(try #require(store.transcript(forTab: tabID)).messages)
        }
    }

    // MARK: - Quota alerts

    private static let quotaNote = ChildSessionFormats.quotaAlertNote(
        [.init(windowID: "5h", label: "5h", percent: 90, resetsAt: Date(timeIntervalSince1970: 4200), threshold: 90)],
        provider: "Claude", now: Date(timeIntervalSince1970: 0), timeZone: .gmt
    )

    /// One quiet line with no sender's row.
    private func expectQuotaLine(_ messages: [ChatMessage], reading sentence: String? = nil) {
        let result = pieces(messages)
        #expect(result.count == 1)
        #expect(recipients(result).isEmpty)
        #expect(result.allSatisfy { $0.wash == ChatPiece.Wash.none })
        guard case .injected(let content, _)? = messages.first?.blocks.first else {
            Issue.record("expected an injected line")
            return
        }
        let reset = QuotaFreshness.absoluteResetLabel(
            resetsAt: Date(timeIntervalSince1970: 4200), now: Date(timeIntervalSince1970: 0), timeZone: .gmt
        )
        #expect(content.markerLabel == sentence ?? "5h quota at 90%, resets \(reset)")
    }

    @Test func aQuotaAlertIsOneLineInClaudesTranscript() throws {
        expectQuotaLine(try parsed(.object([
            "type": .string("user"), "uuid": .string("u1"), "isSidechain": .bool(false),
            "message": .object(["role": .string("user"), "content": .string(Self.quotaNote)])
        ])))
    }

    @Test func anAlertNamesTheDayOfALaterReset() {
        func sentence(resetsIn seconds: TimeInterval) -> String {
            ChildSessionFormats.summary(ofNotes: ChildSessionFormats.quotaAlertNote(
                [.init(windowID: "7d", label: "7d", percent: 71, resetsAt: Date(timeIntervalSince1970: seconds), threshold: 70)],
                provider: "Claude", now: Date(timeIntervalSince1970: 0), timeZone: .gmt
            ))
        }
        let day = DateFormatter()
        day.timeZone = .gmt
        day.setLocalizedDateFormatFromTemplate("EEEE")
        #expect(sentence(resetsIn: 3600).contains("7d quota at 71%, resets at "))
        #expect(sentence(resetsIn: 86_400).contains(", resets \(day.string(from: Date(timeIntervalSince1970: 86_400))) at "))
        #expect(!sentence(resetsIn: 86_400).contains("resets in"))
    }

    /// A transcript keeps the lines an earlier Plume wrote.
    @Test func anAlertWithACountdownStillReadsAsAnAlert() throws {
        let sentence = "5h quota at 90%, resets in 1h 10m"
        let note = "<system-reminder>\nUsage now.\n</system-reminder>\n\(SideSessionEvent(kind: .quotaAlert, text: sentence).footer)"
        expectQuotaLine(try parsed(.object([
            "type": .string("user"), "uuid": .string("u1"), "isSidechain": .bool(false),
            "message": .object(["role": .string("user"), "content": .string(note)])
        ])), reading: sentence)
    }

    @Test func aQuotaAlertIsOneLineInCodex() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.upsert(tabID: tabID, item: .object([
            "id": .string("u"), "type": .string("userMessage"),
            "content": .array([.object(["type": .string("text"), "text": .string(Self.quotaNote)])])
        ]), turnID: "one", lifecycle: .completed)
        expectQuotaLine(try #require(store.transcript(forTab: tabID)).messages)
    }

    @Test func aQuotaAlertIsOneLineLiveAndReloadedInAntigravity() throws {
        let store = AntigravityItemStore()
        let (live, reloaded) = (UUID(), UUID())
        let turn = OutgoingTurn(parts: [.host(HostMessage(
            display: [.text("5h quota at 90%")], wire: [.text(Self.quotaNote)], origin: .outsideNotes([])
        ))])
        store.recordUserMessage(tabID: live, blocks: turn.transcriptBlocks)
        store.applySessionUpdate(tabID: reloaded, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string(Self.quotaNote)])
        ]))
        for tabID in [live, reloaded] {
            expectQuotaLine(try #require(store.transcript(forTab: tabID)).messages)
        }
    }

    // MARK: - Merged turns

    private enum Part: Sendable {
        case typed(String), agent, quota

        @MainActor var turnPart: QueuedMessage.Part {
            switch self {
            case .typed(let text): .user([.text(text)])
            case .agent: .host(HostMessage(display: [.text("A message")], wire: [.text(agentNote)], origin: .outsideNotes([])))
            case .quota: .host(HostMessage(display: [.text("An alert")], wire: [.text(quotaNote)], origin: .outsideNotes([])))
            }
        }

        /// What the chat shows for it.
        var drawn: String {
            switch self {
            case .typed(let text): text
            case .agent: "message"
            case .quota: "quota"
            }
        }
    }

    nonisolated private static let mergedTurns: [[Part]] = [
        [.typed("Mine"), .agent],
        [.typed("Mine"), .quota],
        [.agent, .typed("Mine"), .quota],
        [.typed("First"), .quota, .typed("Second\n\n<b>third</b>"), .agent],
        [.quota, .agent],
    ]

    private func drawn(_ messages: [ChatMessage]) -> [String] {
        messages.flatMap(\.blocks).map { block in
            switch block {
            case .markdown(let text): text
            case .injected(.sideSessionEvent(let event), _): event.kind == .message ? "message" : "quota"
            default: "\(block)"
            }
        }
    }

    @Test(arguments: mergedTurns)
    private func aMergedTurnShowsEachPartApartWhereverItSits(parts: [Part]) throws {
        let turn = OutgoingTurn(parts: parts.map(\.turnPart))
        let wire = turn.wire.plainText
        let expected = parts.map(\.drawn)

        let antigravity = AntigravityItemStore()
        let (live, reloaded) = (UUID(), UUID())
        antigravity.recordUserMessage(tabID: live, blocks: turn.transcriptBlocks)
        antigravity.applySessionUpdate(tabID: reloaded, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string(wire)])
        ]))
        #expect(drawn(try #require(antigravity.transcript(forTab: live)).messages) == expected)
        #expect(drawn(try #require(antigravity.transcript(forTab: reloaded)).messages) == expected)

        let codex = CodexItemStore()
        codex.upsert(tabID: live, item: .object([
            "id": .string("u"), "type": .string("userMessage"),
            "content": .array([.object(["type": .string("text"), "text": .string(wire)])])
        ]), turnID: "one", lifecycle: .completed)
        #expect(drawn(try #require(codex.transcript(forTab: live)).messages) == expected)

        let claude = try parsed(.object([
            "type": .string("user"), "uuid": .string("u1"), "isSidechain": .bool(false),
            "message": .object(["role": .string("user"), "content": .string(wire)])
        ]))
        #expect(drawn(claude) == expected)
        #expect(!pieces(claude).contains { $0.copySource?.contains("system-reminder") == true })
    }

    @Test func theUsersTextAboveANoteKeepsItsOwnBubble() {
        let event = SideSessionEvent(kind: .message, sessionID: "6F1C", name: "fix-login", text: "Hi")
        let result = pieces([message("m", .user, [
            .markdown("My question."),
            .injected(.sideSessionEvent(event), text: event.footer),
        ])])
        #expect(result.first?.wash == .bubble)
        #expect(result.map(\.segment) == result.map { _ in .single })
        #expect(result[1].topInset == dimensions.messageSpacing)
    }

    @Test func theQuotaNoteSpeaksForPlumeAndOnlySuggests() {
        #expect(Self.quotaNote.contains("Plume sent you this quota alert because this tab watches its Claude quota"))
        #expect(Self.quotaNote.contains("the user did not write it"))
        #expect(Self.quotaNote.contains("consider finishing or pausing cleanly and leaving a handoff"))
    }

    @Test func aBriefStillReadsAsItsPromptInAntigravity() {
        let turn = OutgoingTurn(parts: [.host(HostMessage(display: [.text("Look")], wire: [.text("Task:\nLook")]))])
        #expect(turn.transcriptBlocks == [.text("Look")])
    }

    @Test func aFooterWithoutTheUnrelatedMarkIsARelatedSessions() {
        let old = SideSessionEvent.decoding(body: #"{"event":"message","session_id":"6F1C","text":"Hi","from_parent":false}"#)
        #expect(!old.fromUnrelated)
        #expect(!old.footer.contains("from_unrelated"))
    }

    // MARK: - Notes with no text

    @Test func aReceivedNoteWithNoTextIsOnlyItsRow() {
        for fromParent in [true, false] {
            let result = pieces([message("m", .user, [sideNote(fromParent: fromParent, text: "")])])
            #expect(kinds(result) == ["row"])
            #expect(recipients(result).first?.joinsMessage == false)
        }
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
        #expect(result.map(\.wash) == [.agentBubble, .none, .bubble])
        #expect(result.map(\.segment) == [.single, .single, .single])
    }

    /// Notes that rode in front of the user's message draw as their own rows,
    /// outside the user's bubble, which holds only what the user typed and
    /// opens a message's gap below them.
    @Test func notesInFrontOfTheUsersTextDrawOutsideItsBubble() {
        let closed = SideSessionEvent(kind: .other, sessionID: "6F1C", name: "fix-login", text: "fix-login was closed")
        let report = SideSessionEvent(kind: .turnFinished, sessionID: "6F1C", name: "fix-login", text: "Done")
        let result = pieces([message("m", .user, [
            .injected(.sideSessionEvent(closed), text: closed.footer),
            .injected(.sideSessionEvent(report), text: report.footer),
            .markdown("And my question."),
        ])])
        #expect(result.map(\.kindName) == ["injected", "markdown.paragraph", "agentPeer", "markdown.paragraph"])
        #expect(result.map(\.wash) == [.none, .agentBubble, .none, .bubble])
        #expect(result.last?.topInset == dimensions.messageSpacing)
        #expect(result.last?.segment == .single)
        #expect(result.last?.messageCopySource == "And my question.")
    }

    /// The preamble Plume puts in front of the user's message, as the CLI
    /// writes it to disk and as it records a message delivered mid-turn.
    private static func preambleText() -> String {
        let child = ChildSessionFormats.Participant(sessionID: "6F1C", title: "Fix login", name: "fix-login")
        let notes = ChildSessionCoordinator.joined([
            .init(childID: UUID(), text: ChildSessionFormats.messageRemovedNote(recipient: child, text: "Run the tests", .closed), kind: .message),
            .init(childID: UUID(), text: ChildSessionFormats.messageFromChildNote(child: child, text: "Ready to merge"), kind: .message),
        ])
        return [[UserContentBlock.text(notes)], [.text("What next?")]].mergedIntoOneTurn.plainText
    }

    private func parsed(_ line: JSONValue) throws -> [ChatMessage] {
        TranscriptParser.parse(try JSONEncoder().encode(line)).messages
    }

    @Test(arguments: [false, true])
    func aPreambleReadBackFromTheTranscriptSplitsFromTheUsersText(deliveredMidTurn: Bool) throws {
        let text = JSONValue.string(Self.preambleText())
        let line: JSONValue = deliveredMidTurn
            ? .object([
                "type": .string("attachment"), "uuid": .string("u1"),
                "attachment": .object([
                    "type": .string("queued_command"), "commandMode": .string("prompt"),
                    "prompt": .array([.object(["type": .string("text"), "text": text])])
                ])
            ])
            : .object([
                "type": .string("user"), "uuid": .string("u1"), "isSidechain": .bool(false),
                "message": .object(["role": .string("user"), "content": text])
            ])
        let messages = try parsed(line)
        let blocks = messages.flatMap(\.blocks)
        #expect(blocks.count == 3)
        #expect(blocks.last == .markdown("What next?"))
        let result = pieces(messages)
        #expect(result.filter { $0.wash == .bubble }.map(\.copySource) == ["What next?"])
        #expect(result.contains { $0.kindName == "agentPeer" })
    }

    @Test func aCodexPreambleSplitsFromTheUsersText() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.upsert(tabID: tabID, item: .object([
            "id": .string("u"), "type": .string("userMessage"),
            "content": .array([.object(["type": .string("text"), "text": .string(Self.preambleText())])])
        ]), turnID: "one", lifecycle: .completed)
        let messages = try #require(store.transcript(forTab: tabID)).messages
        let result = pieces(messages)
        #expect(result.filter { $0.wash == .bubble }.map(\.copySource) == ["What next?"])
        #expect(result.first?.kindName == "injected")
    }

    /// Plume's wake footer is a `.other` note of instructions for the model,
    /// so it draws as one line, with no row for a peer and no bubble.
    @Test func theWakeFooterIsOneLine() throws {
        let kind = InjectedContent.classify(text: ChildSessionFormats.wakeFooter, isMeta: false)
        guard case .sideSessionEvent(let event) = kind else {
            Issue.record("expected a side-session event")
            return
        }
        #expect(event.kind == .other)
        #expect(AgentPeerLink(receiving: kind) == nil)
        let result = pieces([message("m", .user, [.injected(kind, text: ChildSessionFormats.wakeFooter)])])
        #expect(result.map(\.kindName) == ["injected"])
        #expect(result.allSatisfy { $0.wash != .agentBubble })
        #expect(ChatBlockSpacing.kind(of: .injected(kind, text: ChildSessionFormats.wakeFooter)) == .toolCall)
    }

    @Test func aMessageBetweenAgentsTakesABubblesSpacing() {
        let note = SideSessionEvent(kind: .message, sessionID: "6F1C", name: "fix-login", text: "Hi")
        #expect(ChatBlockSpacing.kind(of: .injected(.sideSessionEvent(note), text: note.footer)) == .bubbleOrMove)
        #expect(ChatBlockSpacing.kind(of: send("t1", to: "a1", "Re-run it.")) == .bubbleOrMove)
        #expect(ChatBlockSpacing.kind(of: send("t1", to: "a1", "Re-run it.", didFail: true)) == .toolCall)
    }

    private func subagent(_ id: String, name: String? = nil, description: String? = nil, modifiedAt: Date? = nil) -> SubagentTranscript {
        SubagentTranscript(
            id: id,
            transcript: Transcript(),
            modifiedAt: modifiedAt,
            descriptor: SubagentDescriptor(description: description, name: name)
        )
    }

    @Test func aSubagentIsFoundByIdNameOrDescription() {
        let subagents = [
            subagent("a1", name: "reviewer", description: "Review the diff", modifiedAt: Date(timeIntervalSince1970: 1)),
            subagent("a2", description: "Review the diff", modifiedAt: Date(timeIntervalSince1970: 2)),
            subagent("a3", description: "Lint", modifiedAt: Date(timeIntervalSince1970: 0)),
        ]
        #expect(ChatSubagentOpener.subagent(named: "a3", in: subagents)?.id == "a3")
        #expect(ChatSubagentOpener.subagent(named: "reviewer", in: subagents)?.id == "a1")
        #expect(ChatSubagentOpener.subagent(named: "Review the diff", in: subagents)?.id == "a2")
        #expect(ChatSubagentOpener.subagent(named: "nope", in: subagents) == nil)
    }

    /// A workflow agent's label is the script's, so only its id finds it.
    @Test func theOpenerFindsAWorkflowsAgentByIDOnly() {
        let run = WorkflowRun(
            id: "wf_1", status: .working,
            phases: [WorkflowRun.Phase(title: nil, agents: [subagent("w1", description: "reviewer")])],
            totalCount: 1
        )
        let opener = ChatSubagentOpener(
            tabID: UUID(), subagents: { [subagent("a1", name: "reviewer")] }, open: { _ in }, workflowRuns: { ["wf_1": run] }
        )
        #expect(opener.subagent(named: "w1")?.id == "w1")
        #expect(opener.subagent(named: "reviewer")?.id == "a1")
        let alone = ChatSubagentOpener(tabID: UUID(), subagents: { [] }, open: { _ in }, workflowRuns: { ["wf_1": run] })
        #expect(alone.subagent(named: "reviewer") == nil)
    }

    @Test func theSpawnScannerKeepsTheAgentsName() {
        let lines = #"""
        {"type":"assistant","uuid":"a1","message":{"role":"assistant","id":"m1","content":[{"type":"tool_use","id":"toolu_1","name":"Agent","input":{"description":"Review","name":"reviewer","prompt":"Go"}}]}}
        {"type":"user","uuid":"u1","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"Launched.\nagentId: a42"}]}}
        """#
        #expect(SubagentSpawnScanner.descriptors(in: Data(lines.utf8))["a42"]?.name == "reviewer")
    }
}
