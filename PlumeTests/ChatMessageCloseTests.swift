import AppKit
import Testing
@testable import Plume

/// Closing another agent's message puts a reader who opened it at the bottom
/// back there, still following. A reader who scrolled away stays put.
@MainActor
struct ChatMessageCloseTests {
    private let toggle = ChatPieceSplitter.agentMessageToggleID("m/0")

    enum Motion: CaseIterable { case on, reduced, off }

    @Test(arguments: Motion.allCases, [false, true])
    func closingAtTheBottomFollowsAgain(motion: Motion, oneParagraph: Bool) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16)
        list.show(earlier + message(oneParagraph: oneParagraph) + reply)
        try list.open(earlier + message(open: true, oneParagraph: oneParagraph) + reply)

        list.controller.holdClosing(rowID: toggle)
        list.show(earlier + message(oneParagraph: oneParagraph) + reply)
        #expect(list.controller.readingPosition == .bottom)
        list.show(earlier + message(oneParagraph: oneParagraph) + reply + filler("n", 40))
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    @Test(arguments: Motion.allCases)
    func closingKeepsTheGapAFollowingReaderLeft(motion: Motion) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16)
        list.show(earlier + message() + reply)
        list.readerScroll(by: -20)
        #expect(list.controller.readingPosition == .bottom)
        try list.open(earlier + message(open: true) + reply)

        list.controller.holdClosing(rowID: toggle)
        list.show(earlier + message() + reply)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom - 20) < 1)
        list.show(earlier + message() + reply + filler("n", 40))
        #expect(abs(list.distanceFromBottom - 20) < 1)
    }

    @Test(arguments: Motion.allCases)
    func closingFollowsPastWhatArrivedWhileOpen(motion: Motion) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16), new = filler("n", 60)
        list.show(earlier + message() + reply)
        try list.open(earlier + message(open: true) + reply)
        let offset = list.offset
        list.show(earlier + message(open: true) + reply + new)
        #expect(abs(list.offset - offset) < 1)

        list.controller.holdClosing(rowID: toggle)
        list.show(earlier + message() + reply + new)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    @Test(arguments: Motion.allCases)
    func closingLeavesAReaderWhoScrolledAwayWhileItWasOpen(motion: Motion) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16), new = filler("n", 60)
        list.show(earlier + message() + reply)
        try list.open(earlier + message(open: true) + reply)
        list.show(earlier + message(open: true) + reply + new)
        list.readerScroll(by: 60)
        let top = try list.top(of: toggle)

        list.controller.holdClosing(rowID: toggle)
        list.show(earlier + message() + reply + new)
        #expect(list.controller.readingPosition != .bottom)
        #expect(abs(try list.top(of: toggle) - top) < 1)
    }

    /// The end is on screen once the message closes, so the reader follows
    /// even though they scrolled.
    @Test(arguments: Motion.allCases)
    func closingFollowsAReaderWhoScrolledIfTheEndComesOnScreen(motion: Motion) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16)
        list.show(earlier + message() + reply)
        try list.open(earlier + message(open: true) + reply)
        list.readerScroll(by: 60)
        #expect(list.controller.readingPosition != .bottom)

        list.controller.holdClosing(rowID: toggle)
        list.show(earlier + message() + reply)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// With motion off nothing draws another frame, so the pass that closes
    /// the message has to leave every row in place.
    @Test(arguments: [false, true])
    func closingWithoutMotionPlacesTheRowsInOnePass(oneParagraph: Bool) throws {
        let list = List(.off)
        defer { list.tearDown() }
        let earlier = filler("e", 40), after = filler("b", 80)
        list.show(earlier + message(open: true, oneParagraph: oneParagraph, lines: 120) + after)
        list.controller.scroll(to: .itemOffset(toggle, distance: -500), animated: false)
        list.settle()
        let top = try list.top(of: toggle)

        list.controller.holdClosing(rowID: toggle)
        list.controller.update(list.inputs(earlier + message(oneParagraph: oneParagraph, lines: 120) + after))
        list.controller.layoutPass()
        #expect(abs(try list.top(of: toggle) - top) < 1)
        #expect(abs(try list.hostTop(of: toggle) - top) < 1)
        let placed = list.offset
        let realized = list.controller.realizedIDs
        list.settle()
        #expect(abs(list.offset - placed) < 1)
        #expect(list.visibleIDs.isSubset(of: realized))
    }

    /// Rows measured in a wide pane and scrolled out of the realized window
    /// keep heights far too short for a narrow one.
    @Test(arguments: Motion.allCases)
    func closingInANarrowedPaneIgnoresHeightsFromTheWideOne(motion: Motion) throws {
        let list = List(motion, width: 700)
        defer { list.tearDown() }
        let line = "A line long enough to wrap many times over in a narrow pane, and only once or twice in a wide one, so it grows. "
        let earlier = filler("e", 60), reply = filler("s", 39, text: "Short.") + filler("r", 5, text: line + line)
        list.show(earlier + message(open: true, lines: 120) + reply)
        list.controller.scroll(to: .item("e0/0"), animated: false)
        list.settle()
        #expect(!list.controller.realizedIDs.contains("r0/0"))
        list.resize(width: 260)
        list.controller.scroll(to: .itemOffset(toggle, distance: -1100), animated: false)
        list.settle()
        try #require(!list.controller.realizedIDs.contains("r0/0"))
        let top = try list.top(of: toggle)

        list.controller.holdClosing(rowID: toggle)
        list.show(earlier + message(lines: 120) + reply)
        #expect(list.controller.readingPosition != .bottom)
        #expect(abs(try list.top(of: toggle) - top) < 1)
    }

    // MARK: - Fixtures

    private func message(open: Bool = false, oneParagraph: Bool = false, lines: Int = 20) -> [ChatPiece] {
        let body = (1...lines).map { "Line \($0)." }.joined(separator: oneParagraph ? " A sentence to wrap it. " : "\n\n")
        return ChatPieceSplitter.pieces(
            for: [ChatMessage(
                id: "m", role: .user,
                blocks: [.injected(
                    .agentMessage(name: "Explore: look", subagentID: "a1"),
                    text: "<agent-message from=\"a1\">\n\(body)\n</agent-message>"
                )],
                timestamp: nil
            )],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedAgentMessages: open ? ["m/0"] : [],
            dimensions: Dimensions(bodySize: 13)
        )
    }

    private func filler(_ prefix: String, _ count: Int, text: String = "A line long enough to wrap onto a second line in here.") -> [ChatPiece] {
        (0..<count).map {
            ChatPiece(
                id: "\(prefix)\($0)/0", messageID: "\(prefix)\($0)", role: .assistant,
                content: .markdown(.paragraph(text), index: 0), wash: .none
            )
        }
    }

    @MainActor
    private final class List {
        let controller = ChatListController()
        private let window: NSWindow
        private let motion: Motion
        private var pieces: [ChatPiece] = []
        private var clip: NSClipView { controller.scrollView.contentView }

        init(_ motion: Motion, width: CGFloat = 400) {
            self.motion = motion
            controller.foldSpeedOverride = 1
            controller.reducesMotionOverride = motion == .reduced
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: 1200), styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = controller.scrollView
        }

        func tearDown() {
            controller.tearDown()
            window.close()
        }

        func inputs(_ pieces: [ChatPiece]) -> ChatListInputs {
            let known = Set(self.pieces.map(\.id))
            defer { self.pieces = pieces }
            let arrivals = known.isEmpty ? [] : Set(pieces.map(\.id)).subtracting(known)
            return ChatListInputs(pieces: pieces, animate: motion != .off, arrivals: arrivals)
        }

        func show(_ pieces: [ChatPiece]) {
            controller.update(inputs(pieces))
            settle()
        }

        /// Opens the message the way its toggle row does.
        func open(_ opened: [ChatPiece]) throws {
            let tail = try #require(pieces.last { $0.collapsedTail != nil }).id
            controller.hold(pieceID: tail, overridingFollow: true)
            show(opened)
            try #require(controller.readingPosition != .bottom)
        }

        /// Twice, since a finished fold can start a scroll.
        func settle() {
            for _ in 0..<2 {
                layOut()
                controller.finishAnimations()
                layOut()
            }
        }

        private func layOut() {
            for _ in 0..<2 { controller.layoutPass() }
        }

        func resize(width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: 1200))
            controller.scrollView.layoutSubtreeIfNeeded()
            settle()
        }

        func readerScroll(by delta: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + delta))
            controller.scrollView.reflectScrolledClipView(clip)
            settle()
        }

        var offset: CGFloat { clip.bounds.minY }
        var distanceFromBottom: CGFloat { controller.documentView.frame.height - clip.bounds.maxY }
        var visibleIDs: Set<String> {
            Set(pieces.map(\.id).filter { controller.layoutFrame(of: $0).map { $0.maxY > clip.bounds.minY && $0.minY < clip.bounds.maxY } ?? false })
        }
        func top(of id: String) throws -> CGFloat { try #require(controller.layoutFrame(of: id)).minY - offset }
        func hostTop(of id: String) throws -> CGFloat {
            try #require(controller.hostFrame(of: id)).minY + ChatListItemState.overhang - offset
        }
    }
}
