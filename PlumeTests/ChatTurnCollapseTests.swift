import Foundation
import Testing
@testable import Plume

/// A finished turn folds its work behind one toggle row once a later user
/// message follows it: the final reply, notices and questions stay, the
/// live turn and the newest turn stay open, and the setting turns the
/// default off.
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
            message("u2", .user, [.injected(.interrupted, text: "[Request interrupted by user]")], at: 4),
            message("u3", .user, [.markdown("Try again")], at: 9)
        ]
        let result = pieces(messages)
        #expect(result.map(\.id) == ["u1/0/0", "u1/turn", "u2/0", "u3/0/0"])
    }

    /// The reader is watching the work the interruption cut short.
    @Test func anInterruptionFinishesTheTurnWithoutFoldingIt() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [.markdown("Starting"), toolCall("t1")], at: 1),
            message("u2", .user, [.injected(.interrupted, text: "[Request interrupted by user]")], at: 4)
        ]
        for status in [TaskStatus.interrupted, .working] {
            let plan = ChatTurnCollapse.plan(for: messages, status: status, policy: .init())
            #expect(plan.toggle(before: "a1") == Toggle(turnKey: "u1", isExpanded: true, duration: 1))
            #expect(plan.member("a1")?.hiddenBlocks.isEmpty == true)
        }
    }

    /// "Fixed it." ended the work the user asked for, and a background task
    /// woke the agent after it, so both replies stay.
    @Test func eachReplyBeforeAWakeUpStaysVisible() {
        let messages = [
            message("u1", .user, [.markdown("Fix the build")], at: 0),
            message("a1", .assistant, [.thinking("hm"), toolCall("t1")], at: 1),
            message("a2", .assistant, [.markdown("Fixed it.")], at: 5),
            injected("note", .taskNotification, at: 60),
            message("a3", .assistant, [toolCall("t2"), .markdown("The build passed.")], at: 61),
            message("u2", .user, [.markdown("Thanks")], at: 90)
        ]
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "a2/0/0", "note/0", "a3/1/0", "u2/0/0"])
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

    @Test func theLiveTurnNeverCollapsesNorShowsARow() {
        for status in [TaskStatus.working, .waitingOnSubagents, .permissionNeeded, .planApproval] {
            let result = pieces(Array(conversation.prefix(4)), status: status, policy: .init(overrides: ["u1": false]))
            #expect(!result.contains { $0.id == "u1/turn" })
            #expect(result.contains { $0.messageID == "a1" })
        }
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
        #expect(plan.member("plume.optimistic.sent.x")?.turnKey == "u2")
        #expect(ChatTurnCollapse.turnKey(containing: "plume.optimistic.sent.x", in: stale) == "u2")

        var fresh = stale
        fresh[fresh.count - 1] = message("plume.optimistic.sent.x", .user, [.markdown("Next")], at: 130)
        #expect(ChatTurnCollapse.plan(for: fresh, status: .working, policy: .init()).toggle(before: "a4")?.isExpanded == false)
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
        let result = pieces(Array(sent), status: .working)
        #expect(result.first { $0.id == "u1/turn" }?.content == .turnToggle(isExpanded: false, duration: 94))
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
        #expect(running.toggles.isEmpty)
        #expect(running.members["skill"]?.turnKey == "u1")
        #expect(running.members["a2"]?.turnKey == "u1")
        #expect(ChatTurnCollapse.turnKey(containing: "skill", in: messages) == "u1")
        #expect(ChatTurnCollapse.turnKey(containing: "u1", in: messages) == nil)

        let finished = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(finished.toggles["a1"]?.duration == 5)
    }

    /// A background task reporting back after the reply was read neither
    /// collapses the turn nor stretches its duration.
    @Test func aLateNotificationLeavesTheReadTurnOpen() {
        let messages = Array(conversation.prefix(4)) + [injected("note", .taskNotification, at: 600)]
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: .init())
        #expect(plan.toggles["a1"] == Toggle(turnKey: "u1", isExpanded: true, duration: 94))
        #expect(plan.members["note"]?.turnKey == "u1")
    }

    @Test func aNotificationThatWakesTheAgentKeepsTheTurnLive() {
        let messages = Array(conversation.prefix(4)) + [
            injected("note", .taskNotification, at: 600),
            message("a9", .assistant, [toolCall("t9")], at: 601)
        ]
        #expect(ChatTurnCollapse.plan(for: messages, status: .working, policy: .init()).toggles.isEmpty)
    }

    @Test func aCollapsedTurnKeepsItsUserRoleLinesVisible() {
        let messages = [
            message("u1", .user, [.markdown("Go")], at: 0),
            message("a1", .assistant, [toolCall("t1")], at: 1),
            injected("note", .taskNotification, at: 2),
            message("a2", .assistant, [toolCall("t2"), .markdown("Done")], at: 5),
            message("u2", .user, [.markdown("Next")], at: 9)
        ]
        #expect(pieces(messages).map(\.id) == ["u1/0/0", "u1/turn", "note/0", "a2/1/0", "u2/0/0"])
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
                content: .turnToggle(isExpanded: toggleExpanded, duration: nil), wash: .none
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
