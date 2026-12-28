import AppKit
import Foundation
import Testing
@testable import Plume

/// A sent message shows as a row from the moment it leaves for the CLI until
/// the transcript carries it, and never both at once. Each transcript row
/// settles at most the earliest message it fits, by the uuid the transport
/// sent it under where there is one, otherwise by text against rows newer
/// than the send.
@MainActor
struct OptimisticSentMessageTests {
    private let image = ChatImage(mediaType: "image/png", base64: "abc")

    private func user(_ id: String, _ text: String, sentID: String? = nil) -> ChatMessage {
        ChatMessage(id: id, role: .user, blocks: [.markdown(text)], timestamp: nil, sentID: sentID)
    }

    private func assistant(_ id: String, _ text: String) -> ChatMessage {
        ChatMessage(id: id, role: .assistant, blocks: [.markdown(text)], timestamp: nil)
    }

    private func sent(
        _ text: String, uuid: String? = nil, turn: String? = nil, earlier: Set<String> = [],
        after anchor: String? = nil, live: String? = nil
    ) -> OptimisticSentMessage {
        OptimisticSentMessage(
            blocks: [.text(text)], transcriptID: uuid, turnID: turn, earlierRowIDs: earlier,
            anchorID: anchor, liveAnchorID: live
        )
    }

    // MARK: - Reconciliation

    @Test func anUnsettledMessageRendersAfterTheTranscript() {
        let transcript = [user("u1", "hello"), assistant("a1", "hi")]
        let message = sent("next question", uuid: "u2", earlier: ["u1"])

        let rendered = OptimisticChatReconciler.messages(transcript: transcript, pending: nil, sent: [message])

        #expect(rendered.map(\.id) == ["u1", "a1", message.id])
        #expect(rendered.last?.blocks == [.markdown("next question")])
        #expect(rendered.last?.role == .user)
    }

    @Test func theRowWrittenUnderItsUUIDSettlesIt() {
        let message = sent("next", uuid: "u2", earlier: ["u1"])
        let transcript = [user("u1", "hello"), user("u2", "next")]

        let rendered = OptimisticChatReconciler.messages(transcript: transcript, pending: nil, sent: [message])

        #expect(rendered.map(\.id) == ["u1", "u2"])
        #expect(OptimisticSentMessage.unsettled([message], in: transcript).isEmpty)
    }

    /// A message that joined a running turn is written as an attachment row
    /// under the CLI's own uuid, naming the one Plume sent as `source_uuid`.
    @Test func anAttachmentRowNamingTheSentUUIDSettlesIt() throws {
        let line = #"{"type":"attachment","uuid":"att-1","parentUuid":null,"attachment":{"type":"queued_command","prompt":[{"type":"text","text":"also this"}],"source_uuid":"sent-1","commandMode":"prompt"}}"#
        let transcript = TranscriptParser.parse(Data(line.utf8)).messages
        let row = try #require(transcript.first)
        #expect(row.id == "att-1")
        #expect(row.sentID == "sent-1")

        #expect(OptimisticSentMessage.unsettled([sent("different text", uuid: "sent-1")], in: transcript).isEmpty)
    }

    @Test func aRepeatedMessageWaitsForItsOwnRow() {
        let first = sent("yes", earlier: ["u1"])
        let second = sent("yes", earlier: ["u1"])
        let oneArrived = [user("u1", "yes"), user("u2", "yes")]

        let remaining = OptimisticSentMessage.unsettled([first, second], in: oneArrived)

        #expect(remaining.map(\.id) == [second.id])
        // The row the first one took stays spoken for once it is gone.
        #expect(OptimisticSentMessage.unsettled(remaining, in: oneArrived).map(\.id) == [second.id])
        #expect(OptimisticSentMessage.unsettled(remaining, in: oneArrived + [user("u3", "yes")]).isEmpty)
    }

    @Test func aRowReadBeforeTheMessageWasRecordedStillSettlesItByUUID() {
        let message = sent("also this", uuid: "s1", earlier: ["att-1"])
        #expect(OptimisticSentMessage.unsettled([message], in: [user("att-1", "also this", sentID: "s1")]).isEmpty)
    }

    @Test func anEarlierRowWithTheSameTextNeverSettlesIt() {
        let message = sent("yes", earlier: ["u1"])
        #expect(OptimisticSentMessage.unsettled([message], in: [user("u1", "yes")]).map(\.id) == [message.id])
    }

    @Test func aUUIDNamedRowSettlesItsOwnMessageWhateverTheOrder() {
        let first = sent("one", uuid: "s1")
        let second = sent("two", uuid: "s2")

        let remaining = OptimisticSentMessage.unsettled([first, second], in: [user("s2", "two")])

        #expect(remaining.map(\.id) == [first.id])
    }

    /// The uuid of the row it named outranks the text an earlier message
    /// would match, so a later message never takes an earlier one's row.
    @Test func aNamedRowIsNotTakenByAnEarlierMessageWithTheSameText() {
        let first = sent("yes", uuid: "s1")
        let second = sent("yes", uuid: "s2")

        let remaining = OptimisticSentMessage.unsettled([first, second], in: [user("s2", "yes")])

        #expect(remaining.map(\.id) == [first.id])
    }

    /// Claude Code expands a slash command and may write no row under the
    /// uuid, so the expanded line settles it by text.
    @Test func aSlashCommandSettlesByItsExpandedLine() {
        let message = sent("/review   DROID-344", uuid: "s1", earlier: ["u1"])
        let expanded = ChatMessage(
            id: "u2",
            role: .user,
            blocks: [.injected(
                .slashCommand(name: "/review", arguments: "DROID-344"),
                text: "<command-name>/review</command-name>\n<command-args>DROID-344</command-args>"
            )],
            timestamp: nil
        )

        #expect(OptimisticSentMessage.unsettled([message], in: [user("u1", "hi"), expanded]).isEmpty)
        #expect(message.message.blocks.count == 1)
        if case .injected(let kind, _) = message.message.blocks.first {
            #expect(kind.slashCommandLine?.line == "/review DROID-344")
        } else {
            Issue.record("a slash command renders as its marker")
        }
    }

    @Test func aCodexRowInTheMessagesTurnSettlesIt() {
        let message = sent("hello", turn: "t2")
        let row = user(CodexItemStore.messageID(itemID: "item-9", turnID: "t2"), "hello $skill")

        #expect(OptimisticSentMessage.unsettled([message], in: [row]).isEmpty)
        #expect(OptimisticSentMessage.unsettled(
            [message], in: [user(CodexItemStore.messageID(itemID: "item-1", turnID: "t1"), "other")]
        ).count == 1)
    }

    /// The turn's prompt may not be read yet when a steer is recorded, and
    /// a first message has no sent message to claim it.
    @Test func aSteerNeverSettlesAgainstItsTurnsPrompt() {
        let steer = OptimisticSentMessage(blocks: [.text("also")], turnID: "t2", steersTurn: true)
        let prompt = user(CodexItemStore.messageID(itemID: "item-1", turnID: "t2"), "start")
        let steerRow = user(CodexItemStore.messageID(itemID: "item-4", turnID: "t2"), "also")

        #expect(OptimisticSentMessage.unsettled([steer], in: [prompt]).count == 1)
        #expect(OptimisticSentMessage.unsettled([steer], in: [prompt, steerRow]).isEmpty)
    }

    @Test func anImageShowsInTheRowAndAnImageOnlyRowSettlesAnImageOnlyMessage() {
        let withText = OptimisticSentMessage(blocks: [.text("look"), .image(image)])
        #expect(withText.message.blocks == [.markdown("look"), .image(image)])

        let imageOnly = OptimisticSentMessage(blocks: [.image(image)])
        #expect(imageOnly.message.blocks == [.image(image)])
        let row = ChatMessage(id: "u1", role: .user, blocks: [.image(image)], timestamp: nil)
        #expect(OptimisticSentMessage.unsettled([imageOnly], in: [row]).isEmpty)
        #expect(OptimisticSentMessage.unsettled([imageOnly], in: [user("u2", "words")]).count == 1)
    }

    @Test func anAssistantQuotingTheTextNeverSettlesIt() {
        let message = sent("hello")
        #expect(OptimisticSentMessage.unsettled([message], in: [assistant("a1", "hello")]).count == 1)
    }

    @Test func theTabsFirstMessageAlreadyStandsInForTheSameText() {
        let store = PendingFirstMessageStore()
        let tabID = UUID()
        store.set(OptimisticFirstMessage(text: "start here"), forTab: tabID)

        #expect(OptimisticSentMessage.recording([.text("start here")], tabID: tabID, transcript: [], firstMessages: store) == nil)
        let other = OptimisticSentMessage.recording(
            [.text("something else")], tabID: tabID, transcript: [user("u1", "old")], firstMessages: store
        )
        #expect(other?.earlierRowIDs == ["u1"])
    }

    // MARK: - Where a row sits

    @Test func aSentRowStaysAfterTheRowItWasSentAfter() throws {
        let message = try #require(OptimisticSentMessage.recording(
            [.text("also this")], tabID: UUID(), transcript: [user("u1", "go"), assistant("a1", "working")],
            firstMessages: PendingFirstMessageStore()
        ))
        #expect(message.anchorID == "a1")
        let transcript = [user("u1", "go"), assistant("a1", "working"), assistant("a2", "more"), assistant("a3", "done")]

        let rendered = OptimisticChatReconciler.messages(transcript: transcript, pending: nil, sent: [message])

        #expect(rendered.map(\.id) == ["u1", "a1", message.id, "a2", "a3"])
        #expect(rendered[2].followsMessageID == "a1")
    }

    @Test func aRowWithNoAnchorOrAMissingOneAppends() {
        let unanchored = sent("first")
        let lost = sent("second", after: "gone")
        let transcript = [user("u1", "go"), assistant("a1", "done")]

        let rendered = OptimisticChatReconciler.messages(transcript: transcript, pending: nil, sent: [unanchored, lost])

        #expect(rendered.map(\.id) == ["u1", "a1", unanchored.id, lost.id])
    }

    @Test func rowsOnOneAnchorKeepTheOrderTheyWereSentIn() {
        let first = sent("one", after: "a1")
        let second = sent("two", after: "a1")
        let transcript = [user("u1", "go"), assistant("a1", "working"), assistant("a2", "done")]

        let rendered = OptimisticChatReconciler.messages(transcript: transcript, pending: nil, sent: [first, second])

        #expect(rendered.map(\.id) == ["u1", "a1", first.id, second.id, "a2"])
    }

    /// B was sent after A, so it goes below A's copy once that lands, even
    /// though both were sent after a1.
    @Test func aRowMovesBelowTheCopyOfAMessageSentBeforeIt() throws {
        let a = sent("one", uuid: "s1", after: "a1")
        let b = sent("two", uuid: "s2", after: "a1")
        let transcript = [user("u1", "go"), assistant("a1", "working"), user("s1", "one"), assistant("a2", "more")]

        let rendered = OptimisticChatReconciler.messages(transcript: transcript, pending: nil, sent: [a, b])
        let remaining = try #require(OptimisticSentMessage.unsettled([a, b], in: transcript).first)

        #expect(rendered.map(\.id) == ["u1", "a1", "s1", b.id, "a2"])
        #expect(remaining.anchorID == "s1")
    }

    @Test func aRowAnchoredPastTheEarlierCopyStaysPut() throws {
        let a = sent("one", uuid: "s1", after: "a1")
        let b = sent("two", uuid: "s2", after: "a2")
        let transcript = [user("u1", "go"), user("s1", "one"), assistant("a1", "working"), assistant("a2", "more"), assistant("a3", "done")]

        let remaining = try #require(OptimisticSentMessage.unsettled([a, b], in: transcript).first)

        #expect(remaining.anchorID == "a2")
    }

    /// The reply streaming at send time is written after the row's anchor,
    /// so the row follows it once it lands.
    @Test func aRowFollowsTheReplyThatWasStreamingWhenItWasSent() throws {
        let transcript = [user("u1", "go"), assistant("a1", "working")]
        let message = try #require(OptimisticSentMessage.recording(
            [.text("also this")], tabID: UUID(), transcript: transcript, liveMessageID: "a2",
            firstMessages: PendingFirstMessageStore()
        ))
        #expect(message.anchorID == "a1")
        #expect(message.liveAnchorID == "a2")
        #expect(message.message.followsMessageID == "a2")

        let before = OptimisticChatReconciler.messages(transcript: transcript, pending: nil, sent: [message])
        #expect(before.map(\.id) == ["u1", "a1", message.id])
        let landed = transcript + [assistant("a2", "Done."), assistant("a3", "more")]
        let after = OptimisticChatReconciler.messages(transcript: landed, pending: nil, sent: [message])
        #expect(after.map(\.id) == ["u1", "a1", "a2", message.id, "a3"])

        let alreadyRead = OptimisticSentMessage.recording(
            [.text("also this")], tabID: UUID(), transcript: landed, liveMessageID: "a2",
            firstMessages: PendingFirstMessageStore()
        )
        #expect(alreadyRead?.liveAnchorID == nil)
    }

    /// A settles while the reply streaming at B's send is still unread, so
    /// B moves below A's copy but keeps waiting on that reply. Wherever the
    /// reply lands, B sits after the later of the two.
    @Test func aRowKeepsItsLiveAnchorAfterAnEarlierCopySettles() throws {
        let a = sent("one", uuid: "s1", after: "a1")
        let b = sent("two", uuid: "s2", after: "a1", live: "a2")
        let settled = [user("u1", "go"), assistant("a1", "working"), user("s1", "one")]

        let remaining = try #require(OptimisticSentMessage.unsettled([a, b], in: settled).first)

        #expect(remaining.anchorID == "s1")
        #expect(remaining.liveAnchorID == "a2")
        let streaming = OptimisticChatReconciler.messages(transcript: settled, pending: nil, sent: [remaining])
        let live = ChatStreamHandoff.LiveMessage(id: "a2", text: "Done.")
        #expect(ChatStreamHandoff.merge(streaming, live: live).map(\.id) == ["u1", "a1", "s1", "a2", b.id])

        let below = settled + [assistant("a2", "Done.")]
        #expect(OptimisticChatReconciler.messages(transcript: below, pending: nil, sent: [remaining]).map(\.id)
            == ["u1", "a1", "s1", "a2", b.id])

        let above = [user("u1", "go"), assistant("a1", "working"), assistant("a2", "Done."), user("s1", "one"), assistant("a3", "more")]
        #expect(OptimisticSentMessage.unsettled([remaining], in: above) == [remaining])
        #expect(OptimisticChatReconciler.messages(transcript: above, pending: nil, sent: [remaining]).map(\.id)
            == ["u1", "a1", "a2", "s1", b.id, "a3"])
    }

    @Test func thePendingFirstMessageStaysAboveARowAnchoredOnTheLastRow() {
        let message = sent("second", after: "a1")
        let pending = OptimisticFirstMessage(text: "first")
        let transcript = [user("u1", "forked"), assistant("a1", "history")]

        let rendered = OptimisticChatReconciler.messages(transcript: transcript, pending: pending, sent: [message])

        #expect(rendered.map(\.id) == ["u1", "a1", OptimisticFirstMessage.messageID, message.id])
    }

    // MARK: - The send-to-top pin

    @Test func aSendIsFoundWhenTranscriptRowsLandAboveItInTheSameRebuild() {
        let earlier = sent("one", after: "a1", live: "a2")
        let later = sent("two", after: "a1", live: "a2")
        let previous = OptimisticChatReconciler.messages(transcript: [user("u1", "go"), assistant("a1", "x")], pending: nil, sent: [earlier])
        let current = OptimisticChatReconciler.messages(
            transcript: [user("u1", "go"), assistant("a1", "x"), assistant("a2", "y")], pending: nil, sent: [earlier, later]
        )
        #expect(current.map(\.id) == ["u1", "a1", "a2", earlier.id, later.id])
        #expect(!current.map(\.id).starts(with: previous.map(\.id)))

        let candidates = ChatSendPin.candidateIDs(previous: previous.map(\.id), current: current.map(\.id))

        #expect(candidates == ["a2", later.id])
    }

    @Test func theCopyReplacingASentRowIsNoNewSend() {
        let message = sent("next", uuid: "u2")
        #expect(ChatSendPin.candidateIDs(previous: ["u1", message.id], current: ["u1", "u2"]).isEmpty)
        let another = sent("again")
        #expect(ChatSendPin.candidateIDs(previous: ["u1", message.id], current: ["u1", "u2", another.id]) == [another.id])
    }

    @Test func aFirstBuildOrAReplacedTranscriptPinsNothing() {
        #expect(ChatSendPin.candidateIDs(previous: [], current: ["u1", "a1"]).isEmpty)
        #expect(ChatSendPin.candidateIDs(previous: ["u1", "a1"], current: ["v1", "b1", "v2"]).isEmpty)
        #expect(ChatSendPin.candidateIDs(previous: ["u1", "a1"], current: ["u1", "a1", "u2"]) == ["u2"])
    }

    // MARK: - The list

    private func piece(_ id: String, message: String, role: ChatMessage.Role) -> ChatPiece {
        ChatPiece(
            id: id, messageID: message, role: role,
            content: .markdown(.paragraph("text of \(id)"), index: 0),
            wash: .none
        )
    }

    private func rows(_ messages: [ChatMessage]) -> (String) -> ChatMessage? {
        let byID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        return { byID[$0] }
    }

    @Test func theTranscriptsCopyTakesOverTheOptimisticRowsPieces() {
        let optimistic = sent("next", uuid: "s1")
        let optimisticID = optimistic.id
        let previous = [piece("a/0", message: "a", role: .assistant), piece("\(optimisticID)/0", message: optimisticID, role: .user)]
        let current = [piece("a/0", message: "a", role: .assistant), piece("u1/0", message: "u1", role: .user), piece("b/0", message: "b", role: .assistant)]

        let handoffs = ChatListMotion.handoffs(previous: previous, current: current, rows: rows([optimistic.message, user("u1", "next")]))

        #expect(handoffs == ["u1/0": "\(optimisticID)/0"])
    }

    /// The copy's image has no counterpart in the optimistic row, which drew
    /// only text, so it grows in rather than starting at the text's height.
    @Test func aPieceTheOptimisticRowLackedArrivesOnItsOwn() {
        let optimistic = sent("look", uuid: "s1")
        let previous = [piece("\(optimistic.id)/0/0", message: optimistic.id, role: .user)]
        let current = [piece("u1/0/0", message: "u1", role: .user), piece("u1/1", message: "u1", role: .user)]
        let copy = ChatMessage(id: "u1", role: .user, blocks: [.markdown("look"), .image(image)], timestamp: nil)

        let handoffs = ChatListMotion.handoffs(previous: previous, current: current, rows: rows([optimistic.message, copy]))

        #expect(handoffs == ["u1/0/0": "\(optimistic.id)/0/0"])
    }

    /// The turn the sent row opened is keyed by the row's id, so its toggle
    /// row changes id with the copy and hands off rather than swapping.
    @Test func theTurnRowHandsOffWithTheRowThatOpenedIt() {
        let optimistic = sent("next", uuid: "s1")
        let oldToggle = ChatTurnCollapse.toggleID(optimistic.id)
        let previous = [piece("\(optimistic.id)/0/0", message: optimistic.id, role: .user), piece(oldToggle, message: oldToggle, role: .assistant)]
        let current = [piece("u1/0/0", message: "u1", role: .user), piece("u1/turn", message: "u1/turn", role: .assistant)]

        let handoffs = ChatListMotion.handoffs(previous: previous, current: current, rows: rows([optimistic.message, user("u1", "next", sentID: "s1")]))

        #expect(handoffs == ["u1/0/0": "\(optimistic.id)/0/0", "u1/turn": oldToggle])
    }

    /// The optimistic row is open and its copy is folded, so by position
    /// the copy's toggle would take over a paragraph.
    @Test func aFoldedMessagesToggleHandsOffToItsCopysToggle() {
        let optimistic = sent("next", uuid: "s1")
        let oldToggle = ChatPieceSplitter.userMessageToggleID(optimistic.id)
        let previous = (0..<3).map { piece("\(optimistic.id)/0/\($0)", message: optimistic.id, role: .user) }
            + [piece(oldToggle, message: optimistic.id, role: .user)]
        let current = [piece("u1/0/0", message: "u1", role: .user), piece("u1/toggle", message: "u1", role: .user)]

        let handoffs = ChatListMotion.handoffs(previous: previous, current: current, rows: rows([optimistic.message, user("u1", "next", sentID: "s1")]))

        #expect(handoffs == ["u1/0/0": "\(optimistic.id)/0/0", "u1/toggle": oldToggle])
    }

    /// So does the turn's summary, under its row.
    @Test func theTurnSummaryHandsOffWithItsRow() {
        let optimistic = sent("next", uuid: "s1")
        let oldSummary = ChatTurnSummaryPiece.id(optimistic.id)
        let previous = [piece("\(optimistic.id)/0/0", message: optimistic.id, role: .user), piece(oldSummary, message: oldSummary, role: .assistant)]
        let current = [piece("u1/0/0", message: "u1", role: .user), piece("u1/summary", message: "u1/summary", role: .assistant)]

        let handoffs = ChatListMotion.handoffs(previous: previous, current: current, rows: rows([optimistic.message, user("u1", "next", sentID: "s1")]))

        #expect(handoffs["u1/summary"] == oldSummary)
    }

    /// The turn's key changes with the row that opened it, so the reader's
    /// override moves to the copy's key, and an older row with the same
    /// text is never mistaken for the copy.
    @Test func anExpandedTurnStaysOpenWhenTheCopyReplacesItsRow() {
        let optimistic = sent("next")
        let expansion = ChatTurnExpansion()
        expansion.setExpanded(true, turn: optimistic.id)
        expansion.setExpanded(false, turn: "u0")
        let shown = [piece("u0/0", message: "u0", role: .user), piece("\(optimistic.id)/0", message: optimistic.id, role: .user)]
        let work = ChatMessage(id: "a1", role: .assistant, blocks: [.thinking("hm"), .markdown("y")], timestamp: nil)
        let messages = [user("u0", "next"), assistant("a0", "x"), user("u1", "next"), work]

        #expect(expansion.handOver(departing: [optimistic.message], shown: shown, to: messages) == [optimistic.id: "u1"])
        #expect(expansion.overrides == ["u0": false, "u1": true])
        let plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init(overrides: expansion.overrides))
        #expect(plan.newest.live?.turnKey == "u1")
        #expect(plan.newest.liveGroup == nil)
    }

    /// The turn moves even without an override, so its clock keeps the
    /// row's send time.
    @Test func aTurnWithoutAnOverrideStillMovesItsSendTime() throws {
        let optimistic = sent("next", uuid: "s1")
        let expansion = ChatTurnExpansion()
        let shown = [piece("\(optimistic.id)/0", message: optimistic.id, role: .user)]
        let copy = user("u1", "next", sentID: "s1")
        #expect(expansion.handOver(departing: [optimistic.message], shown: shown, to: [copy]) == [optimistic.id: "u1"])
        #expect(expansion.overrides.isEmpty)
        let sentAt = try #require(optimistic.message.timestamp)
        #expect(expansion.sentAt == ["u1": sentAt])
    }

    @Test func aRowStillShowingMovesNothing() {
        let optimistic = sent("next", uuid: "s1")
        let expansion = ChatTurnExpansion()
        let shown = [piece("\(optimistic.id)/0", message: optimistic.id, role: .user)]
        expansion.setExpanded(true, turn: optimistic.id)
        #expect(expansion.handOver(departing: [optimistic.message], shown: shown, to: [optimistic.message]).isEmpty)
        #expect(expansion.overrides == [optimistic.id: true])
    }

    @Test func noOptimisticRowLeavingMeansNoHandoff() {
        let previous = [piece("a/0", message: "a", role: .assistant)]
        let current = previous + [piece("u1/0", message: "u1", role: .user)]
        #expect(ChatListMotion.handoffs(previous: previous, current: current, rows: rows([user("u1", "hi")])).isEmpty)
    }

    /// The live turn's newest group takes the working indicator's place
    /// rather than growing in beside it as it fades.
    @Test func theWorkingIndicatorHandsOffToTheLiveGroup() {
        func row(expanded: Bool, live: Bool = true) -> ChatPiece {
            let group = ChatTurnCollapse.Group(
                id: "a1/1/group", turnKey: "u1", isExpanded: expanded,
                first: .init(messageID: "a1", block: 1), last: .init(messageID: "a1", block: 1), activity: live ? .working : nil
            )
            return ChatPiece(id: group.id, messageID: "a1", role: .assistant, content: .turnGroup(group), wash: .none)
        }
        let user = piece("u1/0", message: "u1", role: .user)
        let indicator = ChatPiece(id: ChatPieceSplitter.workingID, messageID: ChatPieceSplitter.workingID, role: .assistant, content: .working, wash: .none)
        let previous = [user, indicator]

        #expect(ChatListMotion.handoffs(previous: previous, current: [user, row(expanded: false)], rows: rows([])) == ["a1/1/group": indicator.id])
        #expect(ChatListMotion.handoffs(previous: previous, current: [user, row(expanded: true), indicator], rows: rows([])).isEmpty)
        #expect(ChatListMotion.handoffs(previous: previous, current: [user, row(expanded: false, live: false)], rows: rows([])).isEmpty)
    }

    /// When text settles the live group and the indicator returns below
    /// it in one build, the indicator waits out the group's label wipe so
    /// two working captions never show at once.
    @Test func theReturningIndicatorWaitsForTheSettlingGroup() {
        func group(live: Bool) -> ChatPiece {
            let group = ChatTurnCollapse.Group(
                id: "a1/1/group", turnKey: "u1", isExpanded: false,
                first: .init(messageID: "a1", block: 1), last: .init(messageID: "a1", block: 1), activity: live ? .working : nil
            )
            return ChatPiece(id: group.id, messageID: "a1", role: .assistant, content: .turnGroup(group), wash: .none)
        }
        let indicator = ChatPiece(id: ChatPieceSplitter.workingID, messageID: ChatPieceSplitter.workingID, role: .assistant, content: .working, wash: .none)
        let text = piece("a2/0", message: "a2", role: .assistant)
        let current = [group(live: false), text, indicator]

        #expect(ChatListMotion.delayedArrivals(previous: [group(live: true)], current: current, arrivals: [text.id, indicator.id])
            == [indicator.id])
        #expect(ChatListMotion.delayedArrivals(previous: [group(live: false)], current: current, arrivals: [text.id, indicator.id]).isEmpty)
        #expect(ChatListMotion.delayedArrivals(previous: [group(live: true)], current: current, arrivals: [text.id]).isEmpty)
    }

    /// The indicator's id returns every turn, so its pair lives only for
    /// the build it departs in.
    @Test func theWorkingIndicatorsHandoffIsNeverCarried() {
        let carried = ["u1/turn": ChatPieceSplitter.workingID, "u2/0": "optimistic/0"]
        let current = ["u1/0", "u1/turn", "u2/0", ChatPieceSplitter.workingID]

        #expect(ChatListMotion.handoffs([:], carrying: carried, current: current) == ["u2/0": "optimistic/0"])
    }

    /// A task notification landing in the same build as the copy grows in
    /// on its own, whichever comes first.
    @Test func aHandoffPairsBySentUUIDAndNeverWithALineTheUserDidNotSend() {
        let byUUID = sent("also this", uuid: "s1")
        let byText = sent("and this")
        let note = ChatMessage(id: "note", role: .user, blocks: [.injected(.taskNotification, text: "<task-notification/>")], timestamp: nil)
        let previous = [byUUID, byText].map { piece("\($0.id)/0/0", message: $0.id, role: .user) }
        let current = [
            piece("note/0", message: "note", role: .user),
            piece("t2/0/0", message: "t2", role: .user),
            piece("att/0/0", message: "att", role: .user)
        ]
        let lookup = rows([byUUID.message, byText.message, note, user("att", "also this", sentID: "s1"), user("t2", "and this")])

        #expect(byUUID.message.sentID == "s1")
        #expect(ChatListMotion.handoffs(previous: previous, current: current, rows: lookup) == [
            "att/0/0": "\(byUUID.id)/0/0",
            "t2/0/0": "\(byText.id)/0/0"
        ])
        #expect(ChatListMotion.handoffs(previous: [previous[1]], current: [current[0]], rows: lookup).isEmpty)
    }

    @Test func anOptimisticRowRegistersOnceOnItsFirstPiece() {
        let id = OptimisticRow.idPrefix + "sent.x"
        #expect(OptimisticRow.isFirstPiece(piece("\(id)/0/0", message: id, role: .user)))
        #expect(OptimisticRow.isFirstPiece(piece("\(id)/0", message: id, role: .user)))
        #expect(!OptimisticRow.isFirstPiece(piece("\(id)/0/1", message: id, role: .user)))
        #expect(!OptimisticRow.isFirstPiece(piece("\(id)/1", message: id, role: .user)))
        #expect(!OptimisticRow.isFirstPiece(piece("u1/0/0", message: "u1", role: .user)))
        let notice = "\(OptimisticFirstMessage.messageID).failure"
        #expect(!OptimisticRow.isFirstPiece(piece("\(notice)/0", message: notice, role: .notice)))
    }

    /// The pin set on the optimistic row moves to the transcript's piece, so
    /// the slack under it, and the row's place on screen, stay put.
    @Test func theListKeepsThePinAndPlaceThroughTheSwap() throws {
        let controller = ChatListController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = controller.scrollView
        defer {
            controller.tearDown()
            window.close()
        }
        let optimisticID = OptimisticRow.idPrefix + "sent.x"
        let reply = piece("a/0", message: "a", role: .assistant)
        let optimistic = ChatPiece(
            id: "\(optimisticID)/0", messageID: optimisticID, role: .user,
            content: .markdown(.paragraph("next question"), index: 0), wash: .none
        )
        let real = ChatPiece(
            id: "u1/0", messageID: "u1", role: .user,
            content: .markdown(.paragraph("next question"), index: 0), wash: .none
        )
        controller.update(ChatListInputs(pieces: [reply]))
        layOut(controller)
        controller.update(ChatListInputs(pieces: [reply, optimistic], arrivals: [optimistic.id]))
        controller.pin(pieceID: optimistic.id)
        layOut(controller)
        controller.finishAnimations()
        layOut(controller)
        let frame = try #require(controller.hostFrame(of: optimistic.id))
        let slack = controller.slack
        try #require(slack > 0)

        controller.update(ChatListInputs(pieces: [reply, real], arrivals: [optimistic.id], handoffs: [real.id: optimistic.id]))
        layOut(controller)

        #expect(controller.pinnedID == real.id)
        #expect(controller.slack == slack)
        #expect(controller.hostFrame(of: real.id) == frame)
        #expect(controller.heightEase(of: real.id) == nil)
    }

    /// Two rebuilds before the list updates: the second finds nothing
    /// departing, so the first one's pair has to carry over for the pin to
    /// move.
    @Test func aSecondRebuildBeforeTheListUpdatesKeepsTheHandoff() throws {
        let controller = ChatListController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = controller.scrollView
        defer {
            controller.tearDown()
            window.close()
        }
        let message = sent("next question", uuid: "u1")
        let reply = piece("a/0", message: "a", role: .assistant)
        let optimistic = ChatPiece(
            id: "\(message.id)/0", messageID: message.id, role: .user,
            content: .markdown(.paragraph("next question"), index: 0), wash: .none
        )
        let real = ChatPiece(
            id: "u1/0", messageID: "u1", role: .user,
            content: .markdown(.paragraph("next question"), index: 0), wash: .none
        )
        let next = piece("a2/0", message: "a2", role: .assistant)
        controller.update(ChatListInputs(pieces: [reply]))
        layOut(controller)
        controller.update(ChatListInputs(pieces: [reply, optimistic], arrivals: [optimistic.id]))
        controller.pin(pieceID: optimistic.id)
        layOut(controller)
        controller.finishAnimations()
        layOut(controller)
        let frame = try #require(controller.hostFrame(of: optimistic.id))

        let lookup = rows([message.message, user("u1", "next question", sentID: "u1")])
        let first = ChatListMotion.handoffs(previous: [reply, optimistic], current: [reply, real], rows: lookup)
        let secondBuild = [reply, real, next]
        let second = ChatListMotion.handoffs(previous: [reply, real], current: secondBuild, rows: lookup)
        #expect(second.isEmpty)
        let carried = ChatListMotion.handoffs(second, carrying: first, current: secondBuild.map(\.id))
        #expect(carried == [real.id: optimistic.id])
        #expect(ChatListMotion.handoffs([:], carrying: carried, current: [reply.id]).isEmpty)

        controller.update(ChatListInputs(pieces: secondBuild, arrivals: [next.id], handoffs: carried))
        layOut(controller)

        #expect(controller.pinnedID == real.id)
        #expect(controller.hostFrame(of: real.id) == frame)
    }

    private func layOut(_ controller: ChatListController) {
        for _ in 0..<2 {
            controller.documentView.needsLayout = true
            controller.documentView.layoutSubtreeIfNeeded()
        }
    }
}

/// When a session records a sent message: as the line leaves for the CLI,
/// never while it waits in the queue, and never for a line the CLI did not
/// take.
@MainActor
struct HeadlessSentMessageTests {
    private static let mainAssistant = #"{"type":"assistant","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"text","text":"working"}]}}"#
    private static let requesting = #"{"type":"system","subtype":"status","status":"requesting"}"#
    private static let result = #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#

    private func makeSession(recordsLines: Bool = true, delivery: QueuedMessageDelivery = .endOfTurn) -> (HeadlessSession, Lines) {
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine)
        session.queuedMessageDelivery = { delivery }
        engine.register(tabID: session.tabID, taskID: session.taskID)
        let lines = Lines()
        if recordsLines { session.debugLineSink = { lines.all.append($0) } }
        return (session, lines)
    }

    private final class Lines {
        var all: [String] = []
    }

    private func handle(_ line: String, in session: HeadlessSession) throws {
        session.handle(try #require(StreamJSONDecoder.decode(line: line)))
    }

    private func uuid(of line: String?) throws -> String {
        let root = try JSONDecoder().decode(JSONValue.self, from: Data(try #require(line).utf8))
        return try #require(root["uuid"]?.stringValue)
    }

    private static let started = #"{"type":"system","subtype":"init","session_id":"s1","cwd":"/tmp","tools":[],"model":"m","permissionMode":"default"}"#
    private static let missingSession = #"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: 1111"]}"#

    @Test func aResumeWithNoTranscriptKeepsWhatWasSentPastItsExit() throws {
        let (session, _) = makeSession()
        session.submit(blocks: [.text("hello")])

        try handle(Self.missingSession, in: session)
        session.debugExit(status: 1, errorLine: nil)

        #expect(session.sentMessages.isEmpty)
        #expect(session.unansweredMessages == [[.text("hello")]])
    }

    @Test func whatWasSentOutlivesTheGraceThatRetiresItsRow() async throws {
        let (session, _) = makeSession()
        session.sentSettleGrace = .zero
        session.submit(blocks: [.text("hello")])

        try handle(Self.missingSession, in: session)
        await session.sentRetirement?.value

        #expect(session.sentMessages.isEmpty)
        #expect(session.unansweredMessages == [[.text("hello")]])
    }

    @Test func aRelaunchThatFailsTooKeepsBothMessages() throws {
        let (first, _) = makeSession()
        first.submit(blocks: [.text("A")])
        try handle(Self.missingSession, in: first)
        first.debugExit(status: 1, errorLine: nil)

        let (second, _) = makeSession()
        second.inherit(from: first)
        second.submit(blocks: [.text("B")])
        try handle(Self.missingSession, in: second)
        second.debugExit(status: 1, errorLine: nil)

        #expect(second.unansweredMessages == [[.text("A")], [.text("B")]])
    }

    @Test func aTurnThatSucceedsAnswersWhatWasSent() throws {
        let (session, _) = makeSession()
        session.submit(blocks: [.text("hello")])

        try handle(Self.result, in: session)

        #expect(session.unansweredMessages.isEmpty)
    }

    @Test func aMidTurnMessageThatWentBackToTheQueueIsCountedOnce() throws {
        let (session, _) = makeSession(delivery: .afterToolCall)
        session.submit(blocks: [.text("A")])
        try handle(Self.started, in: session)
        session.submit(blocks: [.text("B")])
        #expect(session.unansweredMessages == [[.text("A")], [.text("B")]])

        try handle(Self.missingSession, in: session)
        session.debugExit(status: 1, errorLine: nil)
        session.sendNow(appending: [.text("C")])

        #expect(session.unansweredMessages == [[.text("A")]])
        #expect(session.queuedUserMessages == [[.text("B\n\nC")]])
    }

    @Test func anInterruptedTurnKeepsWhatWasSentIntoIt() throws {
        let (session, _) = makeSession(delivery: .afterToolCall)
        session.submit(blocks: [.text("A")])
        session.submit(blocks: [.text("B")])

        session.interrupt()
        try handle(Self.missingSession, in: session)

        #expect(session.unansweredMessages + session.queuedUserMessages == [[.text("A")], [.text("B")]])
    }

    @Test func aWithdrawnMessageIsNoLongerUnanswered() throws {
        let (session, lines) = makeSession(delivery: .afterToolCall)
        session.submit(blocks: [.text("A")])
        session.submit(blocks: [.text("B")])

        session.withdrawDeliveringMessage(id: try #require(session.deliveringMessages.first).id)
        let request = try JSONDecoder().decode(JSONValue.self, from: Data(try #require(lines.all.last).utf8))
        let id = try #require(request["request_id"]?.stringValue)
        try handle(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":{"cancelled":true}}}"#, in: session)

        #expect(session.unansweredMessages == [[.text("A")]])
    }

    @Test func aStartedTurnRecordsTheMessageUnderTheUUIDItWasSentWith() throws {
        let (session, lines) = makeSession()

        session.submit(blocks: [.text("hello")])

        let sent = try #require(session.sentMessages.first)
        #expect(session.sentMessages.count == 1)
        #expect(sent.text == "hello")
        #expect(sent.transcriptID == (try uuid(of: lines.all.last)))
        session.settleSentMessages(against: [ChatMessage(id: sent.transcriptID!, role: .user, blocks: [.markdown("hello")], timestamp: nil)])
        #expect(session.sentMessages.isEmpty)
    }

    @Test func aQueuedMessageIsAChipUntilItsTurnStarts() throws {
        let (session, _) = makeSession()
        try handle(Self.mainAssistant, in: session)

        session.submit(blocks: [.text("later")])
        #expect(session.queuedMessages == [[.text("later")]])
        #expect(session.sentMessages.isEmpty)

        try handle(Self.result, in: session)
        #expect(session.queuedMessages.isEmpty)
        #expect(session.sentMessages.map(\.text) == ["later"])
    }

    @Test func aSendTheProcessRefusesStaysQueuedAndRecordsNothing() {
        let (session, _) = makeSession(recordsLines: false)

        session.submit(blocks: [.text("hello")])

        #expect(session.queuedMessages == [[.text("hello")]])
        #expect(session.sentMessages.isEmpty)
    }

    /// A message sent into a running turn can still be withdrawn, so it
    /// keeps its delivering chip until the CLI's next request takes it in.
    @Test func aMidTurnMessageBecomesARowWhenTheRequestCarriesIt() throws {
        let (session, lines) = makeSession(delivery: .afterToolCall)
        try handle(Self.mainAssistant, in: session)

        session.submit(blocks: [.text("also this")])
        #expect(session.deliveringMessages.count == 1)
        #expect(session.sentMessages.isEmpty)

        try handle(Self.requesting, in: session)
        #expect(session.deliveringMessages.isEmpty)
        #expect(session.sentMessages.map(\.text) == ["also this"])
        #expect(session.sentMessages.first?.transcriptID == (try uuid(of: lines.all.last)))
    }

    /// Nothing can confirm delivery once the process is gone, and putting
    /// the message back in the queue could send it twice.
    @Test func anExitDropsUnsettledSentMessages() {
        let (session, _) = makeSession()
        session.submit(blocks: [.text("hello")])
        #expect(session.sentMessages.count == 1)

        session.debugAnswerInitialize()
        session.debugExit(status: 1, errorLine: nil)

        #expect(session.sentMessages.isEmpty)
        #expect(session.queuedMessages.isEmpty)
    }

    /// The transcript never showed "hello", so once the turn has ended and
    /// the transcript has had its chance, the row goes. "later" belongs to
    /// the turn that starts as this one ends.
    @Test func aMessageItsTurnNeverSettledRetiresAfterTheTurnEnds() async throws {
        let (session, _) = makeSession()
        session.sentSettleGrace = .zero
        session.submit(blocks: [.text("hello")])
        try handle(Self.mainAssistant, in: session)
        session.submit(blocks: [.text("later")])
        #expect(session.sentMessages.map(\.text) == ["hello"])

        try handle(Self.result, in: session)
        #expect(session.sentMessages.map(\.text) == ["hello", "later"])
        await session.sentRetirement?.value

        #expect(session.sentMessages.map(\.text) == ["later"])
    }

    /// The queued message starts its turn the moment the last one ends,
    /// before the transcript has read that turn's reply.
    @Test func aQueuedFollowUpWaitsOnTheReplyStillUnread() throws {
        let (session, _) = makeSession()
        try handle(#"{"type":"stream_event","event":{"type":"message_start","message":{"id":"reply"}}}"#, in: session)
        try handle(Self.mainAssistant, in: session)
        session.submit(blocks: [.text("later")])

        try handle(Self.result, in: session)

        #expect(session.sentMessages.map(\.text) == ["later"])
        #expect(session.sentMessages.first?.liveAnchorID == "reply")
    }

    @Test func aRestartedSessionInheritsNoSentMessages() {
        let (previous, _) = makeSession()
        previous.submit(blocks: [.text("hello")])
        #expect(previous.sentMessages.count == 1)
        let (resumed, _) = makeSession()

        resumed.inherit(from: previous)

        #expect(resumed.sentMessages.isEmpty)
    }

    @Test func anExitBeforeTheRequestPutsTheMessageBackInTheQueue() throws {
        let (session, _) = makeSession(delivery: .afterToolCall)
        try handle(Self.started, in: session)
        try handle(Self.mainAssistant, in: session)
        session.submit(blocks: [.text("also this")])

        session.debugExit(status: 1, errorLine: nil)

        #expect(session.queuedMessages == [[.text("also this")]])
        #expect(session.sentMessages.isEmpty)
    }
}
