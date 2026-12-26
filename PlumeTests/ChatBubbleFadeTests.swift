import AppKit
import Testing
@testable import Plume

/// Rows that open or close inside a bubble still on screen fade their text
/// alone, so the bubble's fill stays solid; a bubble arriving whole fades
/// whole.
@MainActor
struct ChatBubbleFadeTests {
    private let dimensions = Dimensions(bodySize: 13)

    /// The pieces "Show more" brings open as one run led by the piece that
    /// carried the fade, so at most one row is partly open at a time and no
    /// line is drawn sliced while others below it are too. A clipped first
    /// paragraph grows out of its clip as the run's first row.
    @Test(arguments: [false, true]) func unfoldingOpensAsOneRunWithTheFillSolid(clipsFirstParagraph: Bool) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        let folded = userPieces(expanded: false, clipsFirstParagraph: clipsFirstParagraph)
        controller.update(ChatListInputs(pieces: folded))
        layOut(controller)
        let tail = try #require(folded.last { $0.collapsedTail != nil }).id
        let tailHeight = controller.displayHeight(of: tail)

        let open = userPieces(expanded: true, clipsFirstParagraph: clipsFirstParagraph)
        let added = open.map(\.id).filter { id in !folded.contains { $0.id == id } }
        try #require(!added.isEmpty)
        controller.update(ChatListInputs(pieces: open, arrivals: Set(added)))
        layOut(controller)
        let opening = [tail] + added
        #expect(opening.allSatisfy(controller.isInFoldRun))

        let ease = try #require(controller.heightEase(of: added[0]))
        var steps: [[CGFloat]] = []
        var sawTextFade = false
        for step in 0...20 {
            controller.runAnimationFrame(at: ease.start + ease.duration * Double(step) / 20)
            steps.append(opening.map { controller.displayHeight(of: $0) })
            #expect(open.allSatisfy { (controller.hostOpacity(of: $0.id) ?? 1) == 1 }, "step \(step)")
            sawTextFade = sawTextFade || added.contains { (controller.opacity(of: $0) ?? 1) < 1 }
        }
        #expect(sawTextFade)

        controller.finishAnimations()
        layOut(controller)
        let final = opening.map { controller.displayHeight(of: $0) }
        #expect(abs(steps[0][0] - tailHeight) < 1)
        if clipsFirstParagraph { #expect(final[0] > tailHeight + 20) }
        for (step, heights) in steps.enumerated() {
            #expect(zip(heights, final).count { $0 > 0.5 && $0 < $1 - 0.5 } <= 1, "step \(step)")
        }
        #expect(open.allSatisfy { (controller.hostOpacity(of: $0.id) ?? 1) == 1 && !controller.isInFoldRun($0.id) })
        #expect(added.allSatisfy { (controller.opacity(of: $0) ?? 1) == 1 })
    }

    @Test func unfoldingAtTheBottomKeepsTheReaderThere() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        let earlier = filler("e", 40)
        let folded = userPieces(expanded: false)
        controller.update(ChatListInputs(pieces: earlier + folded))
        layOut(controller)
        layOut(controller)
        let tail = try #require(folded.last { $0.collapsedTail != nil }).id
        let toggle = ChatPieceSplitter.userMessageToggleID("u")
        let clip = controller.scrollView.contentView
        func belowToggle() throws -> CGFloat { clip.bounds.maxY - (try #require(controller.layoutFrame(of: toggle))).maxY }
        let resting = try belowToggle()

        controller.hold(pieceID: tail, overridingFollow: false)
        let open = userPieces(expanded: true)
        controller.update(ChatListInputs(pieces: earlier + open, arrivals: Set(open.map(\.id)).subtracting(folded.map(\.id))))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: tail))
        for step in 0...20 {
            controller.runAnimationFrame(at: ease.start + ease.duration * Double(step) / 20)
            #expect(abs(try belowToggle() - resting) < 1, "step \(step)")
        }
    }

    @Test func unfoldingScrolledUpHoldsTheRowsAbove() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        let earlier = filler("e", 10)
        let after = filler("b", 60)
        let folded = userPieces(expanded: false)
        controller.update(ChatListInputs(pieces: earlier + folded + after))
        layOut(controller)
        let tail = try #require(folded.last { $0.collapsedTail != nil }).id
        controller.scroll(to: .itemOffset(tail, distance: -300), animated: false)
        layOut(controller)
        layOut(controller)
        let clip = controller.scrollView.contentView
        func top(_ id: String) throws -> CGFloat { (try #require(controller.layoutFrame(of: id))).minY - clip.bounds.minY }
        let tailTop = try top(tail)
        let firstAfter = after[0].id
        var lastBelow = try top(firstAfter)

        controller.hold(pieceID: tail, overridingFollow: false)
        let open = userPieces(expanded: true)
        controller.update(ChatListInputs(pieces: earlier + open + after, arrivals: Set(open.map(\.id)).subtracting(folded.map(\.id))))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: tail))
        for step in 0...20 {
            controller.runAnimationFrame(at: ease.start + ease.duration * Double(step) / 20)
            #expect(abs(try top(tail) - tailTop) < 1, "step \(step)")
            let below = try top(firstAfter)
            #expect(below >= lastBelow - 0.5, "step \(step)")
            lastBelow = below
        }
        controller.finishAnimations()
        layOut(controller)
        #expect(abs(try top(tail) - tailTop) < 1)
        #expect(try top(firstAfter) > tailTop + 300)
    }

    @Test func foldingFadesOnlyTheText() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        let open = userPieces(expanded: true)
        controller.update(ChatListInputs(pieces: open))
        layOut(controller)
        let folded = userPieces(expanded: false)
        let leaving = open.map(\.id).filter { id in !folded.contains { $0.id == id } && controller.realizedIDs.contains(id) }
        try #require(!leaving.isEmpty)

        controller.update(ChatListInputs(pieces: folded))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: leaving[0]))
        let fade = HomeSectionReveal.collapseFadeDuration
        controller.runAnimationFrame(at: ease.start + fade / 2)
        let opacity = try #require(controller.opacity(of: leaving[0]))
        #expect(opacity > 0 && opacity < 1)
        #expect(leaving.allSatisfy { controller.hostOpacity(of: $0) == 1 })
    }

    @Test func aBubbleArrivingWholeFadesWhole() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        let earlier = ChatPiece(id: "a/0", messageID: "a", role: .assistant, content: .markdown(.paragraph("Earlier."), index: 0), wash: .none)
        controller.update(ChatListInputs(pieces: [earlier]))
        layOut(controller)

        let message = userPieces(expanded: false)
        controller.update(ChatListInputs(pieces: [earlier] + message, arrivals: Set(message.map(\.id))))
        layOut(controller)
        let arriving = message.map(\.id).filter(controller.realizedIDs.contains)
        try #require(!arriving.isEmpty)
        #expect(arriving.allSatisfy { controller.hostOpacity(of: $0) == 0 })
    }

    /// Opening the message holds its text, so the list stops following.
    /// Closing it puts the reader back at the bottom, where new rows must
    /// show, even in a chat short enough to fit the window.
    @Test(arguments: AgentMessageCase.allCases, [false, true])
    func closingAnAgentMessageAtTheBottomFollowsAgain(message: AgentMessageCase, arrivesMidway: Bool) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        let earlier = filler("e", message == .inShortChat ? 3 : 40)
        let reply = filler("r", message == .inShortChat ? 2 : 16)
        let folded = agentPieces(expanded: false, oneParagraph: message == .oneParagraph)
        let open = agentPieces(expanded: true, oneParagraph: message == .oneParagraph)
        let tail = try #require(folded.last { $0.collapsedTail != nil }).id
        let toggle = ChatPieceSplitter.agentMessageToggleID("m/0")
        controller.update(ChatListInputs(pieces: earlier + folded + reply))
        settle(controller)
        #expect(controller.readingPosition == .bottom)
        func tailTop() throws -> CGFloat {
            (try #require(controller.layoutFrame(of: tail))).minY - controller.scrollView.contentView.bounds.minY
        }
        let restingTop = try tailTop()

        controller.hold(pieceID: tail, overridingFollow: true)
        controller.update(ChatListInputs(pieces: earlier + open + reply, arrivals: Set(open.map(\.id)).subtracting(folded.map(\.id))))
        settle(controller)
        guard case .anchor = controller.readingPosition else {
            Issue.record("Opening the message should hold its text")
            return
        }
        let toggleFrame = try #require(controller.layoutFrame(of: toggle))
        try #require(controller.scrollView.contentView.bounds.contains(toggleFrame))

        controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        controller.update(ChatListInputs(pieces: earlier + folded + reply))
        layOut(controller)
        if !arrivesMidway {
            settle(controller)
            #expect(controller.readingPosition == .bottom)
            #expect(abs(try tailTop() - restingTop) < 1)
        }
        controller.update(ChatListInputs(pieces: earlier + folded + reply + filler("n", 40)))
        settle(controller)
        #expect(controller.readingPosition == .bottom)
        #expect(abs(controller.documentView.frame.height - controller.scrollView.contentView.bounds.maxY) < 1)
    }

    /// Closing a message with more of the chat below it leaves the reader on
    /// its toggle row.
    @Test func closingAnAgentMessageHighInTheChatKeepsTheReader() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        let earlier = filler("e", 10)
        let after = filler("b", 60)
        let toggle = ChatPieceSplitter.agentMessageToggleID("m/0")
        controller.update(ChatListInputs(pieces: earlier + agentPieces(expanded: true) + after))
        layOut(controller)
        controller.scroll(to: .itemOffset(toggle, distance: -500), animated: false)
        settle(controller)

        controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        controller.update(ChatListInputs(pieces: earlier + agentPieces(expanded: false) + after))
        settle(controller)
        guard case let .anchor(id, distance) = controller.readingPosition else {
            Issue.record("The reader should not follow the bottom")
            return
        }
        #expect(id == toggle)
        #expect(abs(distance + 500) < 1)
    }

    /// An image the fold keeps splits the text it hides in two. Both parts
    /// open as fold runs around it, and the image is on screen throughout.
    @Test func unfoldingAroundAnImageOpensTheTextOnBothSides() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        func pieces(expanded: Bool) -> [ChatPiece] {
            let lines = (1...14).map { "Line \($0)." }.joined(separator: "\n\n")
            let image = ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")
            return ChatPieceSplitter.pieces(
                for: [ChatMessage(id: "u", role: .user, blocks: [.markdown(lines), .image(image), .markdown("After.")], timestamp: nil)],
                status: .awaitingReply,
                hiddenToolUseIDs: [],
                expandedUserMessages: expanded ? ["u"] : [],
                dimensions: dimensions
            )
        }
        let folded = pieces(expanded: false)
        let open = pieces(expanded: true)
        let image = try #require(folded.first { $0.kindName == "imageGroup" }).id
        let added = open.map(\.id).filter { id in !folded.contains { $0.id == id } }
        controller.update(ChatListInputs(pieces: folded))
        settle(controller)
        let imageHeight = controller.displayHeight(of: image)
        try #require(imageHeight > 0)

        controller.update(ChatListInputs(pieces: open, arrivals: Set(added)))
        layOut(controller)
        #expect(added.allSatisfy(controller.isInFoldRun))
        #expect(!controller.isInFoldRun(image))
        #expect(controller.displayHeight(of: image) == imageHeight)
        settle(controller)

        controller.update(ChatListInputs(pieces: folded))
        layOut(controller)
        #expect(controller.displayHeight(of: image) == imageHeight)
        #expect(controller.opacity(of: image) ?? 1 == 1)
        settle(controller)
        #expect(added.allSatisfy { !controller.realizedIDs.contains($0) })
    }

    /// Twice, since a finished fold can start a scroll.
    private func settle(_ controller: ChatListController) {
        for _ in 0..<2 {
            layOut(controller)
            controller.finishAnimations()
            layOut(controller)
        }
    }

    enum AgentMessageCase: CaseIterable { case paragraphs, oneParagraph, inShortChat }

    private func agentPieces(expanded: Bool, oneParagraph: Bool = false) -> [ChatPiece] {
        let lines = (1...20).map { "Line \($0)." }.joined(separator: oneParagraph ? " A sentence to wrap it. " : "\n\n")
        let text = "<agent-message from=\"a1\">\n\(lines)\n</agent-message>"
        return ChatPieceSplitter.pieces(
            for: [ChatMessage(
                id: "m", role: .user,
                blocks: [.injected(.agentMessage(name: "Explore: look", subagentID: "a1"), text: text)], timestamp: nil
            )],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedAgentMessages: expanded ? ["m/0"] : [],
            dimensions: dimensions
        )
    }

    private func userPieces(expanded: Bool, clipsFirstParagraph: Bool = false) -> [ChatPiece] {
        var paragraphs = (1...20).map { "Line \($0)." }
        if clipsFirstParagraph {
            paragraphs[0] = String(repeating: "A long opening paragraph that wraps. ", count: 60)
        }
        let text = paragraphs.joined(separator: "\n\n")
        return ChatPieceSplitter.pieces(
            for: [ChatMessage(id: "u", role: .user, blocks: [.markdown(text)], timestamp: nil)],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedUserMessages: expanded ? ["u"] : [],
            dimensions: dimensions
        )
    }

    private func filler(_ prefix: String, _ count: Int) -> [ChatPiece] {
        (0..<count).map {
            ChatPiece(
                id: "\(prefix)\($0)/0", messageID: "\(prefix)\($0)", role: .assistant,
                content: .markdown(.paragraph("A line long enough to wrap onto a second line in here."), index: 0), wash: .none
            )
        }
    }

    private func makeList() -> (ChatListController, NSWindow) {
        let controller = ChatListController()
        controller.foldSpeedOverride = 1
        controller.reducesMotionOverride = false
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 1200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = controller.scrollView
        return (controller, window)
    }

    private func layOut(_ controller: ChatListController) {
        for _ in 0..<2 {
            controller.documentView.needsLayout = true
            controller.documentView.layoutSubtreeIfNeeded()
        }
    }
}
