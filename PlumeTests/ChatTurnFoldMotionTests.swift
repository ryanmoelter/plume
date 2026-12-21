import AppKit
import Testing
@testable import Plume

/// A row folding away in a turn still on screen leaves as a departure,
/// fading and closing up; it never vanishes in one frame.
@MainActor
struct ChatTurnFoldMotionTests {
    @Test func aFoldedRowDepartsWhileTheTurnRowStays() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let toggle = piece(ChatTurnCollapse.toggleID("u1"), content: .turnToggle(ChatTurnCollapse.Toggle(turnKey: "u1", isExpanded: false, activity: .working)))
        let pending = piece("a1/1", content: .markdown(.paragraph("Waiting on approval."), index: 0))
        controller.update(ChatListInputs(pieces: [toggle, pending]))
        layOut(controller)
        try #require(controller.realizedIDs.contains(pending.id))

        controller.update(ChatListInputs(pieces: [toggle]))
        layOut(controller)
        #expect(controller.realizedIDs.contains(pending.id))

        controller.finishAnimations()
        layOut(controller)
        #expect(!controller.realizedIDs.contains(pending.id))
        #expect(controller.realizedIDs.contains(toggle.id))
    }

    /// A live turn has no toggle row; a group collapsing keeps the group.
    @Test func aRowAGroupFoldsDepartsWhileTheGroupStays() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let text = piece("a1/0/0", content: .markdown(.paragraph("Looking."), index: 0))
        let step = piece("a1/2", content: .markdown(.paragraph("A step the group shows."), index: 0))
        controller.update(ChatListInputs(pieces: [text, step]))
        layOut(controller)
        try #require(controller.realizedIDs.contains(step.id))

        controller.update(ChatListInputs(pieces: [text]))
        layOut(controller)
        #expect(controller.realizedIDs.contains(step.id))

        controller.finishAnimations()
        layOut(controller)
        #expect(!controller.realizedIDs.contains(step.id))
    }

    /// Every row of a fold closes up on one symmetric curve, timed by the
    /// height of all of them together.
    @Test func aFoldTimesEveryRowByTheirHeightTogether() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let toggle = piece(ChatTurnCollapse.toggleID("u1"), content: .turnToggle(ChatTurnCollapse.Toggle(turnKey: "u1", isExpanded: false)))
        let work = (0..<6).map { index in
            piece("a\(index)/0", content: .markdown(.paragraph("A step of the turn, long enough to wrap onto a second line here."), index: 0))
        }
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0))
        controller.update(ChatListInputs(pieces: work + [reply]))
        layOut(controller)
        let shown = work.filter { controller.realizedIDs.contains($0.id) }
        try #require(shown.count == work.count)
        let height = shown.reduce(0) { $0 + controller.displayHeight(of: $1.id) }
        try #require(height > 100)

        controller.update(ChatListInputs(pieces: [toggle, reply]))
        layOut(controller)
        let eases = work.compactMap { controller.heightEase(of: $0.id) }
        #expect(eases.count == work.count)
        let duration = ChatListMotion.foldDuration(height: height)
        for ease in eases {
            #expect(ease.isSymmetric)
            #expect(abs(ease.duration - duration) < 0.05)
        }
    }

    /// The list follows the bottom, so rows above the viewport come into
    /// view as the fold closes. They must already be gone by then: the rows
    /// still open are always the last ones, whole but for the first.
    @Test func aFoldPastTheViewportTopClosesInOrder() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = (0..<30).map { piece("e\($0)/0", content: .markdown(.paragraph("Said earlier."), index: 0)) }
        let prompt = piece("u1/0/0", content: .markdown(.paragraph("The prompt."), index: 0))
        let work = (0..<16).map { index in
            piece("a\(index)/0", content: .markdown(.paragraph("A step of the turn, long enough to wrap onto a second line here."), index: 0))
        }
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0))
        controller.update(ChatListInputs(pieces: earlier + [prompt] + work + [reply]))
        layOut(controller)
        layOut(controller)
        let realized = work.map(\.id).filter(controller.realizedIDs.contains)
        let above = realized.filter { id in
            controller.hostFrame(of: id).map { $0.maxY <= controller.scrollView.contentView.bounds.minY } == true
        }
        try #require(!above.isEmpty)
        let bottom = try #require(controller.hostFrame(of: reply.id)).maxY - controller.scrollView.contentView.bounds.maxY
        let full = Dictionary(uniqueKeysWithValues: realized.map { ($0, controller.displayHeight(of: $0)) })

        controller.update(ChatListInputs(pieces: earlier + [prompt, reply]))
        layOut(controller)
        let ease = try #require(realized.last.flatMap(controller.heightEase(of:)))
        for fraction in [0.0, 0.2, 0.4, 0.5, 0.6, 0.8] {
            controller.runAnimationFrame(at: ease.start + ease.duration * fraction)
            let open = realized.filter { controller.displayHeight(of: $0) > 0 }
            #expect(open == Array(realized.suffix(open.count)), "at \(fraction)")
            #expect(open.dropFirst().allSatisfy { controller.displayHeight(of: $0) == full[$0] }, "at \(fraction)")
            #expect(above.allSatisfy { controller.displayHeight(of: $0) == 0 }, "at \(fraction)")
            let nowBottom = try #require(controller.hostFrame(of: reply.id)).maxY - controller.scrollView.contentView.bounds.maxY
            #expect(abs(nowBottom - bottom) < 1, "at \(fraction)")
        }
    }

    /// A reader partway up a folding turn keeps the row under the top edge
    /// where it is when the fold starts.
    @Test func aFoldStartsWithoutMovingAReaderWhoIsNotFollowing() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let prompt = piece("u1/0/0", content: .markdown(.paragraph("The prompt."), index: 0))
        let work = (0..<40).map { index in
            piece("a\(index)/0", content: .markdown(.paragraph("A step of the turn, long enough to wrap onto a second line here."), index: 0))
        }
        let after = (0..<40).map { index in
            piece("b\(index)/0", content: .markdown(.paragraph("Something said after it, long enough to wrap onto a second line."), index: 0))
        }
        controller.update(ChatListInputs(pieces: [prompt] + work + after))
        layOut(controller)
        controller.scroll(to: .itemOffset("a30/0", distance: 10), animated: false)
        layOut(controller)
        layOut(controller)
        let clip = controller.scrollView.contentView
        let before = try #require(controller.hostFrame(of: "a32/0")).minY - clip.bounds.minY

        controller.update(ChatListInputs(pieces: [prompt] + after))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a32/0"))
        controller.runAnimationFrame(at: ease.start)
        #expect(abs(try #require(controller.hostFrame(of: "a32/0")).minY - clip.bounds.minY - before) < 1)
        #expect(controller.displayHeight(of: "a29/0") == 0)
    }

    /// The turn's row and the reply take wider gaps than the group and the
    /// text they follow, and the list hangs from its bottom, so a gap that
    /// widened at once would throw every row above it up as the fold starts.
    @Test func theGapsAFoldWidensOpenWithIt() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = (0..<30).map { piece("e\($0)/0", content: .markdown(.paragraph("Said earlier."), index: 0)) }
        let work = (0..<3).map { index in
            piece("a\(index)/0", content: .markdown(.paragraph("A step of the turn, long enough to wrap onto a second line here."), index: 0), topInset: 8)
        }
        let group = piece("a3/0/group", content: .turnGroup(ChatTurnCollapse.Group(
            id: "a3/0/group", turnKey: "u1", isExpanded: false,
            first: .init(messageID: "a3", block: 0), last: .init(messageID: "a3", block: 0), duration: 3
        )), topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 8)
        controller.update(ChatListInputs(pieces: earlier + work + [group, reply]))
        layOut(controller)
        layOut(controller)

        let onScreen = { (id: String) in
            controller.hostFrame(of: id).map { $0.minY - controller.scrollView.contentView.bounds.minY }
        }
        let before = try (["e28/0", "e29/0", group.id, reply.id]).map { try #require(onScreen($0)) }

        let toggle = piece(ChatTurnCollapse.toggleID("u1"), content: .turnToggle(ChatTurnCollapse.Toggle(
            turnKey: "u1", isExpanded: false, duration: 9
        )), topInset: 40)
        var farReply = reply
        farReply.topInset = 40
        controller.update(ChatListInputs(pieces: earlier + [toggle, farReply], handoffs: [toggle.id: group.id]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))

        let rows = ["e28/0", "e29/0", toggle.id, reply.id]
        var last = before
        for step in 0...60 {
            controller.runAnimationFrame(at: ease.start + ease.duration * Double(step) / 60)
            let now = try rows.map { try #require(onScreen($0)) }
            for (row, (was, now)) in zip(rows, zip(last, now)) {
                #expect(abs(now - was) < (step == 0 ? 1 : 8), "\(row) at step \(step)")
            }
            last = now
        }

        controller.finishAnimations()
        layOut(controller)
        for (above, below) in [("e29/0", toggle.id), (toggle.id, reply.id)] {
            let bottom = try #require(controller.hostFrame(of: above)).minY + controller.displayHeight(of: above)
            #expect(abs(try #require(controller.hostFrame(of: below)).minY - bottom - 40) < 1, "above \(below)")
        }
    }

    /// A turn that made one run of calls folds no rows at its end: its row
    /// takes over the group's, and only the gaps around it widen.
    @Test func theGapsOpenWhenOnlyTheGroupsRowChangesHands() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = (0..<40).map { piece("e\($0)/0", content: .markdown(.paragraph("Said earlier."), index: 0)) }
        let group = piece("a3/0/group", content: .turnGroup(ChatTurnCollapse.Group(
            id: "a3/0/group", turnKey: "u1", isExpanded: false,
            first: .init(messageID: "a3", block: 0), last: .init(messageID: "a3", block: 0), duration: 3
        )), topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 8)
        controller.update(ChatListInputs(pieces: earlier + [group, reply]))
        layOut(controller)
        layOut(controller)
        let clip = controller.scrollView.contentView
        let before = try #require(controller.hostFrame(of: "e39/0")).minY - clip.bounds.minY

        let toggle = piece(ChatTurnCollapse.toggleID("u1"), content: .turnToggle(ChatTurnCollapse.Toggle(
            turnKey: "u1", isExpanded: false, duration: 9
        )), topInset: 40)
        var farReply = reply
        farReply.topInset = 40
        controller.update(ChatListInputs(pieces: earlier + [toggle, farReply], handoffs: [toggle.id: group.id]))
        layOut(controller)
        #expect(abs(try #require(controller.hostFrame(of: "e39/0")).minY - clip.bounds.minY - before) < 8)

        controller.finishAnimations()
        layOut(controller)
        #expect(abs(try #require(controller.hostFrame(of: "e39/0")).minY - clip.bounds.minY - before + 64) < 1)
    }

    /// The rows a scroll in flight is passing hold still when a fold closes
    /// what sits above them.
    @Test func aFoldDuringAScrollMovesNothing() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 6)
        let work = said("a", 40, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 8)
        let after = said("b", 20)
        controller.update(ChatListInputs(pieces: earlier + work + [reply] + after))
        layOut(controller)
        // The fold brings the rows at the top near, so they are measured first.
        controller.scroll(to: .itemOffset("e0/0", distance: 0), animated: false)
        layOut(controller)
        controller.scroll(to: .itemOffset("a30/0", distance: 10), animated: false)
        layOut(controller)
        layOut(controller)
        let pinned = piece("u2/0", content: .markdown(.paragraph("Next."), index: 0))
        controller.update(ChatListInputs(pieces: earlier + work + [reply] + after + [pinned]))
        controller.pin(pieceID: pinned.id)
        layOut(controller)
        controller.runAnimationFrame(at: CACurrentMediaTime())
        let clip = controller.scrollView.contentView
        let rows = ["a34/0", "a36/0"]
        let was = try rows.map { try #require(controller.hostFrame(of: $0)).maxY - clip.bounds.minY }

        controller.update(ChatListInputs(pieces: earlier + [reply] + after + [pinned]))
        layOut(controller)
        try #require(controller.displayHeight(of: "a28/0") == 0)
        for (row, was) in zip(rows, was) {
            #expect(abs(try #require(controller.hostFrame(of: row)).maxY - clip.bounds.minY - was) < 1, "\(row)")
        }
    }

    /// Opening a turn while it still folds, and folding it again while it
    /// still opens, carries every gap on from what was drawn.
    @Test func togglingMidFoldKeepsEveryGapContinuous() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let toggle = piece(ChatTurnCollapse.toggleID("u1"), content: .turnToggle(ChatTurnCollapse.Toggle(
            turnKey: "u1", isExpanded: true, duration: 9
        )), topInset: 40)
        let work = said("a", 4, topInset: 8)
        let near = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 8)
        var far = near
        far.topInset = 40
        let open = earlier + [toggle] + work + [near]
        let closed = earlier + [toggle, far]
        controller.update(ChatListInputs(pieces: open))
        layOut(controller)
        layOut(controller)

        let all = [toggle.id] + work.map(\.id) + [near.id]
        let clip = controller.scrollView.contentView
        // A folding row draws against the bottom of its frame, so that edge
        // says where its text is.
        func frames() -> [String: CGFloat] {
            var result: [String: CGFloat] = [:]
            for id in ["e28/0", "e29/0"] + all { result[id] = controller.hostFrame(of: id).map { $0.maxY - clip.bounds.minY } }
            return result
        }
        func checkGaps(_ label: String) {
            for id in all where controller.hostFrame(of: id) != nil {
                #expect(controller.displayGap(of: id) >= -0.01, "\(id) \(label)")
            }
        }
        for (index, pieces) in [closed, open, closed, open].enumerated() {
            let was = frames()
            controller.update(ChatListInputs(pieces: pieces))
            layOut(controller)
            for (id, now) in frames() {
                guard let was = was[id] else { continue }
                #expect(abs(now - was) < 6, "\(id) at toggle \(index)")
            }
            checkGaps("at toggle \(index)")
            let start = CACurrentMediaTime()
            for step in 1...6 {
                controller.runAnimationFrame(at: start + 0.02 * Double(step))
                checkGaps("at toggle \(index), step \(step)")
            }
        }
        controller.finishAnimations()
        layOut(controller)
        #expect(controller.displayGap(of: near.id) == 8)
        #expect(controller.displayGap(of: "a1/0") == 8)
        #expect(!controller.isEasingGaps)
    }

    /// A row that leaves takes the ease of its gap with it.
    @Test func aRowThatLeavesStopsItsGapEase() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 10)
        var reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 8)
        controller.update(ChatListInputs(pieces: earlier + said("a", 2) + [reply]))
        layOut(controller)
        reply.topInset = 40
        controller.update(ChatListInputs(pieces: earlier + [reply]))
        layOut(controller)
        try #require(controller.isEasingGaps)
        reply.turnKey = nil
        controller.update(ChatListInputs(pieces: earlier))
        controller.update(ChatListInputs(pieces: []))
        #expect(!controller.isEasingGaps)
    }

    /// A reader part way down the reply keeps their line while the gap above
    /// the reply widens out of sight.
    @Test func aGapWideningAboveTheViewportMovesNoReader() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let long = String(repeating: "A long reply the reader is part way through. ", count: 60)
        var reply = piece("r/0", content: .markdown(.paragraph(long), index: 0), topInset: 8)
        let prompt = piece("u1/0", content: .markdown(.paragraph("The prompt."), index: 0))
        let after = said("b", 40)
        controller.update(ChatListInputs(pieces: [prompt] + said("a", 6, topInset: 8) + [reply] + after))
        layOut(controller)
        controller.scroll(to: .itemOffset(reply.id, distance: 60), animated: false)
        layOut(controller)
        layOut(controller)
        let clip = controller.scrollView.contentView
        let was = try #require(controller.hostFrame(of: reply.id)).minY - clip.bounds.minY

        reply.topInset = 40
        controller.update(ChatListInputs(pieces: [prompt, reply] + after))
        layOut(controller)
        let start = CACurrentMediaTime()
        for step in 0...20 {
            controller.runAnimationFrame(at: start + 0.05 * Double(step))
            let now = try #require(controller.hostFrame(of: reply.id)).minY - clip.bounds.minY
            #expect(abs(now - was) < 1, "step \(step)")
        }
        #expect(controller.displayGap(of: reply.id) == 40)
    }

    /// The working indicator can still be waiting to grow in when the turn
    /// ends. It must not show for the frame the fold starts on.
    @Test func aWaitingIndicatorNeverShowsAsAFoldStarts() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let work = piece("a1/0", content: .markdown(.paragraph("A step of the turn."), index: 0))
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0))
        let indicator = piece(ChatPieceSplitter.workingID, content: .working)
        controller.update(ChatListInputs(pieces: [work, reply]))
        layOut(controller)
        controller.update(ChatListInputs(pieces: [work, reply, indicator], arrivals: [indicator.id], delayedArrivals: [indicator.id]))
        layOut(controller)
        try #require(controller.opacity(of: indicator.id) == 0)

        controller.update(ChatListInputs(pieces: [reply]))
        #expect(controller.opacity(of: indicator.id) == 0)
        layOut(controller)
        #expect(controller.opacity(of: indicator.id) == 0)
    }

    private func makeList() -> (ChatListController, NSWindow) {
        let controller = ChatListController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = controller.scrollView
        return (controller, window)
    }

    private func piece(_ id: String, content: ChatPiece.Content, topInset: CGFloat = 0) -> ChatPiece {
        var piece = ChatPiece(id: id, messageID: id, role: .assistant, content: content, wash: .none)
        piece.turnKey = "u1"
        piece.topInset = topInset
        return piece
    }

    private func said(_ prefix: String, _ count: Int, topInset: CGFloat = 0) -> [ChatPiece] {
        (0..<count).map {
            piece("\(prefix)\($0)/0", content: .markdown(.paragraph("A line long enough to wrap onto a second line in here."), index: 0), topInset: topInset)
        }
    }

    private func layOut(_ controller: ChatListController) {
        for _ in 0..<2 {
            controller.documentView.needsLayout = true
            controller.documentView.layoutSubtreeIfNeeded()
        }
    }
}
