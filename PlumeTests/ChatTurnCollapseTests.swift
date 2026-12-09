import Foundation
import Testing
@testable import Plume

/// A finished turn folds its work behind one toggle row once a later user
/// message follows it: the final reply, notices and questions stay, the
/// live turn and the newest turn stay open, and the setting turns the
/// default off.
@MainActor
struct ChatTurnCollapseTests {
    private let dimensions = Dimensions(bodySize: 13)
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private func message(
        _ id: String,
        _ role: ChatMessage.Role,
        _ blocks: [ChatBlock],
        at seconds: TimeInterval? = nil,
        isLive: Bool = false
    ) -> ChatMessage {
        ChatMessage(id: id, role: role, blocks: blocks, timestamp: seconds.map { start.addingTimeInterval($0) }, isLive: isLive)
    }

    private func toolCall(_ id: String, interactive: InteractiveToolPayload? = nil) -> ChatBlock {
        .toolCall(ToolCall(
            id: id,
            name: "Read",
            summary: ToolCallSummary(name: "Read", detail: "a file"),
            input: .json("{}"),
            interactive: interactive
        ))
    }

    /// Two turns: the first finished and followed by the second's prompt.
    private var conversation: [ChatMessage] {
        [
            message("u1", .user, [.markdown("Fix the build")], at: 0),
            message("a1", .assistant, [.thinking("hm"), .markdown("Looking."), toolCall("t1")], at: 2),
            message("a2", .assistant, [toolCall("t2")], at: 30),
            message("a3", .assistant, [.thinking("ok"), .markdown("Fixed it.\n\nAll green.")], at: 94),
            message("u2", .user, [.markdown("Thanks")], at: 200),
            message("a4", .assistant, [toolCall("t3"), .markdown("You're welcome.")], at: 205)
        ]
    }

    private func pieces(
        _ messages: [ChatMessage],
        status: TaskStatus = .awaitingReply,
        workStartedAt: Date? = nil,
        policy: ChatTurnCollapse.Policy = ChatTurnCollapse.Policy()
    ) -> [ChatPiece] {
        ChatPieceSplitter.pieces(
            for: messages,
            status: status,
            hiddenToolUseIDs: [],
            turns: ChatTurnCollapse.plan(for: messages, status: status, workStartedAt: workStartedAt, policy: policy),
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
            "u2/0/0", "u2/turn", "a4/0", "a4/1/0"
        ])
        #expect(result[1].content == .turnToggle(isExpanded: false, duration: 94))
        #expect(result[5].content == .turnToggle(isExpanded: true, duration: 5))
    }

    @Test func aCollapsedTurnBuildsNoPiecesForItsHiddenMessages() {
        let result = pieces(conversation)
        #expect(!result.contains { $0.messageID == "a1" || $0.messageID == "a2" })
    }

    @Test func expandingRestoresEveryPieceAfterTheRow() {
        let expanded = pieces(conversation, policy: .init(overrides: ["u1": true]))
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

    @Test func aTurnWithNoFinalTextHidesAllItsWork() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Starting"), toolCall("t1")], at: 1),
            message("u2", .user, [.injected(.interrupted, text: "[Request interrupted by user]")], at: 4)
        ]
        let result = pieces(messages)
        #expect(result.map(\.id) == ["u1/0/0", "u1/turn", "u2/0"])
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

    @Test func theNewestTurnStaysOpenUntilTheNextMessage() {
        let result = pieces(Array(conversation.prefix(4)))
        #expect(result.first { $0.id == "u1/turn" }?.content == .turnToggle(isExpanded: true, duration: 94))
        #expect(result.contains { $0.messageID == "a1" })
    }

    /// A message sent into the running turn shows after it before the
    /// transcript carries it; the turn's clock started before its work.
    @Test func theLiveTurnNeverCollapsesNorShowsARow() {
        let running = Array(conversation.prefix(3)) + [
            message("plume.optimistic.sent.x", .user, [.markdown("Also this")], at: 40)
        ]
        let result = pieces(running, status: .working, workStartedAt: start, policy: .init(overrides: ["u1": false]))
        #expect(!result.contains { $0.id == "u1/turn" })
        #expect(result.contains { $0.messageID == "a1" })
    }

    @Test func aTurnParkedOnAQuestionStaysOpen() {
        let plan = ChatTurnCollapse.plan(for: Array(conversation.prefix(4)), status: .questionAsked, policy: .init())
        #expect(plan.toggles.isEmpty)
    }

    @Test func aLiveMessageKeepsItsTurnOpen() {
        var messages = conversation
        messages[5].isLive = true
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init(overrides: ["u2": false]))
        #expect(plan.toggles["a4"] == nil)
        #expect(plan.members["a4"]?.hiddenBlocks.isEmpty == true)
    }

    @Test func anOptimisticRowCollapsesTheTurnBeforeIt() {
        let sent = conversation.prefix(4) + [message("plume.optimistic.sent.x", .user, [.markdown("Next")], at: 120)]
        let result = pieces(Array(sent), status: .working, workStartedAt: start.addingTimeInterval(120))
        #expect(result.first { $0.id == "u1/turn" }?.content == .turnToggle(isExpanded: false, duration: 94))
    }

    @Test func settingOffCollapsesNothing() {
        let result = pieces(conversation, policy: .init(collapsesFinishedTurns: false))
        #expect(result.contains { $0.messageID == "a1" })
        #expect(result.first { $0.id == "u1/turn" }?.content == .turnToggle(isExpanded: true, duration: 94))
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

    @Test func theCacheRebuildsTheSameAsAFreshSplit() {
        let cache = ChatPieceCache()
        for policy in [ChatTurnCollapse.Policy(), .init(overrides: ["u1": true]), .init()] {
            let plan = ChatTurnCollapse.plan(for: conversation, status: .awaitingReply, policy: policy)
            let cached = cache.pieces(for: conversation, status: .awaitingReply, hiddenToolUseIDs: [], turns: plan, dimensions: dimensions)
            #expect(cached == pieces(conversation, policy: policy))
        }
    }
}
