import AppKit
import Testing
@testable import Plume

/// Closing another agent's message puts a reader who opened it at the bottom
/// back there, still following. A reader who scrolled away stays put.
/// Serialized so its long lists don't hold up the main actor for tests that
/// wait on a clock.
@Suite(.serialized)
@MainActor
struct ChatMessageCloseTests {
    private let toggle = ChatPieceSplitter.agentMessageToggleID("m/0")

    enum Motion: CaseIterable { case on, reduced, off }

    @Test(arguments: Motion.allCases, [false, true])
    func closingAtTheBottomFollowsAgain(motion: Motion, oneParagraph: Bool) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16) + filler("a", 40)
        list.show(earlier + message(oneParagraph: oneParagraph) + filler("r", 16))
        try list.open(earlier + message(open: true, oneParagraph: oneParagraph) + filler("r", 16))
        list.show(earlier + message(open: true, oneParagraph: oneParagraph) + reply)

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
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

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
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

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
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

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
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

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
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

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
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

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        list.show(earlier + message(lines: 120) + reply)
        #expect(list.controller.readingPosition != .bottom)
        #expect(abs(try list.top(of: toggle) - top) < 1)
    }

    /// The faded piece is far above the viewport, so the toggle row holds
    /// still in every frame, though the shorter list would end on screen.
    @Test(arguments: Motion.allCases, [false, true])
    func closingFromTheFootHoldsTheToggleRowForAReaderWhoScrolled(motion: Motion, oneParagraph: Bool) async throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 10)
        let open = earlier + message(open: true, oneParagraph: oneParagraph, lines: 90) + reply
        let closed = earlier + message(oneParagraph: oneParagraph, lines: 90) + reply
        list.show(closed)
        try list.open(open)
        list.controller.scroll(to: .bottom, animated: false)
        list.settle()
        list.readerScroll(by: -90)
        try #require(list.controller.readingPosition != .bottom)
        let tail = try #require(closed.last { $0.collapsedTail != nil }).id
        try #require(try list.top(of: tail) < -500)
        let top = try list.top(of: toggle)

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        var tops: [CGFloat] = []
        try await list.play(closed) { tops.append(try list.top(of: toggle)) }
        list.settle()
        tops.append(try list.top(of: toggle))
        #expect(tops.allSatisfy { abs($0 - top) < 1 })
        #expect(list.controller.readingPosition != .bottom)
    }

    /// Showing a group scrolled the faded piece away, not the reader, so the
    /// close follows again. It must not start with a jump.
    @Test(arguments: Motion.allCases, [false, true])
    func closingFollowsWithoutAJumpWhenTheListScrolledTheFadedPieceAway(motion: Motion, oneParagraph: Bool) async throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16), after = filler("n", 60)
        func pieces(a: Bool, g: Bool) -> [ChatPiece] {
            earlier + message(open: a, oneParagraph: oneParagraph, lines: oneParagraph ? 26 : 14) + group(open: g, steps: 20) + reply
        }
        list.show(pieces(a: false, g: false))
        try list.open(pieces(a: true, g: false))
        list.toggleGroup(isExpanding: true)
        list.show(pieces(a: true, g: true))
        list.show(pieces(a: true, g: true) + after)
        let closed = pieces(a: false, g: true) + after
        let tail = try #require(closed.last { $0.collapsedTail != nil }).id
        let top = try list.top(of: toggle)
        try #require(try list.top(of: tail) < -100)
        try #require(top > 0)

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        var tops: [CGFloat] = []
        try await list.play(closed) { tops.append(try list.top(of: toggle)) }
        switch motion {
        case .on: #expect(abs(tops[0] - top) < 1)
        // The rows above go at once, which must not take the toggle row off
        // screen with them.
        case .reduced: #expect(tops[0] >= 0)
        case .off: break
        }
        list.settle()
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    enum Interruption: CaseIterable { case openFirst, openSecond, group, userMessage }

    /// Something else opened or closed between opening the message and closing
    /// it, with no scroll by the reader.
    @Test(arguments: Motion.allCases, Interruption.allCases)
    func closingFollowsAfterAnotherFold(motion: Motion, interruption: Interruption) async throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16), after = filler("n", 60)
        func pieces(a: Bool, b: Bool = false, g: Bool = false, u: Bool = false) -> [ChatPiece] {
            let second: [ChatPiece] = switch interruption {
            case .openFirst, .openSecond: message("k", open: b, lines: 14)
            case .group: group(open: g)
            case .userMessage: userMessage(open: u)
            }
            return earlier + message(open: a, lines: 14) + second + reply
        }
        list.show(pieces(a: false))
        try list.open(pieces(a: true), message: "m")
        let last: [ChatPiece]
        switch interruption {
        case .openFirst, .openSecond:
            try list.open(pieces(a: true, b: true), message: "k")
            list.show(pieces(a: true, b: true) + after)
            // The second closes before the first has finished: once it has,
            // the reader is at the bottom and past both.
            let first = interruption == .openFirst ? "m" : "k", second = first == "m" ? "k" : "m"
            list.controller.toggle(rowID: ChatPieceSplitter.agentMessageToggleID("\(first)/0"), turnKey: nil, isExpanding: false)
            try await list.play(pieces(a: first != "m", b: first != "k") + after, frames: 0)
            #expect(list.controller.readingPosition == .bottom)
            list.controller.toggle(rowID: ChatPieceSplitter.agentMessageToggleID("\(second)/0"), turnKey: nil, isExpanding: false)
            last = pieces(a: false) + after
        case .group:
            list.toggleGroup(isExpanding: true)
            try list.requireOnScreen(List.groupID)
            list.show(pieces(a: true, g: true))
            list.show(pieces(a: true, g: true) + after)
            try list.requireOnScreen(toggle)
            list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
            last = pieces(a: false, g: true) + after
        case .userMessage:
            let tail = try #require(userMessage(open: false).last { $0.collapsedTail != nil }).id
            try list.requireOnScreen(tail)
            list.controller.hold(pieceID: tail, overridingFollow: false)
            list.show(pieces(a: true, u: true))
            list.show(pieces(a: true, u: true) + after)
            try list.requireOnScreen(toggle)
            list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
            last = pieces(a: false, u: true) + after
        }
        list.show(last)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// A second fold before the close has finished, with enough below that
    /// the end is never on screen.
    @Test(arguments: [Interruption.openFirst, .openSecond, .group])
    func aFoldDuringTheCloseKeepsTheMemory(interruption: Interruption) async throws {
        let list = List(.on)
        defer { list.tearDown() }
        let earlier = filler("e", 40), after = filler("n", 60)
        func pieces(a: Bool, b: Bool = false, g: Bool = false) -> [ChatPiece] {
            earlier + message(open: a, lines: 14) + message("k", open: b, lines: 14) + group(open: g) + filler("r", 16)
        }
        list.show(pieces(a: false))
        try list.open(pieces(a: true), message: "m")
        list.show(pieces(a: true) + after)
        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        let closing = Set(pieces(a: true).map(\.id)).subtracting(pieces(a: false).map(\.id))
        try await list.play(pieces(a: false) + after, frames: 0)
        try #require(!list.controller.realizedIDs.isDisjoint(with: closing))

        switch interruption {
        case .openFirst:
            try list.open(pieces(a: true) + after, message: "m")
            list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        case .openSecond:
            try list.open(pieces(a: false, b: true) + after, message: "k")
            list.controller.toggle(rowID: ChatPieceSplitter.agentMessageToggleID("k/0"), turnKey: nil, isExpanding: false)
        case .group, .userMessage:
            list.toggleGroup(isExpanding: true)
            list.show(pieces(a: false, g: true) + after)
            try list.open(pieces(a: true, g: true) + after, message: "m")
            list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        }
        list.show(pieces(a: false, g: interruption == .group) + after)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// Closing the message while the list is still scrolling to show a group.
    @Test func closingDuringTheScrollThatShowsAGroupFollows() async throws {
        let list = List(.on)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16), after = filler("n", 60)
        func pieces(a: Bool, g: Bool) -> [ChatPiece] {
            earlier + message(open: a, lines: 14) + group(open: g, steps: 20) + reply
        }
        list.show(pieces(a: false, g: false))
        try list.open(pieces(a: true, g: false))
        list.toggleGroup(isExpanding: true)
        try await list.play(pieces(a: true, g: true) + after, frames: 0)
        guard case .anchor(List.groupID, _) = list.controller.readingPosition else {
            Issue.record("not showing the group: \(list.controller.readingPosition)")
            return
        }
        try list.requireOnScreen(toggle)

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        list.show(pieces(a: false, g: true) + after)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// What a following reader opens at the end of the list, or in a user
    /// message, leaves them following. So does the same during a close.
    @Test(arguments: [Interruption.group, .userMessage])
    func openingWhatKeepsAFollowingReaderDuringACloseStillFollows(interruption: Interruption) async throws {
        let list = List(.on)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 12)
        func pieces(a: Bool, opened: Bool) -> [ChatPiece] {
            interruption == .group
                ? earlier + message(open: a, lines: 14) + reply + group(open: opened)
                : earlier + message(open: a, lines: 14) + userMessage(open: opened) + reply
        }
        list.show(pieces(a: false, opened: false))
        try list.open(pieces(a: true, opened: false))
        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        try await list.play(pieces(a: false, opened: false), frames: 0)

        if interruption == .group {
            // The end is back on screen only as the close finishes.
            let row = try #require(pieces(a: true, opened: false).first { $0.collapsedTail == nil && list.controller.isInFoldRun($0.id) }).id
            let ease = try #require(list.controller.heightEase(of: row))
            list.controller.runAnimationFrame(at: ease.start + ease.duration * 0.95)
            try #require(list.controller.isInFoldRun(row))
            try list.requireOnScreen(List.groupID)
            list.toggleGroup(isExpanding: true)
        } else {
            let tail = try #require(userMessage(open: false).last { $0.collapsedTail != nil }).id
            try list.requireOnScreen(tail)
            list.controller.hold(pieceID: tail, overridingFollow: false)
        }
        list.show(pieces(a: false, opened: true))
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// The group is what stopped the reader following: they had scrolled down
    /// to the bottom with the message open.
    @Test(arguments: Motion.allCases)
    func closingFollowsAfterAGroupStoppedAFollowingReader(motion: Motion) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 6), after = filler("n", 60)
        func pieces(a: Bool, g: Bool) -> [ChatPiece] {
            earlier + message(open: a, lines: 14) + group(open: g) + reply
        }
        list.show(pieces(a: true, g: false))
        try #require(list.controller.readingPosition == .bottom)
        list.toggleGroup(isExpanding: true)
        list.show(pieces(a: true, g: true))
        try #require(list.controller.readingPosition != .bottom)
        list.show(pieces(a: true, g: true) + after)
        try list.requireOnScreen(toggle)

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        list.show(pieces(a: false, g: true) + after)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// A scroll by the reader still clears the memory a second fold carried.
    @Test(arguments: Motion.allCases)
    func aScrollAfterASecondFoldClearsTheMemory(motion: Motion) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), after = filler("n", 60)
        func pieces(a: Bool, g: Bool) -> [ChatPiece] {
            earlier + message(open: a, lines: 14) + group(open: g) + filler("r", 16) + after
        }
        list.show(earlier + message(lines: 14) + group(open: false) + filler("r", 16))
        try list.open(earlier + message(open: true, lines: 14) + group(open: false) + filler("r", 16))
        list.show(pieces(a: true, g: false))
        list.toggleGroup(isExpanding: true)
        list.show(pieces(a: true, g: true))
        list.readerScroll(by: 30)
        try list.requireOnScreen(toggle)
        let top = try list.top(of: toggle)

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        list.show(pieces(a: false, g: true))
        #expect(list.controller.readingPosition != .bottom)
        #expect(abs(try list.top(of: toggle) - top) < 1)
    }

    /// A user message opens without stopping a following reader, so the hold
    /// comes from the agent message, or from a reader who scrolled.
    @Test(arguments: Motion.allCases)
    func closingAUserMessageFollowsAgain(motion: Motion) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16), after = filler("n", 60)
        func pieces(a: Bool, u: Bool) -> [ChatPiece] {
            earlier + message(open: a, lines: 14) + userMessage(open: u) + reply
        }
        list.show(pieces(a: false, u: false))
        try list.open(pieces(a: true, u: false))
        let tail = try #require(userMessage(open: false).last { $0.collapsedTail != nil }).id
        list.controller.hold(pieceID: tail, overridingFollow: false)
        list.show(pieces(a: true, u: true))
        list.show(pieces(a: true, u: true) + after)

        try list.requireOnScreen(ChatPieceSplitter.userMessageToggleID("u"))
        list.controller.toggle(rowID: ChatPieceSplitter.userMessageToggleID("u"), turnKey: nil, isExpanding: false)
        list.show(pieces(a: true, u: false) + after)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// The rows below were measured in a wide pane. Measured again in the
    /// narrow one they still end on screen, so the reader follows.
    @Test(arguments: Motion.allCases)
    func closingInANarrowedPaneFollowsWhenTheEndComesOnScreen(motion: Motion) async throws {
        let list = List(motion, width: 700)
        defer { list.tearDown() }
        let line = "A line long enough to wrap in a narrow pane but not in a wide one, so it grows. "
        let earlier = filler("e", 60), reply = filler("s", 20, text: "Short.") + filler("r", 4, text: line)
        list.show(earlier + message(open: true, lines: 32) + reply)
        list.controller.scroll(to: .item("e0/0"), animated: false)
        list.settle()
        list.resize(width: 260)
        list.controller.scroll(to: .itemOffset(toggle, distance: -1100), animated: false)
        list.settle()
        try #require(!list.controller.realizedIDs.contains("r3/0"))
        try #require(list.controller.readingPosition != .bottom)

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        // Decided as the close starts, or the wrong row holds still through it.
        try await list.play(earlier + message(lines: 32) + reply, frames: 0)
        #expect(list.controller.readingPosition == .bottom)
        list.show(earlier + message(lines: 32) + reply)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    enum Fold: CaseIterable { case message, group, turn }

    /// The end is nowhere near the screen, so only the memory of following
    /// brings the reader back.
    @Test(arguments: Motion.allCases, Fold.allCases)
    func closingAnyFoldFollowsPastWhatArrivedWhileOpen(motion: Motion, fold: Fold) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 16), after = filler("n", 60)
        func pieces(open: Bool) -> [ChatPiece] {
            let folded: [ChatPiece] = switch fold {
            case .message: message(open: open, lines: 14)
            case .group: group(open: open)
            case .turn: turn(open: open)
            }
            return earlier + folded + reply
        }
        list.show(pieces(open: false))
        switch fold {
        case .message: try list.open(pieces(open: true))
        case .group: list.toggleGroup(isExpanding: true)
        case .turn: list.controller.toggle(rowID: List.turnID, turnKey: "t", isExpanding: true)
        }
        list.show(pieces(open: true))
        list.show(pieces(open: true) + after)
        try #require(list.distanceFromBottom > 1200)

        switch fold {
        case .message: list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        case .group: list.toggleGroup(isExpanding: false)
        case .turn: list.controller.toggle(rowID: List.turnID, turnKey: "t", isExpanding: false)
        }
        list.show(pieces(open: false) + after)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// A reader who scrolled while the group was open stays where they are.
    @Test(arguments: Motion.allCases)
    func closingAGroupLeavesAReaderWhoScrolled(motion: Motion) throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), rest = filler("r", 16) + filler("n", 60)
        list.show(earlier + group(open: false) + filler("r", 16))
        list.toggleGroup(isExpanding: true)
        list.show(earlier + group(open: true) + rest)
        list.readerScroll(by: 60)
        let top = try list.top(of: List.groupID)

        list.toggleGroup(isExpanding: false)
        list.show(earlier + group(open: false) + rest)
        #expect(list.controller.readingPosition != .bottom)
        #expect(abs(try list.top(of: List.groupID) - top) < 1)
    }

    @Test func closingAGroupWhileTheMessageClosesStillFollows() async throws {
        let list = List(.on)
        defer { list.tearDown() }
        let earlier = filler("e", 40), after = filler("n", 60)
        func pieces(a: Bool, g: Bool) -> [ChatPiece] {
            earlier + message(open: a, lines: 14) + group(open: g) + filler("r", 16)
        }
        list.show(pieces(a: false, g: false))
        try list.open(pieces(a: true, g: false))
        list.toggleGroup(isExpanding: true)
        list.show(pieces(a: true, g: true))
        list.show(pieces(a: true, g: true) + after)
        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        try await list.play(pieces(a: false, g: true) + after, frames: 0)
        try list.requireOnScreen(List.groupID)

        list.toggleGroup(isExpanding: false)
        list.show(pieces(a: false, g: false) + after)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// The faded piece of a message this tall shrinks far above the viewport,
    /// where rows lose their hosts. Real frames, since `settle` ends every
    /// animation at once.
    @Test(arguments: [Motion.on, .reduced], [true, false])
    func closingATallPieceFollowsPastWhatArrivedWhileOpen(motion: Motion, isAgentMessage: Bool) async throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), after = filler("n", 60)
        let body = "```\n" + (1...150).map { "Line \($0)" }.joined(separator: "\n") + "\n```"
        func pieces(open: Bool, group isOpen: Bool) -> [ChatPiece] {
            earlier + (isAgentMessage ? message(open: open, body: body) : userMessage(open: open, body: body))
                + group(open: isOpen) + filler("r", 4)
        }
        let row = isAgentMessage ? toggle : ChatPieceSplitter.userMessageToggleID("u")
        list.show(pieces(open: true, group: false))
        list.toggleGroup(isExpanding: true)
        list.show(pieces(open: true, group: true))
        list.show(pieces(open: true, group: true) + after)
        try list.requireOnScreen(row)
        try #require(list.controller.readingPosition != .bottom)

        list.controller.toggle(rowID: row, turnKey: nil, isExpanding: false)
        try await list.play(pieces(open: false, group: true) + after, frames: 60, every: 16)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    /// Three tall images shrink to a row of thumbnails as the message closes,
    /// which takes far more height away than its text does.
    @Test(arguments: Motion.allCases)
    func closingAMessageWithImagesAtTheBottomStaysThere(motion: Motion) async throws {
        let list = List(motion)
        defer { list.tearDown() }
        let images = try Array(repeating: ChatImage.blank(CGSize(width: 1, height: 2)), count: 3)
        let earlier = filler("e", 40), reply = filler("r", 2)
        let row = ChatPieceSplitter.userMessageToggleID("u")
        list.show(earlier + userMessage(open: false, images: images) + reply)
        let folded = try #require(list.controller.displayHeight(of: "u/1"))
        list.show(earlier + userMessage(open: true, images: images) + reply)
        #expect(list.controller.readingPosition == .bottom)
        // Two more images at 320 points and two gaps of 8, plus what the
        // first one grows by.
        #expect(try #require(list.controller.displayHeight(of: "u/1")) - folded == 976 - 52)
        let top = try list.top(of: row)

        list.controller.toggle(rowID: row, turnKey: nil, isExpanding: false)
        var tops: [CGFloat] = []
        try await list.play(earlier + userMessage(open: false, images: images) + reply) { tops.append(try list.top(of: row)) }
        list.settle()
        tops.append(try list.top(of: row))
        #expect(tops.allSatisfy { abs($0 - top) < 1 }, "\(tops)")
        #expect(list.controller.readingPosition == .bottom)
        #expect(list.controller.displayHeight(of: "u/1") == folded)
    }

    @Test(arguments: [Motion.on, .reduced])
    func imagesMoveOnlyWithoutReduceMotion(motion: Motion) async throws {
        let list = List(motion)
        defer { list.tearDown() }
        let images = try Array(repeating: ChatImage.blank(CGSize(width: 1, height: 2)), count: 3)
        let earlier = filler("e", 40), reply = filler("r", 2)
        list.show(earlier + userMessage(open: false, images: images) + reply)
        for open in [true, false] {
            var heights: Set<CGFloat> = []
            try await list.step(earlier + userMessage(open: open, images: images) + reply) {
                heights.insert(try #require(list.controller.containerHeight(of: "u/1")))
            }
            // Reduced, only the heights it leaves and lands on.
            #expect((heights.count <= 2) == (motion == .reduced), "\(heights)")
            list.settle()
        }
    }

    @Test func openingImagesStillArrivingWithReduceMotionLeavesThemOpen() async throws {
        let list = List(.reduced)
        defer { list.tearDown() }
        let images = try Array(repeating: ChatImage.blank(CGSize(width: 1, height: 2)), count: 3)
        let earlier = filler("e", 40)
        list.show(earlier)
        try await list.play(earlier + userMessage(open: false, images: images), frames: 1, every: 16)
        try #require(list.controller.heightEase(of: "u/1") != nil)
        try await list.play(earlier + userMessage(open: true, images: images), frames: 2, every: 16)
        list.settle()
        #expect(list.controller.displayHeight(of: "u/1") == 984)
        #expect(list.controller.opacity(of: "u/1") == 1)
    }

    @Test(arguments: Motion.allCases)
    func closingAMessageWithImagesHoldsTheToggleRowForAReaderWhoScrolled(motion: Motion) async throws {
        let list = List(motion)
        defer { list.tearDown() }
        let images = try Array(repeating: ChatImage.blank(CGSize(width: 1, height: 2)), count: 3)
        let earlier = filler("e", 40), below = filler("r", 60)
        let row = ChatPieceSplitter.userMessageToggleID("u")
        list.show(earlier + userMessage(open: true, images: images) + below)
        list.controller.scroll(to: .itemOffset(row, distance: -800), animated: false)
        list.settle()
        let top = try list.top(of: row)

        list.controller.toggle(rowID: row, turnKey: nil, isExpanding: false)
        var tops: [CGFloat] = []
        try await list.play(earlier + userMessage(open: false, images: images) + below) { tops.append(try list.top(of: row)) }
        list.settle()
        tops.append(try list.top(of: row))
        #expect(tops.allSatisfy { abs($0 - top) < 1 }, "\(tops)")
        #expect(list.controller.readingPosition != .bottom)
    }

    /// A chat restored mid-list has never measured its last rows. The faded
    /// piece holds still, or moves down as the text above the toggle row goes.
    /// It climbs only if the list changes which row it holds.
    @Test(arguments: Motion.allCases, [(33, 17), (34, 17), (35, 17), (36, 15)])
    func closingNeverChangesWhichRowHoldsStill(motion: Motion, rows: (lines: Int, below: Int)) async throws {
        let list = List(motion)
        defer { list.tearDown() }
        let earlier = filler("e", 40), below = filler("r", rows.below)
        let closed = earlier + message(lines: rows.lines) + below
        let tail = try #require(closed.last { $0.collapsedTail != nil }).id
        list.controller.open(at: .anchor(id: tail, distance: -60))
        list.show(earlier + message(open: true, lines: rows.lines) + below)
        try list.requireOnScreen(toggle)
        try #require(!list.controller.realizedIDs.contains(below.last!.id))
        var tops = [try list.top(of: tail)]

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        try await list.play(closed, frames: 25, every: 20) { tops.append(try list.top(of: tail)) }
        let climbs = zip(tops, tops.dropFirst()).filter { $1 < $0 - 1 }
        #expect(climbs.isEmpty, "\(tops)")
    }

    /// The rows the first message is still closing don't count toward where
    /// the second one ends.
    @Test func closingTwoMessagesLeavesAReaderWhoScrolledAway() async throws {
        let list = List(.on)
        defer { list.tearDown() }
        let earlier = filler("e", 40), below = filler("r", 18)
        func pieces(a: Bool, b: Bool) -> [ChatPiece] {
            earlier + message(open: a, lines: 14) + message("k", open: b, lines: 14) + below
        }
        list.show(pieces(a: true, b: true))
        let second = ChatPieceSplitter.agentMessageToggleID("k/0")
        list.controller.scroll(to: .itemOffset(toggle, distance: -340), animated: false)
        list.settle()
        try #require(list.controller.readingPosition != .bottom)
        try list.requireOnScreen(second)

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        try await list.play(pieces(a: false, b: true), frames: 1)
        try list.requireOnScreen(second)
        list.controller.toggle(rowID: second, turnKey: nil, isExpanding: false)
        list.show(pieces(a: false, b: false))
        #expect(list.controller.readingPosition != .bottom)
        #expect(list.distanceFromBottom > 100)
    }

    /// The chat keeps blank space above the composer, and a row there shows
    /// and takes clicks.
    @Test(arguments: Motion.allCases)
    func closingFromTheSpaceAboveTheComposerFollowsAgain(motion: Motion) throws {
        let list = List(motion, trailingInset: 222)
        defer { list.tearDown() }
        let earlier = filler("e", 40), reply = filler("r", 1), after = filler("n", 60)
        list.show(earlier + message(lines: 9) + reply)
        try list.open(earlier + message(open: true, lines: 9) + reply)
        let top = try list.top(of: toggle)
        try #require(top > 1200 - 222 && top < 1200)
        list.show(earlier + message(open: true, lines: 9) + reply + after)

        list.controller.toggle(rowID: toggle, turnKey: nil, isExpanding: false)
        list.show(earlier + message(lines: 9) + reply + after)
        #expect(list.controller.readingPosition == .bottom)
        #expect(abs(list.distanceFromBottom) < 1)
    }

    // MARK: - Fixtures

    private func turn(open: Bool) -> [ChatPiece] {
        let row = ChatTurnCollapse.Toggle(turnKey: "t", isExpanded: open, duration: 8)
        return [ChatPiece(id: List.turnID, messageID: "t", role: .assistant, content: .turnToggle(row), wash: .none, turnKey: "t")]
            + (open ? filler("step", 6) : [])
    }

    private func userMessage(open: Bool, body: String? = nil, images: [ChatImage] = []) -> [ChatPiece] {
        ChatPieceSplitter.pieces(
            for: [ChatMessage(
                id: "u", role: .user,
                blocks: [.markdown(body ?? (1...14).map { "Line \($0)." }.joined(separator: "\n\n"))] + images.map(ChatBlock.image),
                timestamp: nil
            )],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedUserMessages: open ? ["u"] : [],
            dimensions: Dimensions(bodySize: 13)
        )
    }

    private func group(open: Bool, steps: Int = 6) -> [ChatPiece] {
        let place = ChatTurnCollapse.GroupPlace(messageID: "g", block: 0)
        let group = ChatTurnCollapse.Group(id: List.groupID, turnKey: "t", isExpanded: open, first: place, last: place)
        return [ChatPiece(id: group.id, messageID: "g", role: .assistant, content: .turnGroup(group), wash: .none)]
            + (open ? filler("step", steps) : [])
    }

    private func message(_ id: String = "m", open: Bool = false, oneParagraph: Bool = false, lines: Int = 20, body: String? = nil) -> [ChatPiece] {
        let body = body ?? (1...lines).map { "Line \($0)." }.joined(separator: oneParagraph ? " A sentence to wrap it. " : "\n\n")
        return ChatPieceSplitter.pieces(
            for: [ChatMessage(
                id: id, role: .user,
                blocks: [.injected(
                    .agentMessage(name: "Explore: look", subagentID: "a1"),
                    text: "<agent-message from=\"a1\">\n\(body)\n</agent-message>"
                )],
                timestamp: nil
            )],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedAgentMessages: open ? ["\(id)/0"] : [],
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
        private let trailingInset: CGFloat
        private var pieces: [ChatPiece] = []
        private var clip: NSClipView { controller.scrollView.contentView }

        init(_ motion: Motion, width: CGFloat = 400, trailingInset: CGFloat = 0) {
            self.motion = motion
            self.trailingInset = trailingInset
            controller.foldSpeedOverride = 1
            controller.reducesMotionOverride = motion == .reduced
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: 1200), styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = controller.scrollView
            // The clip view snaps its offset to a pixel as it gets its layer,
            // which the list would read as the reader's scroll.
            controller.scrollView.wantsLayer = true
            window.displayIfNeeded()
        }

        func tearDown() {
            // Past it the list stops moving until the next turn.
            #expect(controller.passesThisTurn <= ChatListController.passBudgetPerTurn)
            controller.tearDown()
            window.close()
        }

        func inputs(_ pieces: [ChatPiece]) -> ChatListInputs {
            let known = Set(self.pieces.map(\.id))
            defer { self.pieces = pieces }
            let arrivals = known.isEmpty ? [] : Set(pieces.map(\.id)).subtracting(known)
            return ChatListInputs(pieces: pieces, animate: motion != .off, trailingInset: trailingInset, arrivals: arrivals)
        }

        func show(_ pieces: [ChatPiece]) {
            controller.update(inputs(pieces))
            settle()
        }

        /// Opens the message the way its toggle row does.
        func open(_ opened: [ChatPiece], message: String = "m") throws {
            let tail = try #require(pieces.last { $0.collapsedTail != nil && $0.messageID == message }).id
            controller.hold(pieceID: tail, overridingFollow: true)
            show(opened)
            try #require(controller.readingPosition != .bottom)
        }

        static let turnID = ChatTurnCollapse.toggleID("t")
        static let groupID = ChatTurnCollapse.Group.id(messageID: "g", block: 0)

        func toggleGroup(isExpanding: Bool) {
            controller.toggle(rowID: Self.groupID, turnKey: nil, isExpanding: isExpanding)
        }

        /// Shows a change's first layout, then `frames` more in real time,
        /// since a fold that ends starts others at the current time. Each gets
        /// its own run-loop turn, which a list lays out only so often in.
        func play(_ pieces: [ChatPiece], frames: Int = 10, every milliseconds: Int = 50, each: () throws -> Void = {}) async throws {
            controller.update(inputs(pieces))
            layOut()
            try each()
            for _ in 0..<(motion == .off ? 0 : frames) {
                try await Task.sleep(for: .milliseconds(milliseconds))
                controller.runAnimationFrame(at: CACurrentMediaTime())
                layOut()
                try each()
            }
        }

        /// Shows a change's first layout, then 20 frames, 1/60 s apart by the
        /// clock they are drawn at rather than in real time.
        func step(_ pieces: [ChatPiece], each: () throws -> Void) async throws {
            controller.update(inputs(pieces))
            layOut()
            try each()
            let start = CACurrentMediaTime()
            for frame in 1...20 {
                // The list lays out only so often in one run-loop turn.
                await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
                controller.runAnimationFrame(at: start + Double(frame) / 60)
                layOut()
                try each()
            }
        }

        func requireOnScreen(_ id: String) throws { try #require(visibleIDs.contains(id)) }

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
