import Foundation
import Testing
@testable import Plume

/// A finished turn folds its work behind one toggle row; a live one shows its
/// text and folds each run of work between into a group row, the newest of
/// which names what it is doing in place of the working indicator. A turn
/// ends where the agent paused, so input after the pause opens the next one;
/// only the reply that ended it, notices and questions stay; and the setting
/// turns the default off.
@MainActor
struct ChatTurnCollapseTests {
    private typealias Toggle = ChatTurnCollapse.Toggle

    private let dimensions = Dimensions(bodySize: 13)
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private func message(
        _ id: String,
        _ role: ChatMessage.Role,
        _ blocks: [ChatBlock],
        at seconds: TimeInterval? = nil,
        stop: String? = nil,
        isLive: Bool = false
    ) -> ChatMessage {
        ChatMessage(
            id: id, role: role, blocks: blocks, timestamp: seconds.map { start.addingTimeInterval($0) },
            stopReason: stop, isLive: isLive
        )
    }

    private let endTurn = "end_turn"

    private func toolCall(
        _ id: String, interactive: InteractiveToolPayload? = nil, result: String? = nil, answeredAt: Date? = nil
    ) -> ChatBlock {
        var call = ToolCall(
            id: id,
            name: "Read",
            summary: ToolCallSummary(name: "Read", detail: "a file"),
            input: .json("{}"),
            interactive: interactive,
            result: result
        )
        call.answeredAt = answeredAt
        return .toolCall(call)
    }

    /// Two turns: the first finished and followed by the second's prompt.
    private var conversation: [ChatMessage] {
        [
            message("u1", .user, [.markdown("Fix the build")], at: 0),
            message("a1", .assistant, [.thinking("hm"), .markdown("Looking."), toolCall("t1")], at: 2),
            message("a2", .assistant, [toolCall("t2")], at: 30),
            message("a3", .assistant, [.thinking("ok"), .markdown("Fixed it.\n\nAll green.")], at: 94, stop: endTurn),
            message("u2", .user, [.markdown("Thanks")], at: 200),
            message("a4", .assistant, [toolCall("t3"), .markdown("You're welcome.")], at: 205, stop: endTurn)
        ]
    }

    private func pieces(
        _ messages: [ChatMessage],
        status: TaskStatus = .awaitingReply,
        policy: ChatTurnCollapse.Policy = ChatTurnCollapse.Policy()
    ) -> [ChatPiece] {
        ChatPieceSplitter.pieces(
            for: messages,
            status: status,
            hiddenToolUseIDs: [],
            turns: ChatTurnCollapse.plan(for: messages, status: status, policy: policy),
            dimensions: dimensions
        )
    }

    // MARK: - Grouping

    @Test func aTurnIsTheWorkAfterAUserMessage() {
        let plan = ChatTurnCollapse.plan(for: conversation, status: .awaitingReply, policy: .init())
        #expect(plan.members["a1"]?.turnKey == "u1")
        #expect(plan.members["a3"]?.turnKey == "u1")
        #expect(plan.members["a4"]?.turnKey == "u2")
        #expect(plan.members["u1"] == nil)
        #expect(Set(plan.toggles.keys) == ["a1", "a4"])
    }

    @Test func workBeforeAnyUserMessageIsNoTurn() {
        let messages = [message("a0", .assistant, [toolCall("t0"), .markdown("Hi")])]
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.members.isEmpty)
        #expect(plan.toggles.isEmpty)
    }

    @Test func turnKeyMapsAMessageToItsTurn() {
        #expect(ChatTurnCollapse.turnKey(containing: "a2", in: conversation) == "u1")
        #expect(ChatTurnCollapse.turnKey(containing: "a4", in: conversation) == "u2")
        #expect(ChatTurnCollapse.turnKey(containing: "u2", in: conversation) == nil)
    }

    // MARK: - What collapses

    @Test func aCollapsedTurnShowsItsRowAndFinalReplyOnly() {
        let result = pieces(conversation)
        #expect(result.map(\.id) == [
            "u1/0/0", "u1/turn", "a3/1/0", "a3/1/1",
            "u2/0/0", "u2/turn", "a4/1/0"
        ])
        #expect(result[1].content == .turnToggle(Toggle(turnKey: "u1", isExpanded: false, duration: 94)))
        #expect(result[5].content == .turnToggle(Toggle(turnKey: "u2", isExpanded: false, duration: 5)))
    }

    @Test func aCollapsedTurnBuildsNoPiecesForItsHiddenMessages() {
        let result = pieces(conversation)
        #expect(!result.contains { $0.messageID == "a1" || $0.messageID == "a2" })
    }

    /// An expanded turn shows its work in two steps, as a live one does:
    /// its text, and each run between behind a collapsed group.
    @Test func expandingShowsTheTurnInTwoSteps() {
        let expanded = pieces(conversation, policy: .init(overrides: ["u1": true, "u2": true]))
        #expect(expanded.map(\.id) == [
            "u1/0/0", "u1/turn", "a1/0/group", "a1/1/0", "a1/2/group", "a3/1/0", "a3/1/1",
            "u2/0/0", "u2/turn", "a4/0/group", "a4/1/0"
        ])
        let collapsed = pieces(conversation)
        #expect(Set(collapsed.map(\.id)).isSubset(of: Set(expanded.map(\.id))))
    }

    @Test func expandingEveryGroupRestoresEveryPieceAfterTheRow() {
        let groups = ["u1": ["a1/0/group": true, "a1/2/group": true], "u2": ["a4/0/group": true]]
        let expanded = pieces(conversation, policy: .init(overrides: ["u1": true, "u2": true], groupOverrides: groups))
        let plain = ChatPieceSplitter.pieces(for: conversation, status: .awaitingReply, hiddenToolUseIDs: [], dimensions: dimensions)
        let rows: Set<String> = ["u1/turn", "u2/turn", "a1/0/group", "a1/2/group", "a4/0/group"]
        #expect(expanded.filter { !rows.contains($0.id) }.map(\.id) == plain.map(\.id))
        #expect(expanded.firstIndex { $0.id == "u1/turn" } == 1)
    }

    /// A group the reader opened while the turn worked keeps its id, so
    /// it is still open when they expand the finished turn.
    @Test func aGroupOpenedWhileLiveStaysOpenOnceFinished() {
        let groups = ["u1": ["a1/2/group": true]]
        let live = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init(groupOverrides: groups))
        #expect(live.newest.liveGroup?.isExpanded == true)
        let finished = liveTurn + [message("a9", .assistant, [.markdown("Done.")], at: 40, stop: endTurn)]
        let collapsed = ChatTurnCollapse.plan(for: finished, status: .awaitingReply, policy: .init(groupOverrides: groups))
        #expect(collapsed.member("a1")?.groups.isEmpty == true)
        let expanded = ChatTurnCollapse.plan(
            for: finished, status: .awaitingReply, policy: .init(overrides: ["u1": true], groupOverrides: groups)
        )
        #expect(expanded.member("a1")?.groups[0]?.isExpanded == false)
        #expect(expanded.member("a1")?.groups[2]?.isExpanded == true)
        #expect(expanded.member("a1")?.groups[2]?.activity == nil)
        #expect(expanded.member("a1")?.hiddenBlocks == [0])
    }

    @Test func workPiecesAndTheRowCarryTheTurnKey() {
        let expanded = pieces(conversation, policy: .init(overrides: ["u1": true]))
        #expect(expanded.filter { ["a1", "a2", "a3", "u1/turn"].contains($0.messageID) }.allSatisfy { $0.turnKey == "u1" })
        #expect(expanded.filter { $0.role == .user }.allSatisfy { $0.turnKey == nil })
    }

    @Test func pieceIDsStayUniqueWithTheRow() {
        for policy in [ChatTurnCollapse.Policy(), .init(overrides: ["u1": true, "u2": false])] {
            let result = pieces(conversation, policy: policy)
            #expect(Set(result.map(\.id)).count == result.count)
        }
    }

    @Test func noticesAndQuestionsStayVisible() {
        let question = InteractiveToolPayload.questions([])
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1"), toolCall("q", interactive: question)], at: 1),
            message("n1", .notice, [.notice(ChatNotice(kind: .error, title: "Overloaded", detail: nil))], at: 2),
            message("a2", .assistant, [.markdown("Done")], at: 3),
            message("u2", .user, [.markdown("Next")], at: 9)
        ]
        let result = pieces(messages)
        #expect(result.map(\.id) == ["u1/0/0", "u1/turn", "a1/1", "n1/0", "a2/0/0", "u2/0/0"])
    }

    private func sendFile(_ id: String, _ path: String, failed: Bool = false, display: String = "render") -> ChatBlock {
        let input: [String: JSONValue] = ["files": .array([.string(path)]), "display": .string(display)]
        return .toolCall(ToolCall(
            id: id,
            name: "SendUserFile",
            summary: ToolCallSummary(name: "SendUserFile", detail: path),
            input: .json("{}"),
            didFail: failed,
            sentFiles: SentUserFiles(name: "SendUserFile", input: input)
        ))
    }

    @Test func aTurnsMediaStaysVisible() {
        let pixel = ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")
        let messages = [
            message("u1", .user, [.markdown("Go"), .image(pixel)], at: 0),
            message("a1", .assistant, [
                toolCall("t1"), .image(pixel), sendFile("v", "/tmp/demo.mov"),
                sendFile("p", "/tmp/shot.png"), sendFile("d", "/tmp/notes.txt"),
                sendFile("f", "/tmp/bad.png", failed: true), sendFile("x", "/tmp/shot.png", display: "attach")
            ], at: 1),
            message("a2", .assistant, [.markdown("Done")], at: 3, stop: endTurn),
            message("u2", .user, [.markdown("Next")], at: 9)
        ]
        let hidden = ChatTurnCollapse.fold(of: messages[0...2], replyIsFinal: true).hiddenBlocks
        #expect(hidden["a1"] == IndexSet([0, 4, 5, 6]))
        #expect(hidden["u1"] == nil)
    }

    @Test func aWorktreeMoveStaysVisible() {
        var move = ToolCall(
            id: "w", name: "EnterWorktree", summary: ToolCallSummary(name: "EnterWorktree", detail: nil), input: .json("{}")
        )
        move.directoryMove = DirectoryMove(path: "/wt", isWorktreeMove: true)
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1"), .toolCall(move)], at: 1),
            message("a2", .assistant, [.markdown("Done")], at: 3),
            message("u2", .user, [.markdown("Next")], at: 9)
        ]
        let result = pieces(messages)
        #expect(result.map(\.id) == ["u1/0/0", "u1/turn", "a1/1", "a2/0/0", "u2/0/0"])
    }

    @Test func aTurnWithNoFinalTextHidesAllItsWork() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Starting"), toolCall("t1")], at: 1),
            message("u2", .user, [.injected(.interrupted, text: "[Request interrupted by user]")], at: 4),
            message("u3", .user, [.markdown("Try again")], at: 9)
        ]
        let result = pieces(messages)
        #expect(result.map(\.id) == ["u1/0/0", "u1/turn", "u2/0", "u3/0/0"])
    }

    @Test func anInterruptedTurnStaysCollapsed() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Starting"), toolCall("t1")], at: 1),
            message("u2", .user, [.injected(.interrupted, text: "[Request interrupted by user]")], at: 4)
        ]
        for status in [TaskStatus.interrupted, .working] {
            let plan = ChatTurnCollapse.plan(for: messages, status: status, policy: .init())
            #expect(plan.toggle(before: "a1") == Toggle(turnKey: "u1", isExpanded: false, duration: 1))
            #expect(plan.member("a1")?.hiddenBlocks.isEmpty == false)
        }
    }

    /// "Fixed it." ended the turn, so the background task waking the agent
    /// after it opens a turn of its own, and each keeps its reply.
    @Test func aWakeUpAfterThePauseOpensItsOwnTurn() {
        let messages = [
            message("u1", .user, [.markdown("Fix the build")], at: 0),
            message("a1", .assistant, [.thinking("hm"), toolCall("t1")], at: 1, stop: "tool_use"),
            message("a2", .assistant, [.markdown("Fixed it.")], at: 5, stop: endTurn),
            injected("note", .taskNotification, at: 60),
            message("a3", .assistant, [toolCall("t2"), .markdown("The build passed.")], at: 61, stop: endTurn),
            message("u2", .user, [.markdown("Thanks")], at: 90)
        ]
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "a2/0/0", "note/0", "note/turn", "a3/1/0", "u2/0/0"])
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggle(before: "a1")?.duration == 5)
        #expect(plan.toggle(before: "a3")?.duration == 1)
        #expect(ChatTurnCollapse.turnKey(containing: "a3", in: messages) == "note")
        #expect(ChatTurnCollapse.turnKey(containing: "note", in: messages) == nil)
    }

    /// The task reported back while the agent was still working, so it
    /// joins that turn rather than opening one.
    @Test func inputBeforeThePauseStaysInTheTurn() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Checking."), toolCall("t1", result: "ok")], at: 1, stop: "tool_use"),
            injected("note", .taskNotification, at: 2),
            message("a2", .assistant, [toolCall("t2", result: "ok"), .markdown("Done.")], at: 5, stop: endTurn)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.member("note")?.turnKey == "u1")
        #expect(plan.member("a2")?.turnKey == "u1")
        #expect(ChatTurnCollapse.openerIndices(in: messages) == [0])
    }

    @Test func anAgentsMessageAfterThePauseOpensATurn() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1", result: "ok"), .markdown("Done.")], at: 1, stop: endTurn),
            injected("peer", .agentMessage(name: "child"), at: 30),
            message("a2", .assistant, [toolCall("t2"), .markdown("Thanks, child.")], at: 31, stop: endTurn)
        ]
        #expect(ChatTurnCollapse.openerIndices(in: messages) == [0, 2])
        #expect(ChatTurnCollapse.turnKey(containing: "a2", in: messages) == "peer")
        let working = Array(messages.prefix(3)) + [message("a2", .assistant, [toolCall("t2")], at: 31)]
        let live = ChatTurnCollapse.plan(for: working, status: .working, policy: .init())
        #expect(live.toggle(before: "a1") != nil)
        #expect(live.toggle(before: "a2") == nil)
        #expect(live.newest.live?.turnKey == "peer")
    }

    /// An interruption ends the turn too, so input after it opens the next.
    @Test func inputAfterAnInterruptionOpensATurn() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Starting"), toolCall("t1")], at: 1, stop: "tool_use"),
            injected("i", .interrupted, at: 4),
            injected("note", .taskNotification, at: 9),
            message("a2", .assistant, [toolCall("t2"), .markdown("Stopped.")], at: 10)
        ]
        #expect(ChatTurnCollapse.openerIndices(in: messages) == [0, 2, 3])
        #expect(ChatTurnCollapse.turnKey(containing: "a2", in: messages) == "note")
    }

    /// Prose written between calls hides; only the reply that ended the
    /// turn stays.
    @Test func aCollapsedTurnShowsOnlyTheReplyThatEndedIt() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Looking."), toolCall("t0", result: "ok")], at: 1, stop: "tool_use"),
            injected("note", .taskNotification, at: 2),
            message("a2", .assistant, [.markdown("Checking again."), toolCall("t1", result: "ok")], at: 3, stop: "tool_use"),
            message("a3", .assistant, [.markdown("All done.")], at: 9, stop: endTurn),
            message("u2", .user, [.markdown("Thanks")], at: 20)
        ]
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "a3/0/0", "u2/0/0"])
    }

    /// The closing row of "Done." lost its stop reason, as streamed rows
    /// often do, but nothing was left to run, so the notification after it
    /// opens a turn and the reply the reader saw stays.
    @Test func inputAfterAReplyWithNoStopReasonOpensATurn() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1", result: "ok")], at: 1, stop: "tool_use"),
            message("a2", .assistant, [.markdown("Done.")], at: 2),
            injected("note", .taskNotification, at: 60),
            message("a3", .assistant, [toolCall("t2", result: "ok"), .markdown("Checked.")], at: 61, stop: endTurn)
        ]
        #expect(ChatTurnCollapse.openerIndices(in: messages) == [0, 3])
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "a2/0/0", "note/0", "note/turn", "a3/1/0"])
    }

    /// The agent wrote a reply, then went on after a notice and was cut off
    /// mid-call: the finished turn keeps the reply rather than nothing.
    @Test func aFinishedTurnKeepsItsLatestReplyWithoutAStopReason() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1", result: "ok"), .markdown("Here's the plan.")], at: 1),
            message("n", .notice, [.notice(ChatNotice(kind: .error, title: "Overloaded", detail: nil))], at: 2),
            message("a2", .assistant, [toolCall("t2")], at: 3),
            injected("i", .interrupted, at: 4)
        ]
        #expect(pieces(messages, status: .interrupted).map(\.id) == ["u1/0/0", "u1/turn", "a1/1/0", "n/0", "i/0"])
    }

    /// No row ended the turn, so the text it was cut off writing stays.
    @Test func anInterruptedTurnShowsItsLastText() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.thinking("hm"), toolCall("t1", result: "ok")], at: 1, stop: "tool_use"),
            message("a2", .assistant, [.markdown("The answer is")], at: 3),
            injected("i", .interrupted, at: 4)
        ]
        #expect(pieces(messages, status: .interrupted).map(\.id) == ["u1/0/0", "u1/turn", "a2/0/0", "i/0"])
    }

    /// A live collapsed turn shows its text and folds each run of work
    /// between it; the reply that ends the turn folds the rest away.
    @Test func aLiveCollapsedTurnShowsItsTextBetweenGroups() {
        var messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.thinking("hm"), .markdown("Let me check."), toolCall("t1", result: "ok")], at: 1, stop: "tool_use"),
            message("a2", .assistant, [.markdown("Found it.")], at: 3, isLive: true)
        ]
        #expect(pieces(messages, status: .working).map(\.id)
            == ["u1/0/0", "a1/0/group", "a1/1/0", "a1/2/group", "a2/0/0", ChatPieceSplitter.workingID])
        messages[2].stopReason = endTurn
        #expect(pieces(messages, status: .working).map(\.id) == ["u1/0/0", "u1/turn", "a2/0/0"])
    }

    /// Once the tab's turn is over the reply shows, though the list holds
    /// the status open while it reveals.
    @Test func aReplyHeldOpenByItsRevealStaysShown() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1", result: "ok"), .markdown("Done.")], at: 1)
        ]
        let held = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init(), replyIsFinal: true)
        #expect(held.member("a1")?.hiddenBlocks == [0])
        let live = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        #expect(live.member("a1")?.hiddenBlocks == [0])
        #expect(live.member("a1")?.groups[0] != nil)
    }

    /// The row reads "Worked for …" as the reply starts revealing, rather
    /// than holding the last call's label until the reveal settles.
    @Test func aReplyHeldOpenByItsRevealStopsTheLiveLabel() throws {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1", result: "ok")], at: 1, stop: "tool_use"),
            message("a2", .assistant, [.markdown("Done.")], at: 14)
        ]
        let held = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init(), replyIsFinal: true)
        let toggle = try #require(held.newest.toggles["a1"])
        #expect(toggle.activity == nil)
        #expect(toggle.duration == 14)
        #expect(held.newest.isEndedByReply)
    }

    /// The tab reports the turn over before the transcript has the reply the
    /// stream finished, then the transcript catches up. Both builds read the
    /// duration the live clock last showed, so the row wipes once. The times
    /// are from a real Haiku turn: its last call at 11.14 s, its reply's row
    /// at 15.42 s, and the stream's copy of that row a moment later.
    @Test func aFinishedReplyStillOnTheStreamCountsToWhenItWasWritten() throws {
        let work = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1", result: "ok")], at: 6, stop: "tool_use"),
            message("a2", .assistant, [toolCall("t2", result: "ok")], at: 11.14, stop: "tool_use")
        ]
        let live = ChatStreamHandoff.LiveMessage(id: "a3", text: "Done.", writtenAt: start.addingTimeInterval(15.45))
        let streamed = ChatStreamHandoff.merge(work, live: live)
        let first = try #require(
            ChatTurnCollapse.plan(for: streamed, status: .awaitingReply, policy: .init(), replyIsFinal: true)
                .newest.toggles["a1"]?.duration
        )
        let written = work + [message("a3", .assistant, [.markdown("Done.")], at: 15.42, stop: endTurn)]
        let settled = try #require(
            ChatTurnCollapse.plan(for: written, status: .awaitingReply, policy: .init(), replyIsFinal: true)
                .newest.toggles["a1"]?.duration
        )
        #expect(ChatTurnCollapse.formatted(first) == "15s")
        #expect(ChatTurnCollapse.formatted(settled) == "15s")
    }

    /// A reply written as a thinking row and then a text row ends the turn
    /// at the text, which the clock counted up to.
    @Test func aTurnEndsWhenItsReplysLastRowWasWritten() {
        let reply = ChatMessage(
            id: "a1", role: .assistant, blocks: [.thinking("hm"), .markdown("Done.")],
            timestamp: start.addingTimeInterval(4), lastWrittenAt: start.addingTimeInterval(9), stopReason: endTurn
        )
        #expect(ChatTurnCollapse.duration(from: start, through: [reply][...]) == 9)
    }

    @Test func aTurnWithNothingToHideGetsNoRow() {
        let messages = [
            message("u1", .user, [.markdown("Hi")], at: 0),
            message("a1", .assistant, [.markdown("Hello")], at: 1),
            message("u2", .user, [.markdown("Bye")], at: 2)
        ]
        #expect(!pieces(messages).contains { $0.id == "u1/turn" })
    }

    // MARK: - When it collapses

    @Test func theNewestTurnCollapsesAsSoonAsItFinishes() {
        let result = pieces(Array(conversation.prefix(4)))
        #expect(result.first { $0.id == "u1/turn" }?.content == .turnToggle(Toggle(turnKey: "u1", isExpanded: false, duration: 94)))
        #expect(!result.contains { $0.messageID == "a1" })
    }

    /// A message sent into the running turn ends the turn there, the same
    /// as the transcript's copy of it will, so the row does not change
    /// shape when the copy takes over.
    @Test func aMessageSentIntoTheRunningTurnSplitsIt() {
        let steered = Array(conversation.prefix(3)) + [
            message("plume.optimistic.sent.x", .user, [.markdown("Also this")], at: 40)
        ]
        let plan = ChatTurnCollapse.plan(for: steered, status: .working, policy: .init())
        #expect(plan.toggles["a1"]?.isExpanded == false)
    }

    /// The transcript holds the reply to a slash command whose row the
    /// optimistic one never matched, so that row no longer finishes the turn.
    @Test func anOptimisticRowTheTranscriptRepliedPastOpensNoTurn() {
        let command = [
            message("u2", .user, [.injected(.slashCommand(name: "/review"), text: "<command-name>/review</command-name>")], at: 120),
            message("a4", .assistant, [toolCall("t4")], at: 125)
        ]
        let stale = Array(conversation.prefix(4)) + command + [
            message("plume.optimistic.sent.x", .user, [.markdown("/review")], at: 119)
        ]
        let plan = ChatTurnCollapse.plan(for: stale, status: .working, policy: .init())
        #expect(plan.toggle(before: "a4") == nil)
        #expect(plan.newest.live?.turnKey == "u2")
        #expect(plan.member("plume.optimistic.sent.x")?.turnKey == "u2")
        #expect(ChatTurnCollapse.turnKey(containing: "plume.optimistic.sent.x", in: stale) == "u2")

        var fresh = stale
        fresh[fresh.count - 1] = message("plume.optimistic.sent.x", .user, [.markdown("Next")], at: 130)
        let finished = ChatTurnCollapse.plan(for: fresh, status: .working, policy: .init()).toggle(before: "a4")
        #expect(finished?.isExpanded == false)
        #expect(finished?.activity == nil)
    }

    /// Codex items carry no timestamps, and later ones land below an
    /// anchored steer row, so the row keeps the boundary however much is
    /// written after it.
    @Test func anAnchoredSteerRowKeepsItsBoundary() {
        var steer = message("plume.optimistic.sent.x", .user, [.markdown("Also this")], at: 40)
        steer.isAnchored = true
        let messages = [
            message("c1", .user, [.markdown("Fix the build")]),
            message("c2", .assistant, [toolCall("t1")]),
            steer,
            message("c3", .assistant, [toolCall("t2")]),
            message("c4", .assistant, [.markdown("Done.")])
        ]

        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())

        #expect(plan.member("c3")?.turnKey == steer.id)
        #expect(plan.member("c4")?.turnKey == steer.id)
        #expect(plan.member("c2")?.turnKey == "c1")
        #expect(ChatTurnCollapse.turnKey(containing: steer.id, in: messages) == nil)
    }

    /// Without the anchor exception, a newer reply would demote the row to
    /// a line inside the newest turn.
    @Test func anAnchoredRowOpensATurnPastANewerReply() {
        var sentRow = message("plume.optimistic.sent.x", .user, [.markdown("Next")], at: 100)
        sentRow.isAnchored = true
        let messages = Array(conversation.prefix(4)) + [sentRow, message("a5", .assistant, [toolCall("t5"), .markdown("On it.")], at: 150)]

        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())

        #expect(plan.toggle(before: "a1")?.isExpanded == false)
        #expect(plan.member("a5")?.turnKey == sentRow.id)
    }

    /// The reconciler appends a row whose anchors are all gone, so it is
    /// held to the timestamp rule like a row that never had one.
    @Test func aRowWhoseAnchorsAreGoneFollowsTheTimestampRule() {
        let row = OptimisticSentMessage(
            blocks: [.text("Next")], anchorID: "gone", liveAnchorID: "gone-too",
            sentAt: start.addingTimeInterval(100)
        )
        let transcript = Array(conversation.prefix(4)) + [message("a5", .assistant, [toolCall("t5"), .markdown("On it.")], at: 150)]

        let messages = OptimisticChatReconciler.messages(transcript: transcript, pending: nil, sent: [row])

        #expect(messages.last?.id == row.id)
        #expect(messages.last?.isAnchored == false)
        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        #expect(plan.member(row.id)?.turnKey == "u1")
    }

    /// The live reply is not in the transcript yet, so the row is placed by
    /// the row it was sent after.
    @Test func aRowPlacedByItsFallbackAnchorOpensATurn() {
        let row = OptimisticSentMessage(
            blocks: [.text("Next")], anchorID: "a3", liveAnchorID: "streaming",
            sentAt: start.addingTimeInterval(100)
        )
        let transcript = Array(conversation.prefix(4)) + [message("a5", .assistant, [toolCall("t5"), .markdown("On it.")], at: 150)]

        let messages = OptimisticChatReconciler.messages(transcript: transcript, pending: nil, sent: [row])

        #expect(messages.map(\.id) == ["u1", "a1", "a2", "a3", row.id, "a5"])
        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        #expect(plan.toggle(before: "a1")?.isExpanded == false)
        #expect(plan.member("a5")?.turnKey == row.id)
    }

    @Test func aTurnParkedOnAQuestionWaitsForYou() {
        let plan = ChatTurnCollapse.plan(for: Array(conversation.prefix(4)), status: .questionAsked, policy: .init())
        #expect(plan.newest.live?.activity == .waitingForYou)
        #expect(plan.toggles["a1"] == nil)
        #expect(plan.finishedMessageIDs.isEmpty)
    }

    /// A reply still streaming folds its turn once it ends it, and its text
    /// still reveals rather than settling.
    @Test func aLiveReplyFoldsItsTurnButKeepsRevealing() {
        var messages = conversation
        messages[5].isLive = true
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.newest.live == nil)
        #expect(plan.toggles["a4"]?.isExpanded == false)
        #expect(!plan.finishedMessageIDs.contains("a4"))
        messages[5].stopReason = nil
        let streaming = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(streaming.newest.live?.activity == .working)
        #expect(streaming.toggles["a4"] == nil)
    }

    @Test func anOptimisticRowCollapsesTheTurnBeforeIt() {
        let sent = conversation.prefix(4) + [message("plume.optimistic.sent.x", .user, [.markdown("Next")], at: 120)]
        let result = pieces(Array(sent), status: .working)
        #expect(result.first { $0.id == "u1/turn" }?.content == .turnToggle(Toggle(turnKey: "u1", isExpanded: false, duration: 94)))
    }

    // MARK: - Questions and plans

    private var question: InteractiveToolPayload {
        .questions([.init(header: "Approach", question: "Which approach?", multiSelect: false, options: [])])
    }

    /// The work before a question, then the work after its answer.
    private func askedTurn(answered: Bool) -> [ChatMessage] {
        var messages = [
            message("u1", .user, [.markdown("Fix it")], at: 0),
            message("a1", .assistant, [.thinking("hm"), toolCall("t1", result: "ok")], at: 2),
            message("a2", .assistant, [.markdown("One question."), toolCall("q", interactive: question, result: answered ? "Fast" : nil)], at: 10)
        ]
        if answered {
            messages += [
                message("a3", .assistant, [toolCall("t2", result: "ok")], at: 70),
                message("a4", .assistant, [.markdown("Done.")], at: 100, stop: endTurn)
            ]
        }
        return messages
    }

    @Test func aQuestionEndsItsTurn() {
        let messages = askedTurn(answered: false)
        let plan = ChatTurnCollapse.plan(for: messages, status: .questionAsked, policy: .init())
        #expect(plan.toggle(before: "a1") == Toggle(turnKey: "u1", isExpanded: false, duration: 10))
        #expect(plan.newest.live == nil)
        #expect(plan.member("a2")?.turnKey == "u1")
        #expect(plan.member("a2")?.hiddenBlocks.isEmpty == true)
        #expect(Set(["a1", "a2"]).isSubset(of: plan.finishedMessageIDs))
        #expect(pieces(messages, status: .questionAsked).map(\.id) == ["u1/0/0", "u1/turn", "a2/0/0", "a2/1"])
    }

    /// The text before the question stays with it even when an earlier
    /// message wrote it, and only up to the work before that text.
    @Test func theTextBeforeAQuestionStaysAsItsContext() {
        let messages = [
            message("u1", .user, [.markdown("Fix it")], at: 0),
            message("a1", .assistant, [.markdown("Looking."), toolCall("t1", result: "ok"), .markdown("Two ways to go.")], at: 2),
            message("a2", .assistant, [toolCall("q", interactive: question)], at: 10)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .questionAsked, policy: .init())
        #expect(plan.member("a1")?.hiddenBlocks == [0, 1])
        #expect(pieces(messages, status: .questionAsked).map(\.id) == ["u1/0/0", "u1/turn", "a1/2/0", "a2/0"])
    }

    @Test func theAnswerOpensATurnKeyedByTheQuestion() {
        let messages = askedTurn(answered: true)
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggle(before: "a1")?.turnKey == "u1")
        #expect(plan.toggle(before: "a3") == Toggle(turnKey: "q", isExpanded: false, duration: 30))
        #expect(plan.member("a4")?.turnKey == "q")
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "a2/0/0", "a2/1", "q/turn", "a4/0/0"])
        #expect(ChatTurnCollapse.turnKey(containing: "a2", in: messages) == "u1")
        #expect(ChatTurnCollapse.turnKey(containing: "a3", in: messages) == "q")
    }

    /// The turn counts from the answer, live and finished alike, never
    /// from the question, and a permission prompt later in the turn
    /// restarts the tab's clock without moving it.
    @Test func theTurnAfterAnAnswerCountsFromTheAnswer() {
        let answered = start.addingTimeInterval(55)
        var messages = askedTurn(answered: true)
        messages[2].blocks[1] = toolCall("q", interactive: question, result: "Fast", answeredAt: answered)

        var waiting = ChatTurnCollapse.plan(for: Array(messages.prefix(3)), status: .working, policy: .init())
        waiting.anchorLiveClock(workStartedAt: start.addingTimeInterval(56))
        #expect(waiting.liveTurnStartedAt == answered)

        var live = Array(messages.dropLast())
        live[3].isLive = true
        var running = ChatTurnCollapse.plan(for: live, status: .working, policy: .init())
        running.anchorLiveClock(workStartedAt: start.addingTimeInterval(90))
        #expect(running.newest.live?.turnKey == "q")
        #expect(running.liveTurnStartedAt == answered)
        #expect(running.newest.liveGroup?.startedAt == start.addingTimeInterval(70))

        let finished = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(finished.toggle(before: "a3")?.duration == 45)
    }

    /// With no time for the answer, the live clock is the tab's and the
    /// finished turn counts from the agent's first message.
    @Test func anUndatedAnswerFallsBackToTheTabsClock() {
        var live = askedTurn(answered: true)
        live.removeLast()
        live[3].isLive = true
        let running = ChatTurnCollapse.plan(for: live, status: .working, policy: .init())
        #expect(running.liveTurnStartedAt == nil)
        #expect(running.newest.liveGroup?.startedAt == start.addingTimeInterval(70))
        let finished = ChatTurnCollapse.plan(for: askedTurn(answered: true), status: .awaitingReply, policy: .init())
        #expect(finished.toggle(before: "a3")?.duration == 30)
    }

    @Test func aPlanEndsItsTurnToo() {
        var messages = askedTurn(answered: true)
        messages[2].blocks[1] = toolCall("p", interactive: .plan(markdown: "# Plan", filePath: nil), result: "Approved")
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggle(before: "a3")?.turnKey == "p")
    }

    /// A subagent's call and a permission prompt earn no bookmark, so
    /// neither ends a turn.
    @Test func otherKeptCallsDoNotEndATurn() {
        let agent = ChatBlock.toolCall(ToolCall(
            id: "ag", name: "Agent", summary: ToolCallSummary(name: "Agent", detail: "explore"), input: .json("{}"), result: "ok"
        ))
        var messages = askedTurn(answered: true)
        messages[2].blocks[1] = agent
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggles.count == 1)
        #expect(plan.member("a4")?.turnKey == "u1")
        let parked = ChatTurnCollapse.plan(for: Array(messages.prefix(3)), status: .permissionNeeded, policy: .init())
        #expect(parked.newest.live?.turnKey == "u1")
    }

    // MARK: - Lines the user did not send

    private func injected(_ id: String, _ kind: InjectedContent, at seconds: TimeInterval) -> ChatMessage {
        message(id, .user, [.injected(kind, text: "<\(id)>")], at: seconds)
    }

    @Test func aLineTheUserDidNotSendJoinsTheTurn() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1")], at: 1),
            injected("skill", .skill(name: "review"), at: 2),
            message("a2", .assistant, [toolCall("t2"), .markdown("Done")], at: 5)
        ]
        let running = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        #expect(running.newest.live?.turnKey == "u1")
        #expect(running.members["skill"]?.turnKey == "u1")
        #expect(running.members["a2"]?.turnKey == "u1")
        #expect(ChatTurnCollapse.turnKey(containing: "skill", in: messages) == "u1")
        #expect(ChatTurnCollapse.turnKey(containing: "u1", in: messages) == nil)

        let finished = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(finished.toggles["a1"]?.duration == 5)
    }

    /// A background task reporting back after the reply opens a turn of
    /// its own, so the finished one keeps its duration.
    @Test func aLateNotificationLeavesTheTurnAsItWas() {
        let messages = Array(conversation.prefix(4)) + [injected("note", .taskNotification, at: 600)]
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggles["a1"] == Toggle(turnKey: "u1", isExpanded: false, duration: 94))
        #expect(plan.members["note"] == nil)
    }

    @Test func aNotificationThatWakesTheAgentLeavesTheEarlierTurnFinished() {
        let messages = Array(conversation.prefix(4)) + [
            injected("note", .taskNotification, at: 600),
            message("a9", .assistant, [toolCall("t9")], at: 601)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        #expect(plan.toggles["a1"] == Toggle(turnKey: "u1", isExpanded: false, duration: 94))
        #expect(plan.toggles["a9"] == nil)
        #expect(plan.newest.live?.startedAt == start.addingTimeInterval(600))
        #expect(plan.newest.liveGroup?.startedAt == start.addingTimeInterval(601))
    }

    @Test func aCollapsedTurnKeepsItsUserRoleLinesVisible() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1")], at: 1),
            injected("note", .systemNote, at: 2),
            message("a2", .assistant, [toolCall("t2"), .markdown("Done")], at: 5),
            message("u2", .user, [.markdown("Next")], at: 9)
        ]
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "note/0", "a2/1/0", "u2/0/0"])
    }

    @Test func aCollapsedTurnFoldsTheAgentsOwnTraffic() {
        let event = SideSessionEvent(kind: .turnFinished, sessionID: "S", name: "child", text: "Done")
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1")], at: 1),
            injected("skill", .skill(name: "review"), at: 2),
            injected("note", .taskNotification, at: 3),
            injected("peer", .agentMessage(name: "child"), at: 4),
            injected("event", .sideSessionEvent(event), at: 5),
            message("a2", .assistant, [toolCall("t2"), .markdown("Done")], at: 6, stop: endTurn),
            message("u2", .user, [.markdown("Next")], at: 9)
        ]
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "a2/1/0", "u2/0/0"])
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        for id in ["skill", "note", "peer", "event"] { #expect(plan.member(id)?.isHidden == true) }

        let expanded = pieces(messages, policy: .init(overrides: ["u1": true], groupOverrides: ["u1": ["a1/0/group": true]]))
        for id in ["skill", "note", "peer", "event"] { #expect(expanded.contains { $0.messageID == id }) }
    }

    @Test func aSkillTheAgentRunsEarnsTheTurnARow() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            injected("skill", .skill(name: "review"), at: 1),
            message("a1", .assistant, [.markdown("Done")], at: 3, stop: endTurn)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggle(before: "skill")?.duration == 3)
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "a1/0/0"])
    }

    /// The body Claude Code writes after the user's slash command reads as
    /// that command's prompt, so it stays with the command above the turn's
    /// row, while a skill the agent runs later folds.
    @Test func aSlashCommandsSkillBodySitsAboveTheTurnsRow() {
        let messages = [
            message("u1", .user, [.injected(.slashCommand(name: "/review"), text: "<command-name>/review</command-name>")], at: 0),
            injected("body", .skill(name: "review"), at: 1),
            message("a1", .assistant, [toolCall("t1")], at: 2),
            injected("later", .skill(name: "debug"), at: 3),
            message("a2", .assistant, [.markdown("Done")], at: 5, stop: endTurn)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.member("body") == nil)
        #expect(plan.toggle(before: "a1")?.turnKey == "u1")
        #expect(plan.toggle(before: "a1")?.duration == 5)
        #expect(plan.member("later")?.isHidden == true)
        #expect(ChatTurnCollapse.turnKey(containing: "body", in: messages) == nil)
        #expect(ChatTurnCollapse.turnKey(containing: "later", in: messages) == "u1")

        let ids = pieces(messages).map(\.messageID)
        #expect(ids.filter { $0 != "u1" } == ["body", ChatTurnCollapse.toggleID("u1"), "a2"])
    }

    @Test func aCollapsedTurnKeepsItsAgentRows() {
        let agent = ChatBlock.toolCall(ToolCall(
            id: "agent",
            name: "Agent",
            summary: ToolCallSummary(name: "Agent", detail: "Explore the code"),
            input: .json("{}")
        ))
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1"), agent], at: 1),
            injected("note", .taskNotification, at: 2),
            message("a2", .assistant, [.markdown("Done")], at: 5, stop: endTurn)
        ]
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "a1/1", "a2/0/0"])
    }

    /// Codex's collab calls all arrive named "Agent", with the tool only in
    /// the summary, as `CodexItemStore` writes them.
    @Test func aCollapsedCodexTurnKeepsOnlyItsSpawnCall() {
        func collab(_ id: String, _ tool: String) -> ChatBlock {
            .toolCall(ToolCall(
                id: id,
                name: "Agent",
                summary: ToolCallSummary(name: "Agent", detail: "Agent(\(tool))"),
                input: .json("{}")
            ))
        }
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [collab("spawn", "spawnAgent"), collab("send", "sendInput")], at: 1),
            message("a2", .assistant, [collab("wait", "wait"), collab("close", "closeAgent")], at: 2),
            message("a3", .assistant, [.markdown("Done")], at: 5, stop: endTurn)
        ]
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "a1/0", "a3/0/0"])
    }

    /// A local command's output is all the turn holds, and the user ran the
    /// command to read it.
    @Test func aCommandsOutputGetsNoRow() {
        let messages = [
            message("u1", .user, [.injected(.slashCommand(name: "/context"), text: "<command-name>/context</command-name>")], at: 0),
            injected("out", .commandOutput(command: "/context"), at: 1),
            message("u2", .user, [.markdown("Next")], at: 9)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggles.isEmpty)
        #expect(plan.members["out"]?.turnKey == "u1")
        #expect(pieces(messages).contains { $0.messageID == "out" })
    }

    @Test func anInterruptionIsSentByTheUserAndAnAgentsMessageIsNot() {
        #expect(injected("i", .interrupted, at: 0).isSentByUser)
        #expect(injected("s", .shellCommand(command: "ls"), at: 0).isSentByUser)
        #expect(!injected("m", .agentMessage(name: "child"), at: 0).isSentByUser)
        #expect(!injected("c", .compactSummary, at: 0).isSentByUser)
        #expect(!injected("n", .systemNote, at: 0).isSentByUser)
        #expect(!message("a", .assistant, [.markdown("Hi")]).isSentByUser)
    }

    // MARK: - Live turns

    /// Still working: a2's call has no result yet.
    private var liveTurn: [ChatMessage] { Array(conversation.prefix(3)) }

    /// A live turn has no toggle row. Collapsed, its work folds into groups
    /// around its text, across messages, and the newest group names the
    /// activity; with collapsing off, nothing folds.
    @Test func aLiveTurnFoldsItsWorkIntoGroups() {
        let plan = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init())
        #expect(plan.toggle(before: "a1") == nil)
        #expect(plan.newest.live == ChatTurnCollapse.Live(turnKey: "u1", activity: .tool(name: "Read", detail: "a file"), startedAt: start))
        #expect(plan.member("a1")?.groups[0] == ChatTurnCollapse.Group(
            id: "a1/0/group", turnKey: "u1", isExpanded: false,
            first: .init(messageID: "a1", block: 0), last: .init(messageID: "a1", block: 0),
            startedAt: start
        ))
        // The run starts with a1, and ends with a2, which only its call writes.
        #expect(plan.newest.liveGroup == ChatTurnCollapse.Group(
            id: "a1/2/group", turnKey: "u1", isExpanded: false,
            first: .init(messageID: "a1", block: 2), last: .init(messageID: "a2", block: 0),
            duration: 28, activity: .tool(name: "Read", detail: "a file"), startedAt: start.addingTimeInterval(2)
        ))
        #expect(plan.member("a1")?.hiddenBlocks == [0, 2])
        #expect(plan.member("a2")?.isHidden == true)
        // With collapsing off, groups start expanded, so nothing is hidden.
        let off = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init(collapsesFinishedTurns: false))
        #expect(off.toggle(before: "a1") == nil)
        #expect(off.member("a1")?.groups.values.map(\.isExpanded) == [true, true])
        #expect(off.member("a1")?.hiddenBlocks.isEmpty == true)
        #expect(!off.suppressesWorkingIndicator)
    }

    /// A group's time runs from its first call to its last result, and
    /// text after the run in the same message is not the run's.
    @Test func aGroupCountsFromItsFirstCallToItsLastResult() {
        func call(_ id: String, at called: TimeInterval, answered: TimeInterval?) -> ChatBlock {
            var call = ToolCall(id: id, name: "Read", summary: ToolCallSummary(name: "Read", detail: "a file"), input: .json("{}"))
            call.calledAt = start.addingTimeInterval(called)
            call.answeredAt = answered.map { start.addingTimeInterval($0) }
            call.result = answered.map { _ in "ok" }
            return .toolCall(call)
        }
        var a1 = message("a1", .assistant, [.markdown("First."), call("t1", at: 3, answered: 5), call("t2", at: 4, answered: 9)], at: 1)
        a1.lastWrittenAt = start.addingTimeInterval(4)
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            a1,
            message("a2", .assistant, [.markdown("Then."), call("t3", at: 20, answered: nil)], at: 15, isLive: true)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        let settled = plan.member("a1")?.groups[1]
        #expect(settled?.startedAt == start.addingTimeInterval(3))
        #expect(settled?.duration == 6)
        #expect(settled.map { ChatTurnRow.controlValue(of: $0) } == "collapsed: Worked for 6s")
        #expect(plan.newest.liveGroup?.startedAt == start.addingTimeInterval(20))
        #expect(plan.newest.liveGroup.map { ChatTurnRow.controlValue(of: $0, at: start.addingTimeInterval(25)) } == "collapsed, live: Read: a file · 5s")
    }

    /// The transcript dates thinking by when it ended, and streaming
    /// thinking not at all. The group counts from when what came before it
    /// ended either way, so its clock never jumps as the thinking lands.
    @Test func aGroupStartingWithThinkingCountsFromWhatCameBeforeIt() {
        func messages(thoughtAt: TimeInterval?, then calls: [ChatBlock] = []) -> [ChatMessage] {
            [
                message("u1", .user, [.markdown("Go")], at: 0),
                message("a1", .assistant, [toolCall("t1", result: "ok", answeredAt: start.addingTimeInterval(8))], at: 5),
                message("a2", .assistant, [.markdown("Found it.")], at: 30),
                message("a3", .assistant, [.thinking("hm")] + calls, at: thoughtAt, isLive: thoughtAt == nil)
            ]
        }
        func started(_ messages: [ChatMessage]) -> TimeInterval? {
            ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
                .newest.liveGroup?.startedAt?.timeIntervalSince(start)
        }
        #expect(started(messages(thoughtAt: nil)) == 30)
        #expect(started(messages(thoughtAt: 50)) == 30)
        #expect(started(messages(thoughtAt: 50, then: [toolCall("t2")])) == 30)
    }

    /// The turn's first thinking starts with the turn.
    @Test func aTurnsFirstThinkingCountsFromTheTurnsStart() {
        for (thoughtAt, isLive) in [(nil, true), (20, false)] as [(TimeInterval?, Bool)] {
            let plan = ChatTurnCollapse.plan(for: [
                message("u1", .user, [.markdown("Go")], at: 0),
                message("a1", .assistant, [.thinking("hm")], at: thoughtAt, isLive: isLive)
            ], status: .working, policy: .init())
            #expect(plan.newest.liveGroup?.startedAt == start)
        }
    }

    /// Codex items carry no times, so a group, like a Codex turn, reads
    /// "Worked" and its live clock falls back to the tab's.
    @Test func aGroupWithoutTimesReadsWorked() {
        let messages = [
            message("u1", .user, [.markdown("Go")]),
            message("a1", .assistant, [toolCall("t1", result: "ok"), .markdown("Done with that.")]),
            message("a2", .assistant, [toolCall("t2")], isLive: true)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        let settled = plan.member("a1")?.groups[0]
        #expect(settled?.duration == nil)
        #expect(settled.map { ChatTurnRow.controlValue(of: $0) } == "collapsed: Worked")
        #expect(plan.newest.liveGroup?.startedAt == nil)
    }

    /// A block the turn keeps, a subagent's call here, ends one group and
    /// the work after it opens the next.
    @Test func aKeptBlockBreaksAGroup() {
        let agent = ChatBlock.toolCall(ToolCall(
            id: "ag", name: "Agent", summary: ToolCallSummary(name: "Agent", detail: "explore"), input: .json("{}")
        ))
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1"), agent, toolCall("t2"), .notice(ChatNotice(kind: .info, title: "Note", detail: nil)), toolCall("t3")], at: 1, isLive: true)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        #expect(plan.member("a1")?.groups.keys.sorted() == [0, 2, 4])
        #expect(plan.member("a1")?.hiddenBlocks == [0, 2, 4])
        #expect(plan.newest.liveGroup?.id == "a1/4/group")
        #expect(plan.member("a1")?.groups[0]?.activity == nil)
    }

    /// Opening a group shows its steps in place, and the turn's activity
    /// moves to the working indicator while the newest group is open.
    @Test func anOpenedGroupShowsItsSteps() {
        let policy = ChatTurnCollapse.Policy(groupOverrides: ["u1": ["a1/2/group": true]])
        let plan = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: policy)
        #expect(plan.member("a1")?.hiddenBlocks == [0])
        #expect(plan.member("a2")?.isHidden == false)
        #expect(plan.newest.liveGroup?.isExpanded == true)
        #expect(!plan.suppressesWorkingIndicator)
        let finished = ChatTurnCollapse.plan(for: conversation, status: .awaitingReply, policy: policy)
        #expect(finished.toggle(before: "a1")?.isExpanded == false)
        #expect(finished.member("a1")?.groups.isEmpty == true)
    }

    /// Codex commentary shows while the turn runs and folds with the rest
    /// once its final answer ends it.
    @Test func codexCommentaryShowsUntilTheFinalAnswer() {
        var commentary = message("c1", .assistant, [.markdown("Checking the tests.")], at: 1)
        commentary.replyPhase = .commentary
        var answer = message("c3", .assistant, [.markdown("All green.")], at: 9)
        answer.replyPhase = .finalAnswer
        answer.closesTurn = true
        let live = [
            message("u1", .user, [.markdown("Run the tests")], at: 0),
            commentary,
            message("c2", .assistant, [toolCall("t1")], at: 2, isLive: true)
        ]
        let running = pieces(live, status: .working)
        #expect(running.map(\.id) == ["u1/0/0", "c1/0/0", "c2/0/group"])
        let finished = pieces(Array(live.prefix(2)) + [message("c2", .assistant, [toolCall("t1")], at: 2), answer], status: .awaitingReply)
        #expect(finished.map(\.id) == ["u1/0/0", "u1/turn", "c3/0/0"])
    }

    @Test func aLiveTurnWithNothingHiddenGetsNoRow() {
        let messages = [
            message("u1", .user, [.markdown("Hi")], at: 0),
            message("a1", .assistant, [.markdown("Hel")], at: 1, isLive: true)
        ]
        let result = pieces(messages, status: .working)
        #expect(!result.contains { $0.id == "u1/turn" })
        #expect(result.last?.id == ChatPieceSplitter.workingID)
    }

    /// With no toggle row there is nothing to show a hidden reply again, so
    /// a tool-less answer streams as it would without collapsing.
    @Test func aTextOnlyLiveTurnHidesNothing() {
        let messages = [
            message("u1", .user, [.markdown("Hi")], at: 0),
            message("a1", .assistant, [.markdown("Hel")], at: 1, isLive: true)
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        #expect(plan.member("a1")?.hiddenBlocks.isEmpty == true)
        #expect(pieces(messages, status: .working).contains { $0.messageID == "a1" && $0.id != ChatPieceSplitter.workingID })
    }

    /// Finishing folds the live turn's text and groups behind its new row,
    /// as soon as the reply ends it.
    @Test func finishingFoldsTheWholeTurn() {
        let live = pieces(Array(conversation.prefix(3)), status: .working)
        let ending = pieces(Array(conversation.prefix(4)), status: .working)
        let finished = pieces(Array(conversation.prefix(4)), status: .awaitingReply)
        #expect(live.map(\.id) == ["u1/0/0", "a1/0/group", "a1/1/0", "a1/2/group"])
        #expect(finished.first { $0.id == "u1/turn" }?.content == .turnToggle(Toggle(turnKey: "u1", isExpanded: false, duration: 94)))
        #expect(ending.first { $0.id == "u1/turn" }?.content == finished.first { $0.id == "u1/turn" }?.content)
        #expect(ending.map(\.id) == finished.map(\.id))
    }

    /// A live turn shows its work in two steps whatever its override, which
    /// applies once it stops.
    @Test func anOverrideHoldsWhileLiveAndAfter() {
        let policy = ChatTurnCollapse.Policy(overrides: ["u1": true])
        #expect(ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: policy).member("a1")
            == ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init()).member("a1"))
        let finished = conversation.prefix(4) + [message("u2", .user, [.markdown("Next")], at: 200)]
        #expect(ChatTurnCollapse.plan(for: Array(finished), status: .awaitingReply, policy: policy).toggle(before: "a1")?.isExpanded == true)
    }

    @Test(arguments: [
        (TaskStatus.permissionNeeded, false, ChatTurnCollapse.Activity.waitingForYou),
        (.questionAsked, false, .waitingForYou),
        (.planApproval, false, .waitingForYou),
        (.working, false, .tool(name: "Read", detail: "a file")),
        (.working, true, .working)
    ])
    func theActivityNamesTheMostPressingState(status: TaskStatus, callAnswered: Bool, expected: ChatTurnCollapse.Activity) {
        let work = [
            message("a1", .assistant, [toolCall("t1", result: "done")], at: 1),
            message("a2", .assistant, [.markdown("Next"), toolCall("t2", result: callAnswered ? "done" : nil)], at: 2)
        ]
        #expect(ChatTurnCollapse.activity(of: work[...], status: status, liveGroup: .init(messageID: "a2", block: 1)) == expected)
    }

    @Test func aPendingCallWithADescriptionNamesOnlyThat() {
        let call = ToolCall(
            id: "t1",
            name: "Bash",
            summary: ToolCallSummary(name: "Bash", detail: "swift test", description: "Run the unit tests"),
            input: .json("{}")
        )
        let work = [message("a1", .assistant, [.toolCall(call)], at: 1)]
        let activity = ChatTurnCollapse.activity(of: work[...], status: .working, liveGroup: .init(messageID: "a1", block: 0))
        #expect(activity == .describedTool(name: "Bash", description: "Run the unit tests"))
        #expect(activity.toolLabel == "Run the unit tests")
        #expect(ChatTurnRow.controlValue(of: Toggle(turnKey: "u1", isExpanded: false, activity: activity))
            == "collapsed, live: Run the unit tests")
    }

    /// A quick Read answered beside a long Bash: the row names the Bash.
    @Test func theActivityNamesTheNewestCallStillRunning() {
        let bash = ToolCall(id: "t1", name: "Bash", summary: ToolCallSummary(name: "Bash", detail: "make"), input: .json("{}"))
        let work = [
            message("a1", .assistant, [.toolCall(bash), toolCall("t2", result: "ok")], at: 1),
            message("a2", .assistant, [.thinking("hm")], at: 2)
        ]
        #expect(ChatTurnCollapse.activity(of: work[...], status: .working, liveGroup: .init(messageID: "a1", block: 0)) == .tool(name: "Bash", detail: "make"))
    }

    /// An `Agent` call shows on its own, so it ends the group before it.
    @Test func theLiveGroupNeverNamesACallAboveIt() {
        let bash = ToolCall(id: "t1", name: "Bash", summary: ToolCallSummary(name: "Bash", detail: "make"), input: .json("{}"))
        let agent = ToolCall(id: "t2", name: "Agent", summary: ToolCallSummary(name: "Agent", detail: "explore"), input: .json("{}"))
        func liveGroup(readResult: String?) -> ChatTurnCollapse.Group? {
            let messages = [
                message("u1", .user, [.markdown("Go")], at: 0),
                message("a1", .assistant, [.toolCall(bash), .toolCall(agent), toolCall("t3", result: readResult)], at: 1)
            ]
            return ChatTurnCollapse.plan(for: messages, status: .working, policy: .init()).newest.liveGroup
        }
        #expect(liveGroup(readResult: nil)?.id == "a1/2/group")
        #expect(liveGroup(readResult: nil)?.activity == .tool(name: "Read", detail: "a file"))
        #expect(liveGroup(readResult: "ok")?.activity == .working)
    }

    /// The row counts from the message that opened the turn, which the
    /// list hands the working indicator too, so both clocks agree.
    @Test func theLiveTurnStartsAtItsOpeningMessage() {
        #expect(ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init()).liveTurnStartedAt == start)
        #expect(ChatTurnCollapse.plan(for: Array(liveTurn.prefix(1)), status: .working, policy: .init()).liveTurnStartedAt == start)
        #expect(ChatTurnCollapse.plan(for: conversation, status: .awaitingReply, policy: .init()).liveTurnStartedAt == nil)
    }

    /// The tab started working and streams a reply before the transcript
    /// wrote what woke it, so the newest turn is still the one that paused
    /// long ago.
    @Test func aWakeUpBeforeItsRowCountsFromTheWork() {
        let workStart = start.addingTimeInterval(600)
        let messages = Array(conversation.prefix(4))
            + [message("a5", .assistant, [.thinking("hm"), toolCall("t9")], at: 601, isLive: true)]
        var plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init(), workStartedAt: workStart)
        plan.anchorLiveClock(workStartedAt: workStart)
        #expect(plan.liveTurnStartedAt == workStart)
        #expect(plan.newest.live?.startedAt == workStart)
        #expect(plan.newest.liveGroup?.id == "a5/0/group")
        #expect(plan.newest.liveGroup?.startedAt == workStart)
    }

    /// The tab started working after the turn ended, before the transcript
    /// wrote what woke it. The turn stays finished, and the working
    /// indicator shows the new work until its opener lands.
    @Test func aWakeUpBeforeItsRowLeavesTheEndedTurnFinished() throws {
        let workStart = start.addingTimeInterval(600)
        let messages = Array(conversation.prefix(4))
        var plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init(), workStartedAt: workStart)
        plan.anchorLiveClock(workStartedAt: workStart)
        let toggle = try #require(plan.toggle(before: "a1"))
        #expect(toggle.activity == nil)
        #expect(toggle.duration == 94)
        #expect(plan.liveTurnStartedAt == nil)
        #expect(plan.newest.liveCalls.isEmpty)
        #expect(!plan.suppressesWorkingIndicator)
        #expect(plan.finishedMessageIDs.isSuperset(of: ["a1", "a2", "a3"]))
        let drawn = ChatPieceSplitter.pieces(
            for: messages, status: .working, hiddenToolUseIDs: [], turns: plan, dimensions: dimensions
        )
        #expect(drawn.contains { $0.content.isActivityIndicator })
    }

    /// A text-final reply counts as a pause once the tab started working
    /// after it, though not while the tab's work started before it.
    @Test func aTextFinalReplyStaysFinishedOnceTheTabRestarts() throws {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1", result: "ok")], at: 1, stop: "tool_use"),
            message("a2", .assistant, [.markdown("Done.")], at: 2)
        ]
        let woken = ChatTurnCollapse.plan(
            for: messages, status: .working, policy: .init(), workStartedAt: start.addingTimeInterval(60)
        )
        #expect(try #require(woken.toggle(before: "a1")).activity == nil)
        #expect(!woken.suppressesWorkingIndicator)
        let streaming = ChatTurnCollapse.plan(
            for: messages, status: .working, policy: .init(), workStartedAt: start
        )
        #expect(streaming.toggle(before: "a1") == nil)
        #expect(streaming.newest.live != nil)
    }

    /// Answering a permission prompt restarts the tab's working clock, but
    /// the turn it was parked in carries on.
    @Test func aRestartedWorkingClockMidTurnKeepsTheTurnsStart() {
        var plan = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init())
        plan.anchorLiveClock(workStartedAt: start.addingTimeInterval(30))
        #expect(plan.liveTurnStartedAt == start)
        #expect(plan.newest.liveGroup?.startedAt == start.addingTimeInterval(2))
        var sent = ChatTurnCollapse.plan(for: Array(liveTurn.prefix(1)), status: .working, policy: .init())
        sent.anchorLiveClock(workStartedAt: start.addingTimeInterval(-1))
        #expect(sent.liveTurnStartedAt == start)
    }

    /// A row ending in text can land just before the row with its call, so
    /// only a row that ended the turn moves the clock up to the tab's.
    @Test func textBeforeItsCallKeepsTheTurnsStart() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1", result: "ok")], at: 1, stop: "tool_use"),
            message("a2", .assistant, [.markdown("Now the tests.")], at: 2)
        ]
        var plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
        plan.anchorLiveClock(workStartedAt: start.addingTimeInterval(180))
        #expect(plan.liveTurnStartedAt == start)
        #expect(plan.newest.live?.startedAt == start)
    }

    /// The reply that ended the turn stops the row's clock and names the
    /// duration at once, before the tab reports the turn over, and the
    /// expanded turn draws no working indicator under it.
    @Test func aReplyThatEndsTheTurnStopsItsClockBeforeTheStatus() {
        let plan = ChatTurnCollapse.plan(for: Array(conversation.prefix(4)), status: .working, policy: .init())
        #expect(plan.toggle(before: "a1") == Toggle(turnKey: "u1", isExpanded: false, duration: 94))
        #expect(plan.liveTurnStartedAt == nil)
        #expect(plan.suppressesWorkingIndicator)
        #expect(plan.finishedMessageIDs.isEmpty)
        let expanded = pieces(Array(conversation.prefix(4)), status: .working, policy: .init(overrides: ["u1": true]))
        #expect(!expanded.contains { $0.content.isActivityIndicator })
    }

    /// Subagents still working after the turn's end leave the turn closed,
    /// with the wait drawn after it rather than in its row.
    @Test func aTurnClosesWhenItEndsWithSubagentsStillWorking() {
        let ended = Array(conversation.prefix(4))
        let plan = ChatTurnCollapse.plan(for: ended, status: .waitingOnSubagents, policy: .init())
        #expect(plan.newest.toggles == ChatTurnCollapse.plan(for: ended, status: .awaitingReply, policy: .init()).newest.toggles)
        #expect(plan.toggle(before: "a1") == Toggle(turnKey: "u1", isExpanded: false, duration: 94))
        #expect(plan.liveTurnStartedAt == nil)
        #expect(!plan.suppressesWorkingIndicator)
        #expect(plan.finishedMessageIDs == ["a1", "a2", "a3"])
        #expect(plan.subagentWaitStartedAt == start.addingTimeInterval(94))
        #expect(ChatTurnCollapse.plan(for: ended, status: .awaitingReply, policy: .init()).subagentWaitStartedAt == nil)

        let waiting = pieces(ended, status: .waitingOnSubagents)
        #expect(waiting.map(\.id) == pieces(ended).map(\.id) + [ChatPieceSplitter.workingID])
        #expect(waiting.last?.content == .waitingOnSubagents)
    }

    /// A turn the CLI ended mid-call, such as one that launched background
    /// subagents and stopped, closes on its last write.
    @Test func aTurnWithAnUnansweredCallClosesWhileSubagentsWork() {
        let plan = ChatTurnCollapse.plan(for: liveTurn, status: .waitingOnSubagents, policy: .init())
        #expect(plan.toggle(before: "a1") == Toggle(turnKey: "u1", isExpanded: false, duration: 30))
        #expect(plan.newest.liveCalls.isEmpty)
        let waiting = pieces(liveTurn, status: .waitingOnSubagents)
        #expect(waiting.map(\.id) == ["u1/0/0", "u1/turn", ChatPieceSplitter.workingID])
    }

    @Test(arguments: [
        (TaskStatus.working, true),
        (.permissionNeeded, true),
        (.questionAsked, true),
        (.planApproval, true),
        (.needsTerminalInput, true),
        (.waitingOnSubagents, false),
        (.waitingOnBackgroundTasks, false),
        (.monitoring, false),
        (.awaitingReply, false),
        (.interrupted, false),
        (.error, false)
    ])
    func onlyWorkOrAWaitForTheUserHoldsATurnOpen(status: TaskStatus, holdsOpen: Bool) {
        #expect(ChatTurnCollapse.holdsTurnOpen(status) == holdsOpen)
    }

    /// The pacer hears of every call the live turn made, answered or not.
    @Test func theLiveTurnListsEveryCallInOrder() {
        let live = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init())
        #expect(live.newest.liveCalls.map(\.id) == ["t1", "t2"])
        #expect(live.newest.liveCalls.first?.activity == .tool(name: "Read", detail: "a file"))
        let finished = ChatTurnCollapse.plan(for: Array(conversation.prefix(4)), status: .awaitingReply, policy: .init())
        #expect(finished.newest.liveCalls.isEmpty)
    }

    /// A sent row's copy keeps the row's send time, so the clock doesn't
    /// jump back when the CLI's later intake time replaces it.
    @Test func aTurnCountsFromWhenItsRowWasSent() {
        let sent = start.addingTimeInterval(-3)
        let policy = ChatTurnCollapse.Policy(sentAt: ["u1": sent])
        let live = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: policy)
        #expect(live.liveTurnStartedAt == sent)
        #expect(live.newest.liveGroup?.startedAt == start.addingTimeInterval(2))
        let finished = ChatTurnCollapse.plan(for: Array(conversation.prefix(4)), status: .awaitingReply, policy: policy)
        #expect(finished.toggle(before: "a1")?.duration == 97)
    }

    /// Parked on a permission prompt, the turn keeps the call it waits on.
    @Test func aTurnParkedOnAPermissionKeepsItsPendingCall() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.thinking("hm"), toolCall("t1", result: "ok")], at: 1, stop: "tool_use"),
            message("a2", .assistant, [.thinking("hm"), toolCall("t2")], at: 2, stop: "tool_use")
        ]
        let parked = pieces(messages, status: .permissionNeeded)
        #expect(parked.map(\.id) == ["u1/0/0", "a1/0/group", "a2/1"])
        #expect(parked.last?.content == .toolCall(ToolCall(
            id: "t2", name: "Read", summary: ToolCallSummary(name: "Read", detail: "a file"), input: .json("{}")
        ), isPending: true))
        #expect(pieces(messages, status: .working).map(\.id) == ["u1/0/0", "a1/0/group"])
    }

    @Test func theNewestCollapsedGroupStandsInForTheWorkingIndicator() {
        let collapsed = pieces(liveTurn, status: .working)
        #expect(!collapsed.contains { $0.content.isActivityIndicator })
        #expect(collapsed.map(\.id) == ["u1/0/0", "a1/0/group", "a1/1/0", "a1/2/group"])

        let opened = pieces(liveTurn, status: .working, policy: .init(groupOverrides: ["u1": ["a1/2/group": true]]))
        #expect(opened.map(\.id) == ["u1/0/0", "a1/0/group", "a1/1/0", "a1/2/group", "a1/2", "a2/0", ChatPieceSplitter.workingID])

        let overridden = pieces(liveTurn, status: .working, policy: .init(overrides: ["u1": true]))
        #expect(overridden.map(\.id) == collapsed.map(\.id))
    }

    /// The reply streaming under a collapsed row is still in flight, so it
    /// gets no copy footer until the turn ends.
    @Test func aSuppressedIndicatorLeavesTheReplyInFlight() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1", result: "ok"), .markdown("Almost")], at: 1, stop: endTurn)
        ]
        let live = pieces(messages, status: .working)
        #expect(!live.contains { $0.content.isActivityIndicator })
        #expect(live.contains { $0.id == "a1/1/0" })
        #expect(live.first { $0.id == "a1/1/0" }?.messageCopySource == nil)
        let finished = pieces(messages, status: .awaitingReply)
        #expect(finished.first { $0.id == "a1/1/0" }?.messageCopySource == "Almost")
    }

    /// Live text streams above the working indicator, and the first call
    /// brings a group after it, which stands in for the indicator.
    @Test func theFirstToolCallSwapsTheIndicatorForAGroup() {
        var messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Let me look")], at: 1)
        ]
        let before = pieces(messages, status: .working)
        #expect(before.map(\.id) == ["u1/0/0", "a1/0/0", ChatPieceSplitter.workingID])

        messages[1].blocks.append(toolCall("t1"))
        let after = pieces(messages, status: .working)
        #expect(after.map(\.id) == ["u1/0/0", "a1/0/0", "a1/1/group"])
    }

    @Test func rapidTogglesAlternateTheIndicatorAndKeepIDsUnique() {
        var expanded = false
        for _ in 0..<6 {
            expanded.toggle()
            let result = pieces(liveTurn, status: .working, policy: .init(groupOverrides: ["u1": ["a1/2/group": expanded]]))
            #expect(Set(result.map(\.id)).count == result.count)
            #expect(result.contains { $0.content.isActivityIndicator } == expanded)
            #expect(result.contains { $0.id == "a2/0" } == expanded)
        }
    }

    @Test func togglingATurnNamesOnlyItsMessages() {
        let plan = ChatTurnCollapse.plan(for: conversation, status: .awaitingReply, policy: .init(overrides: ["u2": true]))
        #expect(plan.messageIDs(toggledSince: .init(), by: .init(overrides: ["u2": true])) == ["a4"])
        #expect(plan.messageIDs(toggledSince: .init(), by: .init()).isEmpty)
        #expect(plan.messageIDs(toggledSince: .init(collapsesFinishedTurns: false), by: .init()) == ["a1", "a2", "a3", "a4"])
    }

    /// Expanding mid-stream puts a1's prose back ahead of the reveal; a jump
    /// shows it whole rather than revealing it again.
    @Test func expandingALiveTurnMidStreamDoesNotReplayItsProse() throws {
        guard AppSettings.shared.animateCharacterReveal else { return }
        var messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.thinking("hm"), .markdown("Looking."), toolCall("t1", result: "ok")], at: 1),
            message("a2", .assistant, [.markdown("Partial")], at: 2, stop: endTurn, isLive: true)
        ]
        let model = ChatRevealModel()
        model.screensDidWake()
        let collapsed = ChatTurnCollapse.Policy()
        model.update(targets: ChatReveal.targets(of: messages, pieces: pieces(messages, status: .working, policy: collapsed)))
        messages[2].blocks = [.markdown("Partial reply, still streaming")]
        model.update(targets: ChatReveal.targets(of: messages, pieces: pieces(messages, status: .working, policy: collapsed)))
        #expect(model.reveal(for: "a2")?.isSettled == false)

        let expanded = ChatTurnCollapse.Policy(overrides: ["u1": true])
        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: expanded)
        model.update(
            targets: ChatReveal.targets(of: messages, pieces: pieces(messages, status: .working, policy: expanded)),
            jumping: plan.messageIDs(toggledSince: collapsed, by: expanded)
        )

        let a1 = try #require(model.reveal(for: "a1"))
        #expect(a1.position == Double("Looking.".utf16.count))
        #expect(model.reveal(for: "a2")?.isSettled == true)
    }

    /// The minimap weighs a live collapsed turn as it would the finished one.
    @Test func theOutlineWeighsALiveCollapsedTurnLikeAFinishedOne() {
        let messages = Array(conversation.prefix(4))
        let live = ChatOutlineBuilder.outline(from: pieces(messages, status: .working))
        let finished = ChatOutlineBuilder.outline(from: pieces(messages, status: .awaitingReply))
        #expect(live.entries.map(\.weight) == finished.entries.map(\.weight))
        #expect(live.entries.map(\.pieceIDs) == finished.entries.map(\.pieceIDs))
    }

    @Test func theControlValueSaysWhetherTheTurnIsLive() {
        #expect(ChatTurnRow.controlValue(of: Toggle(turnKey: "u1", isExpanded: false, duration: 94)) == "collapsed: Worked for 1m 34s")
        #expect(ChatTurnRow.controlValue(of: Toggle(
            turnKey: "u1", isExpanded: false, activity: .tool(name: "Bash", detail: "npm test")
        )) == "collapsed, live: Bash: npm test")
        #expect(ChatTurnRow.controlValue(of: Toggle(turnKey: "u1", isExpanded: true, activity: .working)) == "expanded, live: working")
    }

    /// Opening either live row moves its clock to the indicator at the tail.
    @Test func anOpenLiveRowShowsNoClockWhetherTurnOrGroup() {
        let place = ChatTurnCollapse.GroupPlace(messageID: "a1", block: 0)
        for (isExpanded, value) in [(false, "collapsed, live: working · 3s"), (true, "expanded, live: working")] {
            let toggle = Toggle(turnKey: "u1", isExpanded: isExpanded, activity: .working, startedAt: start)
            let group = ChatTurnCollapse.Group(
                id: "a1/0/group", turnKey: "u1", isExpanded: isExpanded, first: place, last: place,
                activity: .working, startedAt: start
            )
            #expect(ChatTurnRow.controlValue(of: toggle, at: start.addingTimeInterval(3)) == value)
            #expect(ChatTurnRow.controlValue(of: group, at: start.addingTimeInterval(3)) == value)
        }
    }

    @Test func theCaptionScheduleTicksOnlyForWhatChangesWithTime() {
        let seed = start
        let idle = ChatActivitySchedule()
        #expect(idle.nextTick(after: seed) == nil)
        let verbOnly = ChatActivitySchedule(verbSeed: seed)
        #expect(verbOnly.nextTick(after: seed.addingTimeInterval(5)) == seed.addingTimeInterval(WorkingVerb.slotDuration))
        let clock = ChatActivitySchedule(clockStart: seed, verbSeed: seed)
        #expect(clock.nextTick(after: seed.addingTimeInterval(5)) == seed.addingTimeInterval(6))
    }

    /// A row mounted mid-second or mid-minute still ticks when the figure
    /// changes, and never waits longer than the maximum.
    @Test func clockTicksAlignToTheTurnsStart() {
        let clock = ChatActivitySchedule(clockStart: start)
        #expect(clock.nextTick(after: start.addingTimeInterval(5.3)) == start.addingTimeInterval(6))
        #expect(clock.nextTick(after: start.addingTimeInterval(59.5)) == start.addingTimeInterval(60))
        #expect(clock.nextTick(after: start.addingTimeInterval(100)) == start.addingTimeInterval(120))
        #expect(clock.nextTick(after: start.addingTimeInterval(61)) == start.addingTimeInterval(61 + ChatActivitySchedule.maximumInterval))
    }

    // MARK: - Rebasing the reveal

    private func textPiece(_ id: String, offset: Int, length: Int) -> ChatPiece {
        var piece = ChatPiece(id: id, messageID: "m", role: .assistant, content: .markdown(.paragraph("x"), index: 0), wash: .none)
        piece.revealOffset = offset
        piece.revealLength = length
        return piece
    }

    /// Hiding a block the reveal had passed moves the position back by its
    /// length rather than jumping the rest of the message.
    @Test func hidingARevealedBlockShiftsThePosition() {
        let before = [textPiece("m/0", offset: 0, length: 100), textPiece("m/2", offset: 100, length: 100)]
        let after = [textPiece("m/2", offset: 0, length: 100)]
        let rebased = ChatReveal.rebasedPositions(previous: before, current: after, changed: ["m"]) { _ in 150 }
        #expect(rebased == ["m": 50])
    }

    /// A block a fold uncovers behind the reveal reveals from its start.
    @Test func uncoveringABlockRevealsItFromItsStart() {
        let before = [textPiece("m/0", offset: 0, length: 100)]
        let after = [textPiece("m/0", offset: 0, length: 100), textPiece("m/1", offset: 100, length: 40), textPiece("m/2", offset: 140, length: 10)]
        #expect(ChatReveal.rebasedPositions(previous: before, current: after, changed: ["m"]) { _ in 100 } == ["m": 100])
        let first = [textPiece("m/1", offset: 0, length: 40), textPiece("m/2", offset: 40, length: 10)]
        let uncovered = ChatReveal.rebasedPositions(previous: [textPiece("m/2", offset: 0, length: 10)], current: first, changed: ["m"]) { _ in 10 }
        #expect(uncovered == ["m": 50])
        #expect(ChatReveal.rebasedPositions(previous: before, current: after, changed: []) { _ in 100 }.isEmpty)
    }

    /// The reader already saw the text after the uncovered block, so the
    /// block shows at once rather than replaying that text after it.
    @Test func uncoveringABlockBeforeSeenTextKeepsThatTextShown() {
        let before = [textPiece("m/0", offset: 0, length: 100), textPiece("m/3", offset: 100, length: 50)]
        let after = [
            textPiece("m/0", offset: 0, length: 100), textPiece("m/1", offset: 100, length: 40),
            textPiece("m/3", offset: 140, length: 50), textPiece("m/4", offset: 190, length: 10)
        ]
        #expect(ChatReveal.rebasedPositions(previous: before, current: after, changed: ["m"]) { _ in 130 } == ["m": 170])
        #expect(ChatReveal.rebasedPositions(previous: before, current: after, changed: ["m"]) { _ in 150 } == ["m": 190])
        #expect(ChatReveal.rebasedPositions(previous: before, current: after, changed: ["m"]) { _ in 100 } == ["m": 100])
    }

    /// A group stands a section's gap from the text on both sides, in the
    /// same message or the next.
    @Test func aGroupSitsASectionsGapFromTheTextAroundIt() {
        let messages = [
            message("u1", .user, [.markdown("Fix it")], at: 0),
            message("a1", .assistant, [.markdown("Looking."), toolCall("t1", result: "ok"), .markdown("Found it.")], at: 2),
            message("a2", .assistant, [toolCall("t2", result: "ok")], at: 4),
            message("a3", .assistant, [.markdown("Fixing.")], at: 6)
        ]
        var live = messages
        live[3].isLive = true
        let result = pieces(live, status: .working)
        let inset = { (id: String) in result.first { $0.id == id }?.topInset }
        #expect(inset("a1/1/group") == dimensions.toolSectionSpacing)
        #expect(inset("a1/2/0") == dimensions.toolSectionSpacing)
        #expect(inset("a3/0/0") == dimensions.toolSectionSpacing)
    }

    @Test func aFoldedTurnsReplySitsASectionsGapBelowItsToggle() {
        let result = pieces(conversation)
        let toggle = result.firstIndex { $0.id == ChatTurnCollapse.toggleID("u1") }
        let below = toggle.map { result[$0 + 1] }
        #expect(
            below?.topInset == dimensions.toolSectionSpacing,
            "\(result.map { "\($0.id): \($0.topInset)" })"
        )
    }

    /// The indicator sits at the gap the live group will take, and back at
    /// the tail of the run once the group opens.
    @Test func theLiveGroupLandsWhereTheIndicatorSat() {
        let text = [message("u1", .user, [.markdown("Fix it")], at: 0), message("a1", .assistant, [.markdown("Looking.")], at: 2)]
        let called = text + [message("a2", .assistant, [toolCall("t1")], at: 4)]
        let indicator = pieces(text, status: .working).last
        #expect(indicator?.content == .working)
        #expect(indicator?.topInset == dimensions.toolSectionSpacing)

        let collapsed = pieces(called, status: .working)
        #expect(collapsed.last?.id == "a2/0/group")
        #expect(collapsed.last?.topInset == indicator?.topInset)

        let expanded = pieces(called, status: .working, policy: .init(groupOverrides: ["u1": ["a2/0/group": true]]))
        #expect(expanded.first { $0.id == "a2/0/group" }?.topInset == indicator?.topInset)
        #expect(expanded.last?.content == .working)
        #expect(expanded.last?.topInset == dimensions.toolCallSpacing)
    }

    @Test func theFirstRowUnderAnOpenTurnsToggleContinuesItsRun() {
        let result = pieces(conversation, policy: .init(overrides: ["u1": true]))
        let toggle = result.firstIndex { $0.id == ChatTurnCollapse.toggleID("u1") }
        let below = toggle.map { result[$0 + 1] }
        #expect(
            below?.topInset == dimensions.toolCallSpacing,
            "\(result.map { "\($0.id): \($0.topInset)" })"
        )
    }

    /// Only the turn's own text joins the group's column. What the user
    /// sent, an interruption and a notice keep the message-sized gap.
    @Test func onlyTheAgentsTextSitsCloseBelowAGroup() {
        let opening = [
            message("u1", .user, [.markdown("Fix it")], at: 0),
            message("a1", .assistant, [.markdown("Looking."), toolCall("t1", result: "ok")], at: 2)
        ]
        let expanded = ChatTurnCollapse.Policy(overrides: ["u1": true])
        for next in [
            message("next", .user, [.markdown("Wait")], at: 4),
            injected("next", .interrupted, at: 4),
            message("next", .notice, [.notice(ChatNotice(kind: .compaction, title: "Compacted", detail: nil))], at: 4)
        ] {
            let result = pieces(opening + [next], policy: expanded)
            #expect(result.contains { $0.id == "a1/1/group" })
            let below = result.first { $0.messageID == "next" }
            #expect(below?.topInset == dimensions.messageSpacing + (next.role == .notice ? ChatBlockSpacing.noticeVerticalPadding : 0))
        }
    }

    /// The live group a new call opens after the text sits outside the
    /// reveal, so the text the reader already saw stays revealed.
    @Test func aMessageKeepsItsRevealedLengthWhenACallIsAppended() {
        let text = message("a1", .assistant, [.markdown("Looking at the tests now.")], at: 2)
        var called = text
        called.blocks.append(toolCall("t1"))
        let user = message("u1", .user, [.markdown("Fix it")], at: 0)
        let before = pieces([user, text], status: .working)
        let after = pieces([user, called], status: .working)
        #expect(after.contains { $0.id == "a1/1/group" })
        let length = Double(ChatReveal.targets(of: [text], pieces: before).first?.length ?? 0)
        #expect(length > 0)
        #expect(ChatReveal.rebasedPositions(previous: before, current: after, changed: ["a1"]) { _ in length } == ["a1": length])
    }

    /// The live group stands outside the reveal, so nothing it does moves
    /// the text above it: a second call landing, the reader opening it, or a
    /// prompt on its last call being answered.
    @Test func aMessageKeepsItsRevealWhileItsLiveGroupChanges() {
        let user = message("u1", .user, [.markdown("Fix it")], at: 0)
        func reply(_ calls: [ChatBlock]) -> ChatMessage {
            message("a1", .assistant, [.markdown("Looking at the tests now.")] + calls, at: 2)
        }
        let one = pieces([user, reply([toolCall("t1")])], status: .working)
        let two = [user, reply([toolCall("t1"), toolCall("t2")])]
        let parked = pieces(two, status: .permissionNeeded)
        let folded = pieces(two, status: .working)
        let opened = pieces(two, status: .working, policy: .init(groupOverrides: ["u1": ["a1/1/group": true]]))
        #expect(parked.contains { $0.id == "a1/2" })
        #expect(opened.contains { $0.id == "a1/2" })
        let length = Double("Looking at the tests now.".utf16.count)
        for (before, after) in [(one, folded), (parked, folded), (folded, opened), (opened, folded)] {
            for position in [length, 7] {
                let rebased = ChatReveal.rebasedPositions(previous: before, current: after, changed: ["a1"]) { _ in position }
                #expect(rebased == ["a1": position])
            }
        }
    }

    /// Text in the next message settles a group while the text above it is
    /// still revealing.
    @Test(arguments: [false, true])
    func aGroupThatSettlesMidRevealStaysOnScreen(isExpanded: Bool) throws {
        guard AppSettings.shared.animateCharacterReveal else { return }
        let user = message("u1", .user, [.markdown("Fix it")], at: 0)
        let policy = ChatTurnCollapse.Policy(groupOverrides: ["u1": ["a1/1/group": isExpanded]])
        let model = ChatRevealModel()
        model.screensDidWake()
        func update(_ messages: [ChatMessage]) -> [ChatPiece] {
            let pieces = pieces(messages, status: .working, policy: policy)
            model.update(targets: ChatReveal.targets(of: messages, pieces: pieces))
            return pieces
        }
        _ = update([user, message("a1", .assistant, [.markdown("L")], at: 1, isLive: true)])
        let work = message("a1", .assistant, [.markdown("Looking at the tests now."), toolCall("t1", result: "ok")], at: 1)
        let live = try #require(update([user, work]).first { $0.id == "a1/1/group" })
        try #require(model.reveal(for: "a1")?.isSettled == false)
        #expect(model.hasReached(live))

        let next = message("a2", .assistant, [.markdown("Found it.")], at: 2, isLive: true)
        let settled = try #require(update([user, work, next]).first { $0.id == "a1/1/group" })
        try #require(model.reveal(for: "a1")?.isSettled == false)
        #expect(model.hasReached(settled))
    }

    /// Opening a group puts back work the reader has already passed, so its
    /// turn's messages jump rather than reveal it.
    @Test func togglingAGroupNamesItsTurnsMessages() {
        let policy = ChatTurnCollapse.Policy(overrides: ["u1": true])
        var opened = policy
        opened.groupOverrides = ["u1": ["a1/2/group": true]]
        let plan = ChatTurnCollapse.plan(for: conversation, status: .awaitingReply, policy: opened)
        #expect(plan.messageIDs(toggledSince: policy, by: opened) == ["a1", "a2", "a3"])
        var emptied = policy
        emptied.groupOverrides = ["u1": [:]]
        #expect(plan.messageIDs(toggledSince: policy, by: emptied).isEmpty)
    }

    @Test func aRebasedRevealPicksUpFromItsNewPosition() {
        guard AppSettings.shared.animateCharacterReveal else { return }
        let model = ChatRevealModel()
        model.screensDidWake()
        model.update(targets: [("m", 0)])
        model.update(targets: [("m", 200)])
        model.advance(by: 10)
        #expect(model.reveal(for: "m")?.position == 200)
        model.update(targets: [("m", 100)], rebasing: ["m": 50])
        let reveal = try? #require(model.reveal(for: "m"))
        #expect(reveal?.position == 50)
        #expect(reveal?.isSettled == false)
    }

    /// The final reply a finished turn uncovers reveals rather than settling,
    /// since the message showed nothing before.
    @Test func aReplyUncoveredAtTheEndReveals() {
        guard AppSettings.shared.animateCharacterReveal else { return }
        let model = ChatRevealModel()
        model.screensDidWake()
        model.update(targets: [("m", 0)])
        model.update(targets: [("m", 0)])
        model.update(targets: [("m", 40)], settling: ["m"])
        #expect(model.reveal(for: "m")?.isSettled == false)
    }

    // MARK: - Live status

    /// A plan can hide the newest message whole only by hand; the working
    /// indicator still attaches to it rather than vanishing.
    @Test func aHiddenNewestMessageStillCarriesTheIndicator() {
        let messages = Array(conversation.prefix(3))
        var plan = ChatTurnCollapse.Plan()
        plan.newest.members["a2"] = .init(turnKey: "u1", hiddenBlocks: [0], isHidden: true)
        let result = ChatPieceSplitter.pieces(for: messages, status: .working, hiddenToolUseIDs: [], turns: plan, dimensions: dimensions)
        #expect(result.last?.id == ChatPieceSplitter.workingID)
        #expect(result.last?.messageID == "a2")
        #expect(!result.contains { $0.id == "a2/0" })
        let idle = ChatPieceSplitter.pieces(for: messages, status: .awaitingReply, hiddenToolUseIDs: [], turns: plan, dimensions: dimensions)
        #expect(!idle.contains { $0.messageID == "a2" })
    }


    @Test func settingOffCollapsesNothing() {
        let result = pieces(conversation, policy: .init(collapsesFinishedTurns: false))
        #expect(result.contains { $0.messageID == "a1" })
        #expect(result.first { $0.id == "u1/turn" }?.content == .turnToggle(Toggle(turnKey: "u1", isExpanded: true, duration: 94)))
    }

    @Test func aDisabledPolicyAddsNoRows() {
        #expect(!pieces(conversation, policy: .disabled).contains { $0.kindName == "turnToggle" })
    }

    @Test func finishedMessagesSettleTheirReveal() {
        let plan = ChatTurnCollapse.plan(for: conversation, status: .awaitingReply, policy: .init())
        #expect(plan.finishedMessageIDs == ["a1", "a2", "a3", "a4"])
    }

    // MARK: - Label

    @Test func missingTimestampsDropTheDuration() {
        let messages = [
            message("u1", .user, [.markdown("Go")]),
            message("a1", .assistant, [toolCall("t1"), .markdown("Done")], at: 5),
            message("u2", .user, [.markdown("Next")])
        ]
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggles["a1"]?.duration == nil)
        #expect(ChatTurnCollapse.label(duration: nil) == "Worked")
    }

    @Test func durationsReadToTheSecond() {
        #expect(ChatTurnCollapse.label(duration: 94) == "Worked for 1m 34s")
        #expect(ChatTurnCollapse.formatted(42) == "42s")
        #expect(ChatTurnCollapse.formatted(120) == "2m")
        #expect(ChatTurnCollapse.formatted(3_900) == "1h 5m")
        #expect(ChatTurnCollapse.formatted(-3) == "0s")
    }

    // MARK: - Cache

    /// Streams the newest turn, changes status, sends, interrupts, edits an
    /// earlier turn and toggles one, checking each step against a fresh plan.
    @Test func theCachedPlanMatchesAFreshOne() {
        let cache = ChatTurnCollapse.PlanCache()
        var messages = Array(conversation.prefix(2))
        var steps: [([ChatMessage], TaskStatus, ChatTurnCollapse.Policy)] = []
        steps.append((messages, .working, .init()))
        messages[1].isLive = true
        steps.append((messages, .working, .init()))
        messages[1].blocks.append(.markdown("More"))
        messages[1].isLive = false
        steps.append((messages, .working, .init()))
        messages += [conversation[2], conversation[3]]
        steps.append((messages, .working, .init()))
        steps.append((messages, .awaitingReply, .init()))
        messages.append(message("plume.optimistic.sent.x", .user, [.markdown("Thanks")], at: 199))
        steps.append((messages, .working, .init()))
        messages.removeLast()
        messages += [conversation[4], conversation[5]]
        steps.append((messages, .working, .init()))
        messages.append(message("i", .user, [.injected(.interrupted, text: "[Request interrupted by user]")], at: 210))
        steps.append((messages, .interrupted, .init()))
        messages[2].blocks.append(.markdown("Edited"))
        steps.append((messages, .interrupted, .init()))
        steps.append((messages, .interrupted, .init(overrides: ["u1": true])))
        steps.append((messages, .interrupted, .init(collapsesFinishedTurns: false)))
        steps.append((messages, .interrupted, .disabled))
        steps.append((messages, .awaitingReply, .init()))

        for (messages, status, policy) in steps {
            #expect(cache.plan(for: messages, status: status, policy: policy)
                == ChatTurnCollapse.plan(for: messages, status: status, policy: policy))
        }
    }

    @Test func theCacheRebuildsTheSameAsAFreshSplit() {
        let cache = ChatPieceCache()
        for policy in [ChatTurnCollapse.Policy(), .init(overrides: ["u1": true]), .init()] {
            let plan = ChatTurnCollapse.plan(for: conversation, status: .awaitingReply, policy: policy)
            let cached = cache.pieces(for: conversation, status: .awaitingReply, hiddenToolUseIDs: [], turns: plan, dimensions: dimensions)
            #expect(cached == pieces(conversation, policy: policy))
        }
    }

    // MARK: - Revealing a hidden piece

    /// Only a collapsed turn takes an override, so a turn that has nothing
    /// folded yet still folds on the next send. The jump is asked for either
    /// way.
    @Test(arguments: [nil, true, false] as [Bool?])
    func revealExpandsOnlyACollapsedTurn(toggleExpanded: Bool?) {
        let tabID = UUID()
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let controller = ChatListController()
        defer { controller.tearDown() }
        let commands = ChatListCommands()
        commands.controller = controller
        var pieces = [ChatPiece(id: "a1/0", messageID: "a1", role: .assistant, content: .markdown(.paragraph("Done."), index: 0), wash: .none)]
        if let toggleExpanded {
            pieces.insert(ChatPiece(
                id: ChatTurnCollapse.toggleID("u1"), messageID: "a1", role: .assistant,
                content: .turnToggle(Toggle(turnKey: "u1", isExpanded: toggleExpanded)), wash: .none
            ), at: 0)
        }
        controller.update(ChatListInputs(pieces: pieces, tabID: tabID))

        commands.reveal(pieceID: "a2/0", turnKey: "u1")

        let expected: [String: Bool] = toggleExpanded == false ? ["u1": true] : [:]
        #expect(ChatTurnExpansion.forTab(tabID).overrides == expected)
        #expect(controller.awaitedJump == "a2/0")
    }

    /// A live turn has no row, so revealing opens only the group hiding the
    /// piece, and find folds just that group again.
    @Test func revealOpensTheLiveGroupHidingThePiece() {
        let tabID = UUID()
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let controller = ChatListController()
        defer { controller.tearDown() }
        let commands = ChatListCommands()
        commands.controller = controller
        let plan = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init())
        controller.update(ChatListInputs(pieces: pieces(liveTurn, status: .working), tabID: tabID))
        let groups = Set(controller.inputs.pieces.compactMap { piece -> String? in
            guard case .turnGroup(let group) = piece.content else { return nil }
            return group.id
        })
        #expect(groups == ["a1/0/group", "a1/2/group"])
        #expect(plan.newest.liveGroup?.id == "a1/2/group")

        let group = ChatTurnCollapse.groupID(hiding: "a2/0", messageID: "a2", in: liveTurn, among: groups)
        #expect(group == "a1/2/group")
        commands.reveal(pieceID: "a2/0", turnKey: "u1", group: group)
        let expansion = ChatTurnExpansion.forTab(tabID)
        #expect(expansion.groupOverrides == ["u1": ["a1/2/group": true]])
        #expect(expansion.overrides.isEmpty)
        #expect(controller.awaitedJump == "a2/0")

        expansion.setExpanded(false, group: "a1/2/group", turn: "u1")
        #expect(commands.expandTurnForFind("u1", group: "a1/0/group"))
        #expect(expansion.isOpenedByFind(turn: "u1"))
        #expect(expansion.foldForFind(turn: "u1"))
        #expect(expansion.groupOverrides == ["u1": ["a1/2/group": false]])
    }

    /// Find reaching into a finished, collapsed turn expands the turn and
    /// opens only the group holding the match, and folds both back.
    @Test func findOpensTheTurnAndOnlyTheGroupHoldingTheMatch() {
        let tabID = UUID()
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let controller = ChatListController()
        defer { controller.tearDown() }
        let commands = ChatListCommands()
        commands.controller = controller
        controller.update(ChatListInputs(pieces: pieces(conversation), tabID: tabID))

        let group = ChatTurnCollapse.groupID(hiding: "a2/0", messageID: "a2", in: conversation)
        #expect(group == "a1/2/group")
        #expect(commands.revealMatch(ChatFindMatch(pieceID: "a2/0", range: 0..<1), turnKey: "u1", group: group, obstructedTop: 0))
        let expansion = ChatTurnExpansion.forTab(tabID)
        #expect(expansion.overrides == ["u1": true])
        #expect(expansion.groupOverrides == ["u1": ["a1/2/group": true]])

        #expect(expansion.foldForFind(turn: "u1"))
        #expect(expansion.overrides.isEmpty)
        #expect(expansion.groupOverrides.isEmpty)
    }

    /// Without the groups the list draws, the group is the one opening at
    /// the first block of the piece's run.
    @Test func theGroupHidingAPieceNeedsNoPlan() {
        #expect(ChatTurnCollapse.groupID(hiding: "a1/0", messageID: "a1", in: liveTurn) == "a1/0/group")
        #expect(ChatTurnCollapse.groupID(hiding: "a2/0", messageID: "a2", in: liveTurn) == "a1/2/group")
        #expect(ChatTurnCollapse.groupID(hiding: "a1/1/0", messageID: "a1", in: liveTurn) == nil)
    }

    /// The run stops where the turn's work starts, so work right after an
    /// input that opened the turn, or a command's expansion, never names a
    /// group in the message that did. Each answer is a group the list draws.
    @Test func theGroupHidingAPieceNeverReachesPastItsTurnsWork() {
        let work = message("a1", .assistant, [toolCall("t1")], at: 5)
        let note = injected("note", .taskNotification, at: 4)
        let woken = [
            message("u0", .user, [.markdown("Go")], at: 0),
            message("a0", .assistant, [.markdown("Started it.")], at: 1, stop: endTurn),
            note, work
        ]
        let command = [
            message("u1", .user, [.injected(.slashCommand(name: "/debug"), text: "<command-name>/debug</command-name>")], at: 0),
            injected("body", .skill(name: "debug"), at: 1),
            work
        ]
        for messages in [woken, command] {
            let drawn = pieces(messages, status: .working).map(\.id)
            #expect(drawn.contains("a1/0/group"))
            #expect(ChatTurnCollapse.groupID(hiding: "a1/0", messageID: "a1", in: messages) == "a1/0/group")
        }
        #expect(ChatTurnCollapse.groupID(hiding: "note/0", messageID: "note", in: woken) == nil)
        #expect(ChatTurnCollapse.groupID(hiding: "body/0", messageID: "body", in: command) == nil)
    }

    /// A question ends the turn before it, its message's later calls
    /// included, so the next turn's work never names a group there.
    @Test func callsAfterAQuestionInItsOwnMessageStayInTheTurnItEnds() {
        var messages = askedTurn(answered: true)
        messages[2].blocks.append(toolCall("late", result: "ok"))
        messages.insert(message("b1", .assistant, [toolCall("t9", result: "ok")], at: 65), at: 3)
        let late = messages[2].blocks.count - 1
        let ask = messages[2].id
        let drawn = pieces(messages, policy: .init(overrides: ["u1": true, "q": true])).map(\.id)
        for (id, block) in [(ask, late), ("b1", 0)] {
            let group = ChatTurnCollapse.groupID(hiding: "\(id)/\(block)", messageID: id, in: messages)
            #expect(group == "\(id)/\(block)/group")
            #expect(drawn.contains("\(id)/\(block)/group"))
        }
    }

    /// A piece the live turn shows, such as its text, is in no group.
    @Test func theGroupHidingAPieceOpensAtOrBeforeIt() {
        let groups: Set<String> = ["a1/0/group", "a1/2/group"]
        #expect(ChatTurnCollapse.groupID(hiding: "a1/0", messageID: "a1", in: liveTurn, among: groups) == "a1/0/group")
        #expect(ChatTurnCollapse.groupID(hiding: "a1/2", messageID: "a1", in: liveTurn, among: groups) == "a1/2/group")
        #expect(ChatTurnCollapse.groupID(hiding: "a2/0", messageID: "a2", in: liveTurn, among: groups) == "a1/2/group")
        #expect(ChatTurnCollapse.groupID(hiding: "a1/1/0", messageID: "a1", in: liveTurn, among: groups) == nil)
        #expect(ChatTurnCollapse.groupID(hiding: "u1/0/0", messageID: "u1", in: liveTurn, among: groups) == nil)
        #expect(ChatTurnCollapse.groupID(hiding: "a2/0", messageID: "a2", in: liveTurn, among: []) == nil)
        let textAfterGroup = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1"), .markdown("Found it.")], at: 1, isLive: true)
        ]
        #expect(ChatTurnCollapse.groupID(hiding: "a1/1/0", messageID: "a1", in: textAfterGroup, among: ["a1/0/group"]) == nil)
    }

    /// Find never sets a whole-turn override on a turn with no row: one
    /// would remove every group and outlive the turn.
    @Test func findNeverOverridesALiveTurn() {
        let tabID = UUID()
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let controller = ChatListController()
        defer { controller.tearDown() }
        let commands = ChatListCommands()
        commands.controller = controller
        controller.update(ChatListInputs(pieces: pieces(liveTurn, status: .working), tabID: tabID))

        #expect(!commands.expandTurnForFind("u1"))
        #expect(!commands.revealMatch(ChatFindMatch(pieceID: "a1/1/0", range: 0..<3), turnKey: "u1", reopening: true, obstructedTop: 0))
        #expect(ChatTurnExpansion.forTab(tabID).overrides.isEmpty)
        #expect(ChatTurnExpansion.forTab(tabID).groupOverrides.isEmpty)
    }

    /// A group mounts with the plan, as the working indicator would, not
    /// once the text before it has revealed.
    @Test func aGroupDoesNotWaitForTheReveal() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Let me check."), toolCall("t1")], at: 1, isLive: true)
        ]
        let live = pieces(messages, status: .working).first { $0.id == "a1/1/group" }
        #expect(live?.revealOffset == 0)
        let later = messages + [message("a2", .assistant, [.markdown("Found it.")], at: 3, isLive: true)]
        let settled = pieces(later, status: .working).first { $0.id == "a1/1/group" }
        #expect(settled?.revealOffset == 0)
    }
}

private extension ChatTurnCollapse.Plan {
    var members: [String: ChatTurnCollapse.Member] { earlier.members.merging(newest.members) { $1 } }
    var toggles: [String: ChatTurnCollapse.Toggle] { earlier.toggles.merging(newest.toggles) { $1 } }
}
