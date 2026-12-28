import Foundation
import Testing
@testable import Plume

@MainActor
struct ChatPieceSplitterTests {
    private let dimensions = Dimensions(bodySize: 13)

    private func pieces(
        _ messages: [ChatMessage],
        status: TaskStatus = .awaitingReply,
        hidden: Set<String> = []
    ) -> [ChatPiece] {
        ChatPieceSplitter.pieces(
            for: messages,
            status: status,
            hiddenToolUseIDs: hidden,
            dimensions: dimensions
        )
    }

    private func message(
        _ id: String,
        _ role: ChatMessage.Role = .assistant,
        _ blocks: [ChatBlock],
        isLive: Bool = false
    ) -> ChatMessage {
        ChatMessage(id: id, role: role, blocks: blocks, timestamp: nil, isLive: isLive)
    }

    private func toolCall(_ id: String) -> ChatBlock {
        .toolCall(ToolCall(id: id, name: "Read", summary: ToolCallSummary(name: "Read", detail: "a file"), input: .json("{}")))
    }

    // MARK: - Identity

    @Test func everyBlockBecomesItsOwnPiece() {
        let result = pieces([message("m", .assistant, [
            .markdown("First paragraph.\n\nSecond paragraph."),
            toolCall("t1"),
            .thinking("hm")
        ])])
        #expect(result.map(\.id) == ["m/0/0", "m/0/1", "m/1", "m/2"])
        #expect(result.allSatisfy { $0.messageID == "m" })
    }

    /// A list takes one piece per item, so the two items below are the last
    /// two pieces rather than one segment holding both.
    @Test func aMarkdownBlockSplitsIntoOnePiecePerSubBlock() {
        let result = pieces([message("m", .assistant, [
            .markdown("# Title\n\nBody text.\n\n- one\n- two")
        ])])
        #expect(result.map(\.id) == ["m/0/0", "m/0/1", "m/0/2/0", "m/0/2/1"])
        guard case .markdown(.heading(1, "Title"), 0) = result[0].content else {
            Issue.record("expected a heading piece, got \(result[0].content)")
            return
        }
        let items = result.compactMap { piece -> [String]? in
            guard case .listSegment(let list) = piece.content else { return nil }
            return list.items.map(\.text)
        }
        #expect(items == [["one"], ["two"]])
    }

    /// The dock draws a stalled call instead, so it renders nothing here and
    /// does not space what follows it. The blocks around it keep their ids.
    @Test func aHiddenToolCallIsOmittedWithoutShiftingIds() {
        let blocks: [ChatBlock] = [toolCall("t1"), toolCall("t2"), .markdown("done")]
        let visible = pieces([message("m", .assistant, blocks)])
        #expect(visible.map(\.id) == ["m/0", "m/1", "m/2/0"])

        let hidden = pieces([message("m", .assistant, blocks)], hidden: ["t2"])
        #expect(hidden.map(\.id) == ["m/0", "m/2/0"])
        // The prose still follows a tool call, so it keeps the section gap; the
        // hidden call in between neither takes space nor closes one up.
        #expect(hidden[1].topInset == dimensions.toolSectionSpacing)
    }

    @Test func aToolResultLandingChangesOnlyItsOwnPiece() {
        let before = pieces([message("m", .assistant, [.markdown("Reading."), toolCall("t1")])])
        var call = ToolCall(id: "t1", name: "Read", summary: ToolCallSummary(name: "Read", detail: "a file"), input: .json("{}"))
        call.result = "contents"
        let after = pieces([message("m", .assistant, [.markdown("Reading."), .toolCall(call)])])

        #expect(before.map(\.id) == after.map(\.id))
        #expect(before[0] == after[0])
        #expect(before[1] != after[1])
    }

    @Test func appendingKeepsEveryEarlierPieceIntact() {
        let first = pieces([message("m", .assistant, [.markdown("One.")])])
        let second = pieces([message("m", .assistant, [.markdown("One."), toolCall("t1")])])

        #expect(first[0].segment == .single)
        #expect(second[0].segment == .first)
        #expect(second[1].segment == .last)
        #expect(first[0].id == second[0].id)
        #expect(first[0].topInset == second[0].topInset)
        #expect(first[0].content == second[0].content)
    }

    /// Ids must be unique across every kind of piece: a duplicate id in a
    /// `ForEach` was found to thrash SwiftUI's lazy layout into a hang, with
    /// nothing visibly wrong (`docs/chat-list.md`).
    ///
    /// What keeps them unique is the depth of the `/`-separated path, not the
    /// kind: one component past the message id for a whole block, two for a
    /// markdown block inside it, three for a segment of a split one. Every
    /// component is an `Int`, so a shorter path can never equal a longer one.
    @Test func everyPieceIDIsUniqueAcrossKinds() {
        let longList = (1...40).map { "- item \($0)" }.joined(separator: "\n")
        let result = pieces(
            [
                message("a", .assistant, [
                    .markdown("One.\n\nTwo.\n\nThree."),
                    .thinking("Considering."),
                    toolCall("t1"),
                    .image(ChatImage(mediaType: "image/png", base64: "abc")),
                    .markdown("Intro.\n\n" + longList)
                ]),
                message("b", .user, [
                    .injected(.slashCommand(name: "clear"), text: "/clear"),
                    .injected(.interrupted, text: "[Request interrupted by user]"),
                    .markdown("go")
                ]),
                message("b2", .user, [.injected(.skill(name: "clear"), text: "Base directory for this skill: /clear")]),
                message("c", .notice, [
                    .notice(ChatNotice(kind: .compaction, title: "Compacted", detail: nil))
                ]),
                message("d", .assistant, [.markdown("Nearly done.")], isLive: true)
            ],
            status: .working
        )
        let ids = result.map(\ChatPiece.id)
        #expect(Set(ids).count == ids.count)
        // The kinds this transcript is meant to cover, so a piece kind added
        // later without an id of its own fails here rather than silently
        // going untested.
        let kinds = Set(result.map(\ChatPiece.kindName))
        #expect(kinds.isSuperset(of: [
            "thinking", "toolCall", "injected", "slashCommandPrompt", "notice", "image", "working", "list"
        ]))
        #expect(kinds.contains { $0.hasPrefix("markdown.") })
    }

    // MARK: - Segments

    @Test func aMessageOfOnePieceIsWholeAndOneOfSeveralIsJoined() {
        #expect(pieces([message("m", .user, [.markdown("go")])]).map(\.segment) == [.single])
        #expect(pieces([message("m", .user, [.markdown("a\n\nb\n\nc")])]).map(\.segment)
            == [.first, .middle, .last])
    }

    /// A live message's own blocks join the working indicator's group the
    /// same way a settled message's do.
    @Test func theTurnInFlightJoinsTheLastMessagesGroup() {
        let result = pieces(
            [message("m", .assistant, [.markdown("Working on it."), .markdown("Nearly there.")], isLive: true)],
            status: .working
        )
        #expect(result.map(\.id) == ["m/0/0", "m/1/0", "working"])
        #expect(result.map(\.segment) == [.first, .middle, .last])
        #expect(result.allSatisfy { $0.messageID == "m" })
    }

    /// A turn that has not produced an assistant message yet stands alone,
    /// taking the gap the message it becomes will have.
    @Test func aLiveMessageAfterAUserMessageStandsOnItsOwn() {
        let result = pieces([
            message("m", .user, [.markdown("go")]),
            message(ChatStreamHandoff.unidentifiedLiveID, .assistant, [.markdown("On it.")], isLive: true)
        ])
        #expect(result.map(\.id) == ["m/0/0", "\(ChatStreamHandoff.unidentifiedLiveID)/0/0"])
        #expect(result[1].segment == .single)
        #expect(result[1].topInset == dimensions.messageSpacing)
    }

    @Test func onlyTheNewestAssistantMessageWearsTheAttentionWash() {
        let result = pieces(
            [
                message("a", .assistant, [.markdown("done")]),
                message("b", .user, [.markdown("go")]),
                message("c", .assistant, [.markdown("Should I proceed?")])
            ],
            status: .permissionNeeded
        )
        #expect(result.map(\.wash) == [.none, .bubble, .attention])
    }

    @Test func onlyTheCallAQuestionWaitsOnWearsTheAttentionWash() {
        let result = pieces(
            [message("c", .assistant, [.markdown("Two ways to go."), toolCall("q")])],
            status: .questionAsked
        )
        #expect(result.map(\.wash) == [.none, .attention])
    }

    /// Another agent's message is somebody speaking, so it takes a bubble —
    /// on the leading edge, titled, with its body split as markdown.
    @Test func anAgentMessageTakesItsOwnBubble() {
        let text = """
        Another Claude session sent a message:
        <cross-session-message from-name="plume-8b">
        First.

        Second.
        </cross-session-message>

        Boilerplate the reader never sees.
        """
        let result = pieces([message("m", .user, [.injected(.agentMessage(name: "plume-8b"), text: text)])])
        #expect(result.first?.content == .agentPeer(AgentPeerLink(
            direction: .from, peer: .unknown, name: "plume-8b", event: "Message"
        )))
        #expect(result.first?.wash == ChatPiece.Wash.none)
        let bubble = result.dropFirst()
        #expect(bubble.allSatisfy { $0.wash == .agentBubble })
        #expect(bubble.allSatisfy { $0.isAgentVoice })
        #expect(result.count == 3)
        #expect(Set(result.map(\.id)).count == result.count)
        #expect(bubble.first?.segment == .first)
        #expect(bubble.first?.topInset == 0)
        #expect(result.last?.segment == .last)
    }

    /// Twenty one-line paragraphs: well past the three lines a collapsed
    /// message shows, at any width.
    private let longAgentMessage = """
        <agent-message from="a1">
        \((1...20).map { "Line \($0)." }.joined(separator: "\n\n"))
        </agent-message>
        """

    private func agentPieces(_ text: String, expanded: Bool = false) -> [ChatPiece] {
        ChatPieceSplitter.pieces(
            for: [message("m", .user, [.injected(.agentMessage(name: "Explore: look", subagentID: "a1"), text: text)])],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedAgentMessages: expanded ? ["m/0"] : [],
            dimensions: dimensions
        )
    }

    @Test func aLongAgentMessageStartsCollapsedToItsLeadingPieces() {
        let result = agentPieces(longAgentMessage)
        #expect(result.map(\.id) == (0..<3).map { "m/0/\($0)" } + ["m/0/toggle", "m/0"])
        #expect(result.last?.content == .agentPeer(AgentPeerLink(
            direction: .from, peer: .subagent("a1"), name: "Explore: look", event: "Message"
        )))
        #expect(result[3].content == .agentMessageToggle(isExpanded: false))
        #expect(result.filter { $0.collapsedTail != nil }.map(\.id) == ["m/0/1", "m/0/2"])
        #expect(result[2].collapsedTail == ChatPiece.CollapsedTail(lineLimit: nil, part: .lower))
        #expect(result.dropLast().allSatisfy { $0.agentMessageKey == "m/0" })
        #expect(result.dropLast().allSatisfy { $0.wash == .agentBubble })
        #expect(result[3].segment == .last)
    }

    @Test func anExpandedAgentMessageShowsEveryPieceAndAHideRow() {
        let result = agentPieces(longAgentMessage, expanded: true)
        #expect(result.map(\.id) == (0..<20).map { "m/0/\($0)" } + ["m/0/toggle", "m/0"])
        #expect(result[20].content == .agentMessageToggle(isExpanded: true))
        #expect(result.allSatisfy { $0.collapsedTail == nil })
        #expect(result.dropLast().allSatisfy { $0.agentMessageKey == "m/0" })
    }

    /// The list reuses a row only while its id and place in the wash stay
    /// put, so the pieces both states show must match in everything but
    /// the fade.
    @Test func togglingKeepsTheSharedPiecesIntact() {
        let collapsed = agentPieces(longAgentMessage)
        let expanded = agentPieces(longAgentMessage, expanded: true)
        let shared = Set(collapsed.map(\.id)).intersection(expanded.map(\.id))
        #expect(shared == Set(collapsed.map(\.id)))
        let byID = Dictionary(uniqueKeysWithValues: expanded.map { ($0.id, $0) })
        for piece in collapsed where piece.agentMessageKey != nil {
            guard let other = byID[piece.id] else { continue }
            #expect(piece.segment == other.segment, "\(piece.id)")
            #expect(piece.topInset == other.topInset, "\(piece.id)")
            if case .markdown = piece.content { #expect(piece.content == other.content, "\(piece.id)") }
        }
    }

    /// One block too long to show whole is clipped rather than dropped, or a
    /// collapsed message would show nothing but its title.
    @Test func aLongFirstBlockIsClippedToTheLineLimit() {
        let paragraph = (1...40).map { "Line \($0) of one long paragraph." }.joined(separator: "\n")
        let result = agentPieces("<agent-message from=\"a1\">\n\(paragraph)\n\nAfter.\n</agent-message>")
        #expect(result.map(\.id) == ["m/0/0", "m/0/toggle", "m/0"])
        #expect(result[0].collapsedTail == ChatPiece.CollapsedTail(lineLimit: AgentMessageCollapse.lineLimit))
    }

    @Test func aCollapsedMessageDoesNotEndOnALoneHeading() {
        let body = "One.\nTwo.\n\n## Findings\n\n" + (1...6).map { "Line \($0) of the findings." }.joined(separator: "\n")
            + "\n\n" + (1...6).map { "More \($0)." }.joined(separator: "\n")
        let result = agentPieces("<agent-message from=\"a1\">\n\(body)\n</agent-message>")
        let tail = result.first { $0.collapsedTail != nil }
        #expect(tail?.id == "m/0/0")
    }

    /// A message short enough to read whole has nothing to collapse.
    @Test func aShortAgentMessageIsNotCollapsible() {
        let text = "<agent-message from=\"a1\">\nDone.\n</agent-message>"
        let result = agentPieces(text)
        #expect(result.count == 2)
        #expect(result.allSatisfy { $0.agentMessageKey == nil && $0.collapsedTail == nil })
        #expect(result.map(\.kindName) == ["markdown.paragraph", "agentPeer"])
    }

    // MARK: - Folding the user's own message

    private let image = ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")

    private func lines(_ count: Int) -> String {
        (1...count).map { "Line \($0)." }.joined(separator: "\n\n")
    }

    private func userPieces(_ blocks: [ChatBlock], role: ChatMessage.Role = .user, expanded: Bool = false) -> [ChatPiece] {
        ChatPieceSplitter.pieces(
            for: [ChatMessage(id: "u", role: role, blocks: blocks, timestamp: Date(timeIntervalSince1970: 100))],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedUserMessages: expanded ? ["u"] : [],
            dimensions: dimensions
        )
    }

    @Test func aLongUserMessageFoldsToItsFirstTenLines() {
        let result = userPieces([.markdown(lines(20))])
        #expect(result.map(\.id) == (0..<10).map { "u/0/\($0)" } + ["u/toggle"])
        #expect(result.last?.content == .userMessageToggle(isExpanded: false))
        #expect(result.filter { $0.collapsedTail != nil }.map(\.id) == ["u/0/8", "u/0/9"])
        #expect(result.allSatisfy { $0.wash == .bubble })
        #expect(result.last?.segment == .last)
    }

    /// A one-line last piece is too short to carry a fade of two lines, so
    /// the fade starts in the piece above it. The cut stays where it was.
    @Test func aOneLineTailCarriesTheFadeIntoThePieceAbove() {
        let result = userPieces([.markdown(lines(20))])
        #expect(result.map(\.id) == (0..<10).map { "u/0/\($0)" } + ["u/toggle"])
        #expect(result[8].collapsedTail == ChatPiece.CollapsedTail(part: .upper))
        #expect(result[9].collapsedTail == ChatPiece.CollapsedTail(part: .lower))
        #expect(result[..<8].allSatisfy { $0.collapsedTail == nil })
    }

    /// Three lines a paragraph: the fold shows three of them, and the last
    /// carries the whole fade itself.
    @Test func aTallTailCarriesTheFadeAlone() {
        let paragraphs = (1...6).map { "First \($0).\nSecond \($0).\nThird \($0)." }.joined(separator: "\n\n")
        let result = userPieces([.markdown(paragraphs)])
        #expect(result.map(\.id) == ["u/0/0", "u/0/1", "u/0/2", "u/toggle"])
        #expect(result.filter { $0.collapsedTail != nil }.map(\.id) == ["u/0/2"])
        #expect(result[2].collapsedTail == ChatPiece.CollapsedTail(lineLimit: nil))
    }

    @Test func theFadeSplitsOnlyBelowItsLineSpan() {
        typealias Tail = ChatPiece.CollapsedTail
        #expect(Tail.fade(upperLines: 1, lastLines: 1, lineLimit: nil) == [Tail(part: .upper), Tail(part: .lower)])
        #expect(Tail.fade(upperLines: 1, lastLines: Tail.fadeLines, lineLimit: nil) == [Tail()])
        #expect(Tail.fade(upperLines: nil, lastLines: 1, lineLimit: nil) == [Tail()])
        #expect(Tail.fade(upperLines: 1, lastLines: 4, lineLimit: 4) == [Tail(lineLimit: 4)])
        #expect(Tail.fade(upperLines: 1, lastLines: 0, lineLimit: nil) == [Tail()])
        #expect(Tail.fade(upperLines: 0, lastLines: 1, lineLimit: nil) == [Tail()])
    }

    /// Nine lines, a screenshot, then a five-line paragraph: the fold ends on
    /// the image, which stays while the text above it takes the fade.
    @Test func anImageEndingTheFoldLeavesTheFadeToTheText() {
        let paragraph = (1...5).map { "Line \($0)." }.joined(separator: "\n")
        let result = userPieces([.markdown(lines(9)), .image(image), .markdown(paragraph)])
        #expect(result.map(\.id) == (0..<9).map { "u/0/\($0)" } + ["u/1", "u/toggle"])
        #expect(result.filter { $0.collapsedTail != nil }.map(\.id) == ["u/0/7", "u/0/8"])
    }

    @Test func aFoldKeepsTheImagesBelowItsText() {
        let folded = userPieces([.markdown(lines(20)), .image(image), .image(image)])
        #expect(folded.map(\.id) == (0..<10).map { "u/0/\($0)" } + ["u/1", "u/toggle"])
        #expect(folded.filter { $0.collapsedTail != nil }.map(\.id) == ["u/0/8", "u/0/9"])
        #expect(folded.allSatisfy { $0.wash == .bubble })
        #expect(folded.map(\.segment) == [.first] + Array(repeating: .middle, count: 10) + [.last])

        let open = userPieces([.markdown(lines(20)), .image(image), .image(image)], expanded: true)
        #expect(open.map(\.id) == (0..<20).map { "u/0/\($0)" } + ["u/1", "u/toggle"])
    }

    @Test func aFoldKeepsImagesBetweenHiddenTextAndAboveIt() {
        let result = userPieces([.image(image), .markdown(lines(20)), .image(image), .markdown(lines(5))])
        #expect(result.map(\.id) == ["u/0"] + (0..<10).map { "u/1/\($0)" } + ["u/2", "u/toggle"])
        #expect(result.filter { $0.collapsedTail != nil }.map(\.id) == ["u/1/8", "u/1/9"])
    }

    /// A heading never ends a fold, but with only an image above it, it is
    /// the only text there is to show.
    @Test func aHeadingEndingTheFoldGoesUnlessItIsTheOnlyText() {
        let heading = "# " + String(repeating: "word ", count: 400)
        let alone = userPieces([.image(image), .markdown(heading)])
        #expect(alone.map(\.kindName) == ["imageGroup", "markdown.heading", "userMessageToggle"])
        #expect(alone[1].collapsedTail?.lineLimit == UserMessageCollapse.lineLimit)

        let last = userPieces([.markdown(lines(9)), .markdown("# Next"), .image(image), .markdown(lines(9))])
        #expect(last.map(\.id) == (0..<9).map { "u/0/\($0)" } + ["u/2", "u/toggle"])
        #expect(last.filter { $0.collapsedTail != nil }.map(\.id) == ["u/0/7", "u/0/8"])
    }

    /// An image above a one-line last piece takes none of the fade.
    @Test func anImageAboveAOneLineTailKeepsTheFadeOffIt() {
        let result = userPieces([.markdown(lines(9)), .image(image), .markdown(lines(5))])
        let tails = result.filter { $0.collapsedTail != nil }
        #expect(tails.map(\.kindName) == ["markdown.paragraph"])
        #expect(tails.first?.collapsedTail == ChatPiece.CollapsedTail())
    }

    @Test func anUnfoldedUserMessageShowsEveryPieceAndAHideRow() {
        let result = userPieces([.markdown(lines(20))], expanded: true)
        #expect(result.map(\.id) == (0..<20).map { "u/0/\($0)" } + ["u/toggle"])
        #expect(result.last?.content == .userMessageToggle(isExpanded: true))
        #expect(result.allSatisfy { $0.collapsedTail == nil })
    }

    /// The toggle row carries the footer in both states, and it copies every
    /// line, not just the ones a fold leaves showing.
    @Test func aFoldedUserMessageStillCopiesWhole() {
        let text = lines(20)
        for expanded in [false, true] {
            let result = userPieces([.markdown(text)], expanded: expanded)
            #expect(result.last?.messageCopySource == text)
            #expect(result.last?.timestamp == Date(timeIntervalSince1970: 100))
            #expect(result.dropLast().allSatisfy { $0.messageCopySource == nil && $0.timestamp == nil })
        }
    }

    /// 13 lines is one short of the ten shown plus the four a fold must hide.
    @Test func aShortUserMessageHasNoToggle() {
        for expanded in [false, true] {
            let result = userPieces([.markdown(lines(13))], expanded: expanded)
            #expect(result.count == 13)
            #expect(result.allSatisfy { $0.collapsedTail == nil })
            #expect(!result.contains { $0.kindName == "userMessageToggle" })
            #expect(result.last?.messageCopySource == lines(13))
        }
    }

    @Test func onlyTheUserBubbleFolds() {
        let assistant = userPieces([.markdown(lines(20))], role: .assistant)
        #expect(assistant.count == 20)
        #expect(!assistant.contains { $0.kindName == "userMessageToggle" || $0.collapsedTail != nil })

        let injected = userPieces([.injected(.skill(name: "review"), text: lines(40))])
        #expect(!injected.contains { $0.kindName == "userMessageToggle" })
    }

    /// Another agent's message folds behind its own toggle at three lines,
    /// so the user's fold leaves it alone, even with all twenty lines open.
    @Test func aUserMessageCarryingAnAgentMessageFoldsOnlyOnce() {
        let result = agentPieces(longAgentMessage, expanded: true)
        #expect(!result.contains { $0.kindName == "userMessageToggle" })
        #expect(result.map(\.id) == (0..<20).map { "m/0/\($0)" } + ["m/0/toggle", "m/0"])
    }

    @Test func userMessageCollapseCutsAtTheLineLimit() {
        #expect(!UserMessageCollapse.isCollapsible(lineCounts: [13]))
        #expect(UserMessageCollapse.isCollapsible(lineCounts: [10, 4]))
        #expect(UserMessageCollapse.cut(lineCounts: [4, 6, 5]) == (2, nil))
        #expect(UserMessageCollapse.cut(lineCounts: [4, 4, 5]) == (3, 2))
        // One line left over is too little to show, so the cut drops that piece.
        #expect(UserMessageCollapse.cut(lineCounts: [9, 5]) == (1, nil))
        #expect(UserMessageCollapse.cut(lineCounts: [30]) == (1, 10))
        #expect(UserMessageCollapse.estimatedLines("a\n\nb", width: 700) == 2)
        #expect(UserMessageCollapse.estimatedLines(String(repeating: "x", count: 250), width: 700) == 3)
    }

    /// Past three lines but not by enough to be worth a "Show more" row.
    @Test func anAgentMessageJustPastTheLimitStaysWhole() {
        let text = "<agent-message from=\"a1\">\n\((1...6).map { "Line \($0)." }.joined(separator: "\n\n"))\n</agent-message>"
        let result = agentPieces(text)
        #expect(result.count == 7)
        #expect(result.allSatisfy { $0.agentMessageKey == nil })
    }

    @Test func theCutFadesTheLastWholePieceOrClipsALongOne() {
        // Exactly fills the budget.
        #expect(AgentMessageCollapse.cut(lineCounts: [1, 2, 5]) == (2, nil))
        // Room for 2 more lines of an 8-line block: clipped to them.
        #expect(AgentMessageCollapse.cut(lineCounts: [1, 8, 5]) == (2, 2))
        // Room for only one line of the next block: it is dropped instead.
        #expect(AgentMessageCollapse.cut(lineCounts: [2, 8]) == (1, nil))
        // The first block alone overflows.
        #expect(AgentMessageCollapse.cut(lineCounts: [30, 2]) == (1, 3))
    }

    /// An injected line is not the user speaking, so it skips the bubble.
    @Test func anInjectedOnlyUserMessageSkipsTheBubble() {
        let result = pieces([message("m", .user, [.injected(.interrupted, text: "[Request interrupted by user]")])])
        #expect(result.map(\.wash) == [ChatPiece.Wash.none])
    }

    // MARK: - Slash commands

    private let slashCommand = ChatBlock.injected(
        .slashCommand(name: "/review", arguments: "DROID-344"),
        text: "<command-name>/review</command-name>\n<command-args>DROID-344</command-args>"
    )

    /// The user typed it, so it reads as their message: a bubble holding the
    /// line they typed, its name accented, with the footer a message gets.
    @Test func aSlashCommandIsTheUsersMessage() {
        let result = pieces([message("m", .user, [slashCommand])])

        #expect(result.count == 1)
        #expect(result[0].wash == .bubble)
        #expect(result[0].content == .markdown(.paragraph("/review DROID-344"), index: 0))
        #expect(result[0].accentedPrefix == "/review".count)
        #expect(result[0].messageCopySource == "/review DROID-344")
        #expect(result[0].selectableLength == "/review DROID-344".utf16.count)
    }

    @Test func aSlashCommandNameGainsItsSlash() {
        let result = pieces([message("m", .user, [.injected(.slashCommand(name: "clear"), text: "")])])
        #expect(result[0].content == .markdown(.paragraph("/clear"), index: 0))
    }

    /// Claude Code writes the prompt a command expands into as the next line,
    /// which sits behind a disclosure tight under the command.
    @Test func theLineAfterASlashCommandIsItsPrompt() {
        let skill = ChatBlock.injected(.skill(name: "review"), text: "Base directory for this skill: /x/review")
        let result = pieces([
            message("m", .user, [slashCommand]),
            message("p", .user, [skill])
        ])

        #expect(result[1].content == .slashCommandPrompt(.skill(name: "review"), text: "Base directory for this skill: /x/review"))
        #expect(result[1].wash == .none)
        #expect(result[1].topInset == dimensions.toolCallSpacing)
    }

    @Test func aSkillAfterAnythingElseKeepsItsMarker() {
        let skill = ChatBlock.injected(.skill(name: "review"), text: "Base directory for this skill: /x/review")
        let result = pieces([
            message("m", .user, [.markdown("hi")]),
            message("p", .user, [skill])
        ])

        #expect(result.last?.content == .injected(.skill(name: "review"), text: "Base directory for this skill: /x/review"))
    }

    /// The optimistic first message stands in for the transcript's line until
    /// it lands, so both have to draw the same row.
    @Test func anOptimisticSlashCommandDrawsLikeTheTranscriptsLine() {
        let optimistic = pieces([OptimisticFirstMessage(text: "/review   DROID-344").message])
        let landed = pieces([message("m", .user, [slashCommand])])
        let drawn = { (piece: ChatPiece) in [String(describing: piece.content), "\(piece.wash)", "\(piece.accentedPrefix)"] }

        #expect(optimistic.map(drawn) == landed.map(drawn))
    }

    @Test func aTypedPathIsNotASlashCommand() {
        #expect(InjectedContent.typedSlashCommand("/Users/me/file.txt is broken") == nil)
        #expect(InjectedContent.typedSlashCommand("/") == nil)
        #expect(InjectedContent.typedSlashCommand("/compact") == .slashCommand(name: "/compact"))
        #expect(
            InjectedContent.typedSlashCommand(" /review  DROID-344 \n")
                == .slashCommand(name: "/review", arguments: "DROID-344")
        )
    }

    // MARK: - Oversized blocks

    private func codeMessage(lines count: Int) -> ChatMessage {
        let code = (1...count).map { "let value\($0) = \($0)" }.joined(separator: "\n")
        return message("m", .assistant, [.markdown("```swift\n\(code)\n```")])
    }

    /// A code block is one artifact: it stays one piece however long it is,
    /// and the view scrolls it instead.
    @Test func aLongCodeBlockStaysOnePiece() {
        let result = pieces([codeMessage(lines: 400)])
        #expect(result.map(\.id) == ["m/0/0"])
        guard case .codeSegment(let segment) = result[0].content else {
            Issue.record("expected a code piece")
            return
        }
        #expect(segment.language == "swift")
        #expect(segment.code.components(separatedBy: "\n").count == 400)
    }

    @Test func aMermaidFenceIsOnePiece() {
        let body = (1...60).map { "  A --> B\($0)" }.joined(separator: "\n")
        let result = pieces([message("m", .assistant, [.markdown("```mermaid\ngraph TD\n\(body)\n```")])])
        #expect(result.count == 1)
        guard case .codeSegment(let segment) = result[0].content else {
            Issue.record("expected a code piece")
            return
        }
        #expect(segment.isMermaid)
    }

    @Test func aLongNumberedListSplitsAndKeepsCounting() {
        let items = (1...30).map { "\($0). Item number \($0)" }.joined(separator: "\n")
        let result = pieces([message("m", .assistant, [.markdown(items)])])
        #expect(result.count > 1)

        let segments: [ListSegment] = result.compactMap {
            if case .listSegment(let segment) = $0.content { return segment }
            return nil
        }
        #expect(segments.count == result.count)
        let listItems = segments.flatMap(\.items)
        #expect(listItems.count == 30)
        #expect(listItems.map(\.number) == Array(1...30))
        #expect(listItems.allSatisfy { $0.depth == 0 })
        #expect(result.dropFirst().allSatisfy { $0.topInset == dimensions.listItemSpacing })
        // Segments of equal length, so a list just over the ceiling does not
        // end on a segment of one item.
        let lengths = Set(segments.map(\.items.count))
        #expect(lengths.count <= 2)
        #expect((lengths.max() ?? 0) - (lengths.min() ?? 0) <= 1)
    }

    /// Every item carries its own depth and number, so a piece cut away from
    /// the items around it still indents and numbers itself correctly.
    @Test func aSplitNestedListKeepsEachItemsDepthAndNumber() {
        let source = """
        1. one
           - inner a
           - inner b
        2. two
           1. deep one
           2. deep two
        3. three
        """
        let result = pieces([message("m", .assistant, [.markdown(source)])])
        let segments: [ListSegment] = result.compactMap {
            if case .listSegment(let segment) = $0.content { return segment }
            return nil
        }
        #expect(segments.count == 7)
        #expect(segments.allSatisfy { $0.items.count == 1 })
        let listItems = segments.flatMap(\.items)
        #expect(listItems.map(\.depth) == [0, 1, 1, 0, 1, 1, 0])
        #expect(listItems.map(\.number) == [1, nil, nil, 2, 1, 2, 3])
    }

    /// Segments would size their columns independently and the join would show.
    @Test func aTableIsNeverSplit() {
        let rows = (1...60).map { "| row \($0) | value \($0) |" }.joined(separator: "\n")
        let result = pieces([message("m", .assistant, [.markdown("| a | b |\n| --- | --- |\n\(rows)")])])
        #expect(result.count == 1)
        guard case .markdown(.table, 0) = result[0].content else {
            Issue.record("expected a table piece, got \(result[0].content)")
            return
        }
    }

    /// A quote takes one piece per paragraph however short it is, and every
    /// piece after the first continues the bar so the split reads as one
    /// quote rather than several.
    @Test func aQuoteSplitsByParagraphAndKeepsItsBar() {
        let result = pieces([message("m", .assistant, [
            .markdown("> First thought.\n>\n> Second thought.\n>\n> Third thought.")
        ])])
        let quotes = result.compactMap { piece -> (String, Bool)? in
            guard case .markdown(.quote(let text, let continues), _) = piece.content else { return nil }
            return (text, continues)
        }
        #expect(quotes.map(\.0) == ["First thought.", "Second thought.", "Third thought."])
        #expect(quotes.map(\.1) == [false, true, true])
        // The gap rides inside the bar, so the list must not pay it again.
        #expect(result.dropFirst().allSatisfy { $0.topInset == 0 })
    }

    @Test func aOneParagraphQuoteStaysOnePiece() {
        let result = pieces([message("m", .assistant, [.markdown("> A brief aside.")])])
        #expect(result.count == 1)
        guard case .markdown(.quote(_, let continues), _) = result[0].content else {
            Issue.record("expected a quote piece, got \(result[0].kindName)")
            return
        }
        #expect(!continues)
    }

    /// Splitting must not drop or duplicate any of the source's paragraphs.
    @Test func aSplitProseRunKeepsEveryParagraph() {
        let source = (1...5).map { "Para \($0)." }.joined(separator: "\n\n")
        let parts = ChatPieceMetrics.proseParagraphs(source)
        #expect(parts == ["Para 1.", "Para 2.", "Para 3.", "Para 4.", "Para 5."])
    }

    // MARK: - Spacing

    @Test func theFirstPieceOfTheListPaysTheListsOwnInset() {
        let result = pieces([message("m", .assistant, [.markdown("hi")])])
        #expect(result[0].topInset == dimensions.verticalPadding)
    }

    @Test func messagesSpaceAsTheirRowsDidAndToolCallRunsStillCollapse() {
        let messages = [
            message("a", .user, [.markdown("go")]),
            message("b", .assistant, [toolCall("1")]),
            message("c", .assistant, [toolCall("2")]),
            message("d", .assistant, [.markdown("done")])
        ]
        let expected = ChatBlockSpacing.rowTopInsets(messages, dimensions: dimensions)
        #expect(pieces(messages).map(\.topInset) == expected)
    }

    @Test func blocksWithinAMessageSpaceByRole() {
        let user = pieces([message("m", .user, [.markdown("a"), .markdown("b")])])
        #expect(user[1].topInset == ChatBlockSpacing.bubbleBlockSpacing)

        let notice = pieces([message("m", .notice, [
            .notice(ChatNotice(kind: .info, title: "one", detail: nil)),
            .notice(ChatNotice(kind: .info, title: "two", detail: nil))
        ])])
        #expect(notice[1].topInset == ChatBlockSpacing.noticeBlockSpacing)

        let assistant = pieces([message("m", .assistant, [toolCall("1"), toolCall("2")])])
        #expect(assistant[1].topInset == dimensions.toolCallSpacing)
    }

    /// A notice message pays a little above its first block and below its
    /// last, which one row used to draw as its own vertical padding.
    @Test func aNoticeMessagePaysItsOwnPaddingAtTheEdges() {
        let result = pieces([message("m", .notice, [
            .notice(ChatNotice(kind: .info, title: "one", detail: nil)),
            .notice(ChatNotice(kind: .info, title: "two", detail: nil))
        ])])
        #expect(result[0].topInset
            == dimensions.verticalPadding + ChatBlockSpacing.noticeVerticalPadding)
        #expect(result[0].bottomInset == 0)
        #expect(result[1].bottomInset == ChatBlockSpacing.noticeVerticalPadding)
    }

    @Test func aNonInitialHeadingKeepsTheSpaceItOpensASectionWith() {
        let result = pieces([message("m", .assistant, [.markdown("Body.\n\n## Section\n\nMore.")])])
        #expect(result[1].topInset
            == dimensions.blockSpacing + dimensions.headingTopSpacing(level: 2))
        #expect(result[2].topInset == dimensions.blockSpacing)
    }

    /// Where the next step of the run will sit, under prose or a call, so
    /// the row that replaces it takes its place. Waiting on subagents sits
    /// well below prose, so it never reads as more of the reply.
    @Test func theWorkingIndicatorSitsWhereTheNextStepWill() {
        let following = pieces(
            [message("m", .assistant, [.markdown("hi")])],
            status: .working
        )
        #expect(following.last?.topInset == dimensions.toolSectionSpacing)
        let waiting = pieces([message("m", .assistant, [.markdown("hi")])], status: .waitingOnSubagents)
        #expect(waiting.last?.topInset == dimensions.workingIndicatorSpacing)
        #expect(dimensions.workingIndicatorSpacing > dimensions.toolSectionSpacing)

        let afterCall = pieces([message("m", .assistant, [toolCall("t1")])], status: .working)
        #expect(afterCall.map(\.id) == ["m/0", "working"])
        #expect(afterCall.last?.topInset == dimensions.toolCallSpacing)
        let waitingAfterCall = pieces([message("m", .assistant, [toolCall("t1")])], status: .waitingOnSubagents)
        #expect(waitingAfterCall.last?.topInset == dimensions.toolCallSpacing)

        let newMessage = pieces(
            [message("m", .assistant, [toolCall("t1")]), message("n", .assistant, [])],
            status: .working
        )
        #expect(newMessage.last?.topInset == dimensions.toolCallSpacing)

        let alone = pieces([message("m", .assistant, [])], status: .working)
        #expect(alone.map(\.id) == ["working"])
        #expect(alone[0].topInset == dimensions.verticalPadding)
    }

    /// A finished reply keeps its copy footer while only subagents work, and
    /// the indicator under it says the main agent is waiting rather than
    /// working.
    @Test func waitingOnSubagentsClosesAFinishedReply() {
        let result = pieces(
            [message("m", .assistant, [.markdown("Launched.")])],
            status: .waitingOnSubagents
        )
        #expect(result.map(\.id) == ["m/0/0", "working"])
        #expect(result.last?.content == .waitingOnSubagents)
        #expect(result.first?.messageCopySource == "Launched.")
    }

    /// An empty lazy item is exactly the near-zero height the ceiling exists
    /// to keep away from, and real transcripts carry thinking blocks with no
    /// text.
    @Test func aBlockThatDrawsNothingTakesNoItem() {
        let result = pieces([message("m", .assistant, [
            .thinking("   \n "),
            .markdown("done")
        ])])
        #expect(result.map(\.id) == ["m/1/0"])
        #expect(result[0].topInset == dimensions.verticalPadding)
    }

    /// A turn that has not produced an assistant message yet still shows it
    /// is working, as the reply's own stand-in rather than inside the user's
    /// bubble.
    @Test func theWorkingIndicatorNeverJoinsAUserMessage() {
        let result = pieces([message("m", .user, [.markdown("go")])], status: .working)
        #expect(result.map(\.id) == ["m/0/0", "working"])
        #expect(result.map(\.segment) == [.single, .single])
        #expect(result[1].wash == .none)
        #expect(result[1].topInset == dimensions.messageSpacing)
    }

    /// A live message already produced by the turn takes the working
    /// indicator into its own group, rather than the user's bubble above it.
    @Test func theWorkingIndicatorFollowsALiveMessageAfterAUserMessage() {
        let result = pieces(
            [
                message("m", .user, [.markdown("go")]),
                message(ChatStreamHandoff.unidentifiedLiveID, .assistant, [.markdown("On it.")], isLive: true)
            ],
            status: .working
        )
        #expect(result.map(\.id) == ["m/0/0", "\(ChatStreamHandoff.unidentifiedLiveID)/0/0", "working"])
        #expect(result.map(\.segment) == [.single, .first, .last])
        #expect(result[2].topInset == dimensions.toolSectionSpacing)
    }

    // MARK: - Reveal

    /// Every piece of an assistant message carries the next stretch of the
    /// reveal, in piece order.
    @Test func assistantPiecesGetCumulativeRevealOffsets() {
        let result = pieces([message("m", .assistant, [
            .markdown("First paragraph.\n\nSecond paragraph."),
            toolCall("t1")
        ])])
        var offset = 0
        for piece in result {
            #expect(piece.revealOffset == offset)
            #expect(piece.revealLength == ChatReveal.length(of: piece.content))
            offset += piece.revealLength
        }
        #expect(offset > 0)
    }

    /// The reveal only ever applies to the assistant's own prose.
    @Test func userPiecesCarryNoRevealLength() {
        let result = pieces([message("m", .user, [.markdown("Some prose here.")])])
        #expect(result.allSatisfy { $0.revealLength == 0 && $0.revealOffset == 0 })
    }

    @Test func userPiecesAreSelectable() {
        let result = pieces([message("m", .user, [.markdown("Some prose here.")])])
        #expect(result.allSatisfy { $0.selectableLength == ChatReveal.length(of: $0.content) })
        #expect(result.contains { $0.selectableLength > 0 })
    }

    @Test func piecesOfALiveMessageAreLive() {
        let result = pieces([message("m", .assistant, [.markdown("Still going"), toolCall("t1")], isLive: true)])
        #expect(!result.isEmpty)
        #expect(result.allSatisfy { $0.isLive })
    }

    @Test func piecesOfASettledMessageAreNotLive() {
        let result = pieces([message("m", .assistant, [.markdown("Done.")])])
        #expect(result.allSatisfy { !$0.isLive })
    }

    // MARK: - The cache

    @Test func theCacheParsesOnlyWhatChanged() {
        let cache = ChatPieceCache()
        let messages = [
            message("a", .assistant, [.markdown("One.")]),
            message("b", .assistant, [.markdown("Two.")])
        ]
        let first = cache.pieces(
            for: messages,
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            dimensions: dimensions
        )
        #expect(cache.parseCount == 2)

        let again = cache.pieces(
            for: messages,
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            dimensions: dimensions
        )
        #expect(cache.parseCount == 2)
        #expect(first == again)

        _ = cache.pieces(
            for: [messages[0], message("b", .assistant, [.markdown("Two, revised.")])],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            dimensions: dimensions
        )
        #expect(cache.parseCount == 3)
    }

    /// Keyed by markdown source and pruned to what the messages hold, so the
    /// cache never outgrows the transcript on screen.
    @Test func theCacheForgetsWhatTheTranscriptNoLongerHolds() {
        let cache = ChatPieceCache()
        func build(_ text: String) {
            _ = cache.pieces(
                for: [message("a", .assistant, [.markdown(text)])],
                status: .awaitingReply,
                hiddenToolUseIDs: [],
                dimensions: dimensions
            )
        }
        build("One.")
        build("Two.")
        build("One.")
        #expect(cache.parseCount == 3)
    }

    /// A transcript can repeat a message id. The repeat drawing the same
    /// markdown must keep that source cached for the next build.
    @Test func theCacheKeepsASourceARepeatedMessageIDShares() {
        let cache = ChatPieceCache()
        func build(_ messages: [ChatMessage]) {
            _ = cache.pieces(for: messages, status: .awaitingReply, hiddenToolUseIDs: [], dimensions: dimensions)
        }
        build([message("a", .assistant, [.markdown("Same.")]), message("a", .assistant, [.markdown("Same.")])])
        #expect(cache.parseCount == 1)
        build([message("b", .assistant, [.markdown("Same.")])])
        #expect(cache.parseCount == 1)
    }

    @Test func theCachesOutlineFollowsItsLastBuild() {
        let cache = ChatPieceCache()
        func build(_ messages: [ChatMessage]) -> [ChatPiece] {
            cache.pieces(for: messages, status: .awaitingReply, hiddenToolUseIDs: [], dimensions: dimensions)
        }
        let first = build([message("u", .user, [.markdown("Question?")]), message("a", .assistant, [.markdown("One.")])])
        #expect(cache.outline == ChatOutlineBuilder.outline(from: first))

        let second = build([
            message("u", .user, [.markdown("Question?")]),
            message("a", .assistant, [.markdown("One.")]),
            message("v", .user, [.markdown("Another?")])
        ])
        #expect(cache.outline == ChatOutlineBuilder.outline(from: second))
        #expect(cache.outline != ChatOutlineBuilder.outline(from: first))
    }

    @Test func aTabKeepsItsCacheUntilForgotten() {
        let tab = UUID()
        let cache = ChatPieceCache.forTab(tab)
        #expect(ChatPieceCache.forTab(tab) === cache)

        ChatPieceCache.forget(tabID: tab)
        #expect(ChatPieceCache.forTab(tab) !== cache)
        ChatPieceCache.forget(tabID: tab)
    }

    @Test func onlyTheMostRecentTabsKeepTheirCaches() {
        let tabs = (0..<9).map { _ in UUID() }
        let first = ChatPieceCache.forTab(tabs[0])
        let second = ChatPieceCache.forTab(tabs[1])
        for tab in tabs.dropFirst(2) { _ = ChatPieceCache.forTab(tab) }

        #expect(ChatPieceCache.forTab(tabs[1]) === second)
        #expect(ChatPieceCache.forTab(tabs[0]) !== first)
        for tab in tabs { ChatPieceCache.forget(tabID: tab) }
    }

    // MARK: - Copy source

    /// A block the splitter left whole copies the lines it was parsed from,
    /// not a re-rendering of them.
    @Test func aWholeBlockKeepsItsOwnSource() {
        let table = "| a | b |\n| --- | --- |\n| 1 | 2 |"
        let result = pieces([message("m", .assistant, [.markdown("Intro.\n\n" + table)])])
        #expect(result.count == 2)
        #expect(result[0].copySource == "Intro.")
        #expect(result[1].copySource == table)
        #expect(result[1].tableCopySource == table)
    }

    /// A split block has no lines of its own, so each segment is written back
    /// from its structure.
    @Test func aSplitListSegmentCopiesJustItsOwnItem() {
        let result = pieces([message("m", .assistant, [.markdown("1. one\n2. two")])])
        #expect(result.map(\.copySource) == ["1. one", "2. two"])
    }

    /// Only a table offers its own button. Prose is selectable and a code
    /// block carries `CodeBlockCopyButton` already.
    @Test func onlyATableOffersItsOwnCopyButton() {
        let result = pieces([message("m", .assistant, [
            .markdown("Text.\n\n```swift\nlet x = 1\n```")
        ])])
        #expect(result.allSatisfy { $0.tableCopySource == nil })
    }

    @Test func theFooterSitsOnTheLastMarkdownPieceAfterACall() {
        let result = pieces([message("m", .assistant, [
            .markdown("One."),
            toolCall("t1"),
            .markdown("Two.")
        ])])
        #expect(result.map(\.id) == ["m/0/0", "m/1", "m/2/0"])
        #expect(result[2].messageCopySource == "One.\n\nTwo.")
        #expect(result.dropLast().allSatisfy { $0.messageCopySource == nil })
        #expect(result[2].offersMessageCopy == true)
    }

    @Test func theFooterStaysOnTheMarkdownWhenACallFollowsIt() {
        let result = pieces([message("m", .assistant, [
            .markdown("One.\n\nTwo."),
            toolCall("t1")
        ])])
        #expect(result.map(\.id) == ["m/0/0", "m/0/1", "m/1"])
        #expect(result[1].messageCopySource == "One.\n\nTwo.")
        #expect(result[1].offersMessageCopy == true)
        #expect(result[0].messageCopySource == nil)
        #expect(result[2].messageCopySource == nil)
        #expect(result[2].timestamp == nil)
    }

    /// Each new block would move the footer to another piece mid-turn, so it
    /// waits for the turn to end.
    @Test func anInFlightReplyHasNoFooter() {
        let blocks: [ChatBlock] = [.markdown("One."), toolCall("t1")]
        let working = pieces([message("m", .assistant, blocks)], status: .working)
        #expect(working.allSatisfy { $0.messageCopySource == nil })

        let parked = pieces([message("m", .assistant, blocks)], status: .permissionNeeded)
        #expect(parked.allSatisfy { $0.messageCopySource == nil })
    }

    /// Only the reply is in flight; the prompt the user sent is finished.
    @Test func aSentPromptKeepsItsFooterWhileTheReplyWorks() {
        let result = pieces([message("m", .user, [.markdown("go")])], status: .working)
        #expect(result.first { $0.messageID == "m" }?.messageCopySource == "go")
    }

    /// The footer shows it beside the copy button, and only there.
    @Test func theLastPieceCarriesTheMessagesTimestamp() {
        let sent = Date(timeIntervalSince1970: 1_700_000_000)
        let result = pieces([ChatMessage(
            id: "m",
            role: .assistant,
            blocks: [.markdown("One."), .markdown("Two.")],
            timestamp: sent
        )])
        #expect(result.last?.timestamp == sent)
        #expect(result.dropLast().allSatisfy { $0.timestamp == nil })
    }

    /// A transcript line without a time still offers the copy button.
    @Test func aMessageWithoutATimestampStillOffersCopy() {
        let result = pieces([message("m", .assistant, [.markdown("One.")])])
        #expect(result.last?.timestamp == nil)
        #expect(result.last?.offersMessageCopy == true)
    }

    /// What the user said is as worth copying as what Claude answered.
    @Test func aUserMessageGetsTheFooterToo() {
        let result = pieces([message("m", .user, [.markdown("Fix the build")])])
        #expect(result.last?.messageCopySource == "Fix the build")
        #expect(result.last?.offersMessageCopy == true)
    }

    /// A message that says nothing in markdown has nothing to copy.
    @Test func aMessageWithoutMarkdownOffersNoMessageCopy() {
        let result = pieces([message("m", .assistant, [toolCall("t1")])])
        #expect(result.allSatisfy { $0.messageCopySource == nil })
    }

    /// The source is still growing, so the button would copy a fragment.
    @Test func aLiveMessageOffersNoMessageCopy() {
        let result = pieces([message("m", .assistant, [.markdown("Partial and more")], isLive: true)])
        #expect(result.allSatisfy { !$0.offersMessageCopy })
    }
}
