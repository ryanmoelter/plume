import Foundation
import Testing
@testable import Plume

/// Every turn folds its work behind one toggle row, live or finished: a turn
/// ends where the agent paused, so input after the pause opens the next one;
/// only the reply that ended it, notices and questions stay; the live turn's
/// row names what it is doing in place of the working indicator; finishing
/// keeps the state; and the setting turns the default off.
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

    @Test func onlyAFinishedTurnHoldsTheReaderOnItsToggle() {
        let live = Toggle(turnKey: "a", isExpanded: false, activity: .working)
        let finished = Toggle(turnKey: "b", isExpanded: false, duration: 12)
        #expect(!live.holdsReaderOnToggle)
        #expect(finished.holdsReaderOnToggle)
    }

    private let endTurn = "end_turn"

    private func toolCall(_ id: String, interactive: InteractiveToolPayload? = nil, result: String? = nil) -> ChatBlock {
        .toolCall(ToolCall(
            id: id,
            name: "Read",
            summary: ToolCallSummary(name: "Read", detail: "a file"),
            input: .json("{}"),
            interactive: interactive,
            result: result
        ))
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

    @Test func expandingRestoresEveryPieceAfterTheRow() {
        let expanded = pieces(conversation, policy: .init(overrides: ["u1": true, "u2": true]))
        let plain = ChatPieceSplitter.pieces(for: conversation, status: .awaitingReply, hiddenToolUseIDs: [], dimensions: dimensions)
        #expect(expanded.filter { $0.id != "u1/turn" && $0.id != "u2/turn" }.map(\.id) == plain.map(\.id))
        let collapsed = pieces(conversation)
        #expect(Set(collapsed.map(\.id)).isSubset(of: Set(expanded.map(\.id))))
        #expect(expanded.firstIndex { $0.id == "u1/turn" } == 1)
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
        #expect(live.toggle(before: "a1")?.activity == nil)
        #expect(live.toggle(before: "a2")?.activity != nil)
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

    /// Text on a row that went on to a tool call is never the reply, and
    /// live text shows only once its row ends the turn.
    @Test func aLiveCollapsedTurnHidesTextUntilItEndsTheTurn() {
        var messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.thinking("hm"), .markdown("Let me check."), toolCall("t1", result: "ok")], at: 1, stop: "tool_use"),
            message("a2", .assistant, [.markdown("Found it.")], at: 3, isLive: true)
        ]
        #expect(pieces(messages, status: .working).map(\.id) == ["u1/0/0", "u1/turn"])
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
        #expect(ChatTurnCollapse.plan(for: messages, status: .working, policy: .init()).member("a1")?.hiddenBlocks == [0, 1])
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
        #expect(plan.toggle(before: "a4")?.activity == .tool(name: "Read", detail: "a file"))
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
        #expect(plan.toggles["a1"]?.activity == .waitingForYou)
        #expect(plan.toggles["a1"]?.isExpanded == false)
        #expect(plan.finishedMessageIDs.isEmpty)
    }

    /// Its streamed text still reveals rather than settling.
    @Test func aLiveMessageKeepsItsTurnLive() {
        var messages = conversation
        messages[5].isLive = true
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggles["a4"]?.activity == .tool(name: "Read", detail: "a file"))
        #expect(plan.toggles["a4"]?.duration == nil)
        #expect(!plan.finishedMessageIDs.contains("a4"))
    }

    @Test func anOptimisticRowCollapsesTheTurnBeforeIt() {
        let sent = conversation.prefix(4) + [message("plume.optimistic.sent.x", .user, [.markdown("Next")], at: 120)]
        let result = pieces(Array(sent), status: .working)
        #expect(result.first { $0.id == "u1/turn" }?.content == .turnToggle(Toggle(turnKey: "u1", isExpanded: false, duration: 94)))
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
        #expect(running.toggles["a1"]?.activity == .tool(name: "Read", detail: "a file"))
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
        #expect(plan.toggles["a9"]?.activity != nil)
        #expect(plan.toggles["a9"]?.startedAt == start.addingTimeInterval(600))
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

        let expanded = pieces(messages, policy: .init(overrides: ["u1": true]))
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

    @Test func aLiveTurnWithHiddenWorkStartsCollapsed() {
        let plan = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init())
        #expect(plan.toggle(before: "a1") == Toggle(
            turnKey: "u1", isExpanded: false, duration: nil,
            activity: .tool(name: "Read", detail: "a file"), startedAt: start
        ))
        let off = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init(collapsesFinishedTurns: false))
        #expect(off.toggle(before: "a1")?.isExpanded == true)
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

    /// The row keeps its id, so finishing wipes its label in place.
    @Test func finishingKeepsTheTurnCollapsed() {
        let live = pieces(Array(conversation.prefix(3)), status: .working)
        let ending = pieces(Array(conversation.prefix(4)), status: .working)
        let finished = pieces(Array(conversation.prefix(4)), status: .awaitingReply)
        #expect(live.first { $0.id == "u1/turn" }?.content == .turnToggle(Toggle(
            turnKey: "u1", isExpanded: false, activity: .tool(name: "Read", detail: "a file"), startedAt: start
        )))
        #expect(finished.first { $0.id == "u1/turn" }?.content == .turnToggle(Toggle(turnKey: "u1", isExpanded: false, duration: 94)))
        #expect(ending.first { $0.id == "u1/turn" }?.content == finished.first { $0.id == "u1/turn" }?.content)
        #expect(ending.map(\.id) == finished.map(\.id))
    }

    @Test func anOverrideMadeWhileLiveOutlastsTheTurn() {
        let policy = ChatTurnCollapse.Policy(overrides: ["u1": true])
        #expect(ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: policy).toggle(before: "a1")?.isExpanded == true)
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
        #expect(ChatTurnCollapse.activity(of: work[...], status: status) == expected)
    }

    @Test func aPendingCallWithADescriptionNamesOnlyThat() {
        let call = ToolCall(
            id: "t1",
            name: "Bash",
            summary: ToolCallSummary(name: "Bash", detail: "swift test", description: "Run the unit tests"),
            input: .json("{}")
        )
        let work = [message("a1", .assistant, [.toolCall(call)], at: 1)]
        let activity = ChatTurnCollapse.activity(of: work[...], status: .working)
        #expect(activity == .describedTool(name: "Bash", description: "Run the unit tests"))
        #expect(activity.toolLabel == "Run the unit tests")
        #expect(ChatTurnToggleRow.controlValue(of: Toggle(turnKey: "u1", isExpanded: false, activity: activity))
            == "collapsed, live: Run the unit tests")
    }

    /// A quick Read answered beside a long Bash: the row names the Bash.
    @Test func theActivityNamesTheNewestCallStillRunning() {
        let bash = ToolCall(id: "t1", name: "Bash", summary: ToolCallSummary(name: "Bash", detail: "make"), input: .json("{}"))
        let work = [
            message("a1", .assistant, [.toolCall(bash), toolCall("t2", result: "ok")], at: 1),
            message("a2", .assistant, [.thinking("hm")], at: 2)
        ]
        #expect(ChatTurnCollapse.activity(of: work[...], status: .working) == .tool(name: "Bash", detail: "make"))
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
        #expect(plan.toggle(before: "a1")?.startedAt == workStart)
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
        #expect(try #require(streaming.toggle(before: "a1")).activity != nil)
    }

    /// Answering a permission prompt restarts the tab's working clock, but
    /// the turn it was parked in carries on.
    @Test func aRestartedWorkingClockMidTurnKeepsTheTurnsStart() {
        var plan = ChatTurnCollapse.plan(for: liveTurn, status: .working, policy: .init())
        plan.anchorLiveClock(workStartedAt: start.addingTimeInterval(30))
        #expect(plan.liveTurnStartedAt == start)
        #expect(plan.toggle(before: "a1")?.startedAt == start)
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
        #expect(plan.toggle(before: "a1")?.startedAt == start)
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
        #expect(live.toggle(before: "a1")?.startedAt == sent)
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
        #expect(parked.map(\.id) == ["u1/0/0", "u1/turn", "a2/1"])
        #expect(parked.last?.content == .toolCall(ToolCall(
            id: "t2", name: "Read", summary: ToolCallSummary(name: "Read", detail: "a file"), input: .json("{}")
        ), isPending: true))
        #expect(pieces(messages, status: .working).map(\.id) == ["u1/0/0", "u1/turn"])
    }

    @Test func aCollapsedLiveRowStandsInForTheWorkingIndicator() {
        let collapsed = pieces(liveTurn, status: .working)
        #expect(!collapsed.contains { $0.content.isActivityIndicator })
        #expect(collapsed.map(\.id) == ["u1/0/0", "u1/turn"])

        let expanded = pieces(liveTurn, status: .working, policy: .init(overrides: ["u1": true]))
        #expect(expanded.last?.id == ChatPieceSplitter.workingID)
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

    /// Live text streams above the working indicator while the turn has no
    /// row, and the first call brings the row, which folds the text away.
    @Test func theFirstToolCallSwapsTheIndicatorForTheRow() {
        var messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Let me look")], at: 1)
        ]
        let before = pieces(messages, status: .working)
        #expect(before.map(\.id) == ["u1/0/0", "a1/0/0", ChatPieceSplitter.workingID])

        messages[1].blocks.append(toolCall("t1"))
        let after = pieces(messages, status: .working)
        #expect(after.map(\.id) == ["u1/0/0", "u1/turn"])
    }

    @Test func rapidTogglesAlternateTheIndicatorAndKeepIDsUnique() {
        var expanded = false
        for _ in 0..<6 {
            expanded.toggle()
            let result = pieces(liveTurn, status: .working, policy: .init(overrides: ["u1": expanded]))
            #expect(Set(result.map(\.id)).count == result.count)
            #expect(result.contains { $0.content.isActivityIndicator } == expanded)
            #expect(result.contains { $0.messageID == "a1" } == expanded)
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
        #expect(ChatTurnToggleRow.controlValue(of: Toggle(turnKey: "u1", isExpanded: false, duration: 94)) == "collapsed: Worked for 1m 34s")
        #expect(ChatTurnToggleRow.controlValue(of: Toggle(
            turnKey: "u1", isExpanded: false, activity: .tool(name: "Bash", detail: "npm test")
        )) == "collapsed, live: Bash: npm test")
        #expect(ChatTurnToggleRow.controlValue(of: Toggle(turnKey: "u1", isExpanded: true, activity: .working)) == "expanded, live: working")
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
}

private extension ChatTurnCollapse.Plan {
    var members: [String: ChatTurnCollapse.Member] { earlier.members.merging(newest.members) { $1 } }
    var toggles: [String: ChatTurnCollapse.Toggle] { earlier.toggles.merging(newest.toggles) { $1 } }
}
