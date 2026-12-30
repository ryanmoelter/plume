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

    /// Every row of a fold shares one clock, timed like a Home section of
    /// as many rows.
    @Test func aFoldIsTimedLikeAHomeSection() throws {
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
        let duration = HomeSectionReveal.collapseFadeDuration + HomeSectionReveal.collapseDuration(count: work.count)
        for ease in eases {
            #expect(abs(ease.duration - duration) < 0.001)
        }
    }

    /// The list follows the bottom, so rows above the viewport come into
    /// view as the fold closes. They must already be gone by then.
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
            #expect(open.allSatisfy { controller.displayHeight(of: $0) <= full[$0]! }, "at \(fraction)")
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

    @Test func aLeavingIndicatorHoldsItsPlaceBelowTheGap() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0))
        var indicator = piece(ChatPieceSplitter.workingID, content: .working)
        indicator.topInset = 32
        indicator.turnKey = nil
        controller.update(ChatListInputs(pieces: [reply, indicator]))
        layOut(controller)
        try #require(controller.foldContentTop(of: indicator.id) == nil)

        controller.update(ChatListInputs(pieces: [reply]))
        #expect(controller.foldContentTop(of: indicator.id) == 32)
        #expect(controller.clipsContent(of: indicator.id) == false)

        controller.update(ChatListInputs(pieces: [reply, indicator]))
        #expect(controller.foldContentTop(of: indicator.id) == nil)
        #expect(controller.clipsContent(of: indicator.id) == true)
    }

    /// The rows a turn folds away fade out together, then close toward the
    /// row that sums them up, wherever it sits: below them as the turn ends,
    /// above them as the reader folds it. Neither it nor the reply is ever
    /// drawn over.
    @Test(arguments: [ChatFoldRun.Edge.above, .below])
    func rowsFadeThenCloseIntoTheSummaryRow(edge: ChatFoldRun.Edge) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        let toggle = turnRow(isExpanded: false)
        if edge == .above {
            controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: true)] + work + [reply]))
        } else {
            controller.update(ChatListInputs(pieces: earlier + work + [group, reply]))
        }
        layOut(controller)
        layOut(controller)
        let full = Dictionary(uniqueKeysWithValues: work.map { ($0.id, controller.displayHeight(of: $0.id) + 8) })
        controller.update(ChatListInputs(
            pieces: earlier + [toggle, reply], handoffs: edge == .below ? [toggle.id: group.id] : [:]
        ))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        let fadeEnd = HomeSectionReveal.collapseFadeDuration / ease.duration

        var lastTotal = CGFloat.infinity
        for step in 1..<20 {
            let fraction = Double(step) / 20
            controller.runAnimationFrame(at: ease.start + ease.duration * fraction)
            let heights = work.map { controller.displayHeight(of: $0.id) }
            let opacities = work.map { controller.opacity(of: $0.id) ?? 0 }
            let total = heights.reduce(0, +)
            #expect(total <= lastTotal + 0.01, "step \(step)")
            lastTotal = total
            if fraction < fadeEnd {
                #expect(zip(work, heights).allSatisfy { abs(full[$0.id]! - $1) < 0.5 }, "step \(step)")
                #expect(opacities.allSatisfy { $0 == opacities[0] }, "step \(step)")
            } else {
                #expect(opacities.allSatisfy { $0 == 0 }, "step \(step)")
            }

            // The rows hold still against the summary row, so the far side
            // is cut.
            for (row, height) in zip(work, heights) where height > 0 {
                let top = try #require(controller.foldContentTop(of: row.id))
                let cut = full[row.id]! - height
                #expect(abs(top - (edge == .below ? 8 - cut : 8)) < 0.5, "\(row.id) at step \(step)")
            }
            let open = work.indices.filter { heights[$0] > 0 }
            #expect(open == (edge == .below ? Array(work.indices.suffix(open.count)) : Array(work.indices.prefix(open.count))))

            let row = try #require(rowFrame(of: toggle.id, in: controller))
            let replyTop = try #require(rowFrame(of: reply.id, in: controller)).minY
            #expect(row.maxY <= replyTop + 0.5)
            for id in work.map(\.id) where controller.displayHeight(of: id) > 0 {
                let frame = try #require(rowFrame(of: id, in: controller))
                #expect(edge == .above ? frame.minY >= row.maxY - 0.5 && frame.maxY <= replyTop + 0.5 : frame.maxY <= row.minY + 0.5)
            }
        }
        if edge == .below {
            // Nothing is left between the rows and the row they fold into.
            #expect(controller.displayGap(of: toggle.id) < 4)
        }

        controller.finishAnimations()
        layOut(controller)
        #expect(!controller.realizedIDs.contains("a0/0"))
        #expect(controller.displayGap(of: toggle.id) == 40)
    }

    /// Opening a turn opens its space from the row, and each row fades in
    /// once the opening reaches it, nearest first.
    @Test func openingRevealsRowsNearestFirst() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        let open = earlier + [turnRow(isExpanded: true)] + work + [reply]
        controller.update(ChatListInputs(pieces: open))
        layOut(controller)
        layOut(controller)
        let heights = work.map { controller.displayHeight(of: $0.id) }
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: false), reply]))
        layOut(controller)
        controller.finishAnimations()
        layOut(controller)

        controller.toggle(rowID: turnRow(isExpanded: true).id, turnKey: "u1", isExpanding: true)
        controller.update(ChatListInputs(pieces: open, arrivals: Set(work.map(\.id))))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        let opening = HomeSectionReveal.expandDuration(count: work.count)
        // The last row starts to fade by the time the space has opened.
        #expect((opening...opening + HomeSectionReveal.rowFadeDuration).contains(ease.duration), "\(ease.duration)")
        var lastTotal: CGFloat = 0
        for step in 0..<20 {
            controller.runAnimationFrame(at: ease.start + ease.duration * Double(step) / 20)
            let total = work.reduce(0) { $0 + controller.displayHeight(of: $1.id) }
            #expect(total >= lastTotal - 0.01, "step \(step)")
            lastTotal = total
            let opacities = work.map { controller.opacity(of: $0.id) ?? 0 }
            #expect(zip(opacities, opacities.dropFirst()).allSatisfy { $0 >= $1 - 0.001 }, "step \(step)")
            if step == 0 { #expect(opacities.allSatisfy { $0 < 0.01 }) }
        }
        controller.finishAnimations()
        layOut(controller)
        for (row, height) in zip(work, heights) {
            #expect(controller.displayHeight(of: row.id) == height)
            #expect(controller.displayGap(of: row.id) == 8)
            #expect(controller.opacity(of: row.id) == 1)
            #expect(controller.foldContentTop(of: row.id) == nil)
        }
    }

    /// Turning motion off mid-fold leaves no folded row behind.
    @Test func turningMotionOffEndsAFold() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let work = said("a", 3)
        controller.update(ChatListInputs(pieces: [turnRow(isExpanded: true)] + work))
        layOut(controller)
        controller.update(ChatListInputs(pieces: [turnRow(isExpanded: false)]))
        layOut(controller)
        try #require(controller.realizedIDs.contains("a0/0"))
        controller.update(ChatListInputs(pieces: [turnRow(isExpanded: false)], animate: false))
        layOut(controller)
        #expect(!controller.realizedIDs.contains("a0/0"))
    }

    @Test func reduceMotionFoldsWithoutMoving() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        controller.reducesMotionOverride = true
        controller.update(ChatListInputs(pieces: [turnRow(isExpanded: true)] + said("a", 3)))
        layOut(controller)
        try #require(controller.realizedIDs.contains("a0/0"))
        controller.update(ChatListInputs(pieces: [turnRow(isExpanded: false)]))
        layOut(controller)
        #expect(controller.heightEase(of: "a0/0") == nil)
        #expect(!controller.realizedIDs.contains("a0/0"))
    }

    /// Slowing folds stretches them, and nothing else about them.
    @Test func theSpeedSettingStretchesAFold() throws {
        var durations: [TimeInterval] = []
        for speed in [1, 0.25] {
            let (controller, window) = makeList()
            defer {
                controller.tearDown()
                window.close()
            }
            controller.foldSpeedOverride = speed
            controller.update(ChatListInputs(pieces: [turnRow(isExpanded: true)] + said("a", 3)))
            layOut(controller)
            controller.update(ChatListInputs(pieces: [turnRow(isExpanded: false)]))
            layOut(controller)
            durations.append(try #require(controller.heightEase(of: "a0/0")).duration)
        }
        #expect(abs(durations[1] - durations[0] * 4) < 0.001)
    }

    /// Opening a turn taller than the viewport moves only the rows the reader
    /// sees, and draws them the whole way.
    @Test(arguments: [true, false]) func openingALongTurnKeepsTheViewportDrawn(follows: Bool) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 300, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        let after = follows ? [] : said("b", 60)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: false), reply] + after))
        layOut(controller)
        let row = turnRow(isExpanded: false).id
        if !follows {
            controller.scroll(to: .itemOffset(row, distance: -100), animated: false)
            layOut(controller)
            layOut(controller)
        }
        controller.toggle(rowID: row, turnKey: "u1", isExpanding: true)
        controller.update(ChatListInputs(
            pieces: earlier + [turnRow(isExpanded: true)] + work + [reply] + after, arrivals: Set(work.map(\.id))
        ))
        layOut(controller)
        let shown = follows ? "a299/0" : "a0/0"
        let ease = try #require(controller.heightEase(of: shown))
        #expect(controller.displayHeight(of: follows ? "a0/0" : "a299/0") == 0)

        let clip = controller.scrollView.contentView
        for step in 1...20 {
            controller.runAnimationFrame(at: ease.start + ease.duration * Double(step) / 20)
            let covered = controller.realizedIDs.compactMap { rowFrame(of: $0, in: controller) }
                .map { $0.intersection(clip.bounds).height }.filter { $0.isFinite }.reduce(0, +)
            #expect(covered > clip.bounds.height * 0.6, "step \(step)")
        }
        controller.finishAnimations()
        layOut(controller)
        #expect(controller.displayHeight(of: "a150/0") > 0)
        #expect(controller.displayGap(of: "a150/0") == 8)
        if follows {
            #expect(abs(try #require(rowFrame(of: reply.id, in: controller)).maxY - clip.bounds.maxY) < 1)
        } else {
            #expect(abs(try #require(rowFrame(of: row, in: controller)).minY - 40 - clip.bounds.minY) < 41)
        }
    }

    /// Opening a group holds its row, so the list stops following. Closing
    /// the turn leaves the reader at the bottom, where new rows must show.
    /// `arrival` is how far through the closing they come, -1 for in the same
    /// update, or nil for after it.
    @Test(arguments: [-1, 0, 0.1, 0.5, 0.95, nil]) func closingATurnThatLeavesTheReaderAtTheBottomFollowsAgain(arrival: Double?) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let steps = said("s", 12)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        let row = turnRow(isExpanded: false).id
        var arriving = said("n", 40)
        for index in arriving.indices { arriving[index].turnKey = nil }
        // Twice, since a finished fold can start a scroll.
        func settle() {
            for _ in 0..<2 {
                controller.finishAnimations()
                layOut(controller)
            }
        }
        func distanceFromBottom() -> CGFloat {
            controller.documentView.frame.height - controller.scrollView.contentView.bounds.maxY
        }

        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: false), reply]))
        layOut(controller)
        controller.toggle(rowID: row, turnKey: "u1", isExpanding: true)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: true), group, reply]))
        layOut(controller)
        settle()
        controller.toggle(rowID: group.id, turnKey: nil, isExpanding: true)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: true), group] + steps + [reply]))
        layOut(controller)
        settle()
        guard case .anchor = controller.readingPosition else {
            Issue.record("Opening the group should hold its row")
            return
        }

        controller.toggle(rowID: row, turnKey: "u1", isExpanding: false)
        let closed = earlier + [turnRow(isExpanded: false), reply]
        controller.update(ChatListInputs(pieces: closed + (arrival == -1 ? arriving : [])))
        layOut(controller)
        if arrival == -1 {
            settle()
        } else if let arrival {
            let ease = try #require(controller.heightEase(of: steps[0].id))
            controller.runAnimationFrame(at: ease.start + ease.duration * arrival)
        } else {
            settle()
            #expect(abs(distanceFromBottom()) < 1)
        }

        controller.update(ChatListInputs(pieces: closed + arriving))
        layOut(controller)
        settle()
        #expect(abs(distanceFromBottom()) < 1)
        #expect(controller.readingPosition == .bottom)
    }

    /// A reply that outgrew its last measurement while it was off screen
    /// still keeps the reader on the row they closed.
    @Test func closingATurnOverAReplyMeasuredAtAnotherWidthKeepsTheReader() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let steps = said("s", 60)
        let text = Array(repeating: "A reply that wraps onto many more lines in a narrow window.", count: 12).joined(separator: " ")
        let reply = piece("r/0", content: .markdown(.paragraph(text), index: 0), topInset: 40)
        let row = turnRow(isExpanded: false).id
        func settle() {
            for _ in 0..<2 {
                controller.finishAnimations()
                layOut(controller)
            }
        }

        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: false), reply]))
        layOut(controller)
        try #require(controller.realizedIDs.contains(reply.id))
        controller.toggle(rowID: row, turnKey: "u1", isExpanding: true)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: true)] + steps + [reply]))
        layOut(controller)
        settle()
        controller.scroll(to: .itemOffset(row, distance: 0), animated: false)
        layOut(controller)
        try #require(!controller.realizedIDs.contains(reply.id))

        window.setContentSize(NSSize(width: 260, height: window.contentLayoutRect.height))
        window.layoutIfNeeded()
        controller.scroll(to: .itemOffset(row, distance: 0), animated: false)
        layOut(controller)
        controller.toggle(rowID: row, turnKey: "u1", isExpanding: false)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: false), reply]))
        layOut(controller)
        settle()
        let clip = controller.scrollView.contentView
        try #require(controller.documentView.frame.height > clip.bounds.maxY + 1)
        guard case let .anchor(id, _) = controller.readingPosition else {
            Issue.record("The reader should not follow the bottom")
            return
        }
        #expect(id == row)
    }

    /// Closing a turn high in the chat leaves the reader where they are.
    @Test func closingATurnWithMoreBelowItKeepsTheReader() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 6)
        let after = said("b", 60)
        let row = turnRow(isExpanded: false).id
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: true)] + work + after))
        layOut(controller)
        controller.scroll(to: .itemOffset(row, distance: -100), animated: false)
        layOut(controller)

        controller.toggle(rowID: row, turnKey: "u1", isExpanding: false)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: false)] + after))
        layOut(controller)
        controller.finishAnimations()
        layOut(controller)
        guard case let .anchor(id, distance) = controller.readingPosition else {
            Issue.record("The reader should not follow the bottom")
            return
        }
        #expect(id == row)
        #expect(abs(distance + 100) < 1)
    }

    /// Opening every turn at once, as turning off "Collapse each turn's
    /// work" does, moves only the turn the reader toggled.
    @Test func onlyTheToggledRowOpensInMotion() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        func turn(_ key: String, isExpanded: Bool) -> (row: ChatPiece, work: [ChatPiece], reply: ChatPiece) {
            var row = turnRow(isExpanded: isExpanded)
            row.id = ChatTurnCollapse.toggleID(key)
            row.content = .turnToggle(ChatTurnCollapse.Toggle(turnKey: key, isExpanded: isExpanded, duration: 9))
            var pieces = said("\(key)a", 2, topInset: 8) + [piece("\(key)r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)]
            for index in pieces.indices { pieces[index].turnKey = key }
            row.turnKey = key
            return (row, Array(pieces.dropLast()), pieces.last!)
        }
        let (first, second) = (turn("u1", isExpanded: false), turn("u2", isExpanded: false))
        controller.update(ChatListInputs(pieces: said("e", 3) + [first.row, first.reply, second.row, second.reply]))
        layOut(controller)
        layOut(controller)

        let (opened, alsoOpened) = (turn("u1", isExpanded: true), turn("u2", isExpanded: true))
        controller.toggle(rowID: opened.row.id, turnKey: "u1", isExpanding: true)
        controller.update(ChatListInputs(
            pieces: said("e", 3) + [opened.row] + opened.work + [opened.reply, alsoOpened.row] + alsoOpened.work + [alsoOpened.reply]
        ))
        layOut(controller)
        #expect(opened.work.allSatisfy { controller.foldContentTop(of: $0.id) != nil })
        #expect(alsoOpened.work.allSatisfy { controller.foldContentTop(of: $0.id) == nil && controller.heightEase(of: $0.id) == nil })
    }

    /// A rebuild while a turn's end folds into its row moves nothing: the
    /// row's gap stays split around the run, on the run's own curve.
    @Test func aRebuildDuringATurnEndFoldMovesNothing() throws {
        var lists: [(ChatListController, NSWindow)] = []
        defer {
            for (controller, window) in lists {
                controller.tearDown()
                window.close()
            }
        }
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        let toggle = turnRow(isExpanded: false)
        var eases: [ChatListAnimator.Ease] = []
        for _ in 0..<2 {
            let (controller, window) = makeList()
            lists.append((controller, window))
            controller.update(ChatListInputs(pieces: said("e", 30) + work + [group, reply]))
            layOut(controller)
            layOut(controller)
            controller.update(ChatListInputs(pieces: said("e", 30) + [toggle, reply], handoffs: [toggle.id: group.id]))
            layOut(controller)
            let ease = try #require(controller.heightEase(of: "a0/0"))
            eases.append(ease)
            controller.runAnimationFrame(at: ease.start + ease.duration * 0.3)
            layOut(controller)
        }
        // Different text, the same height.
        var earlier = said("e", 30)
        earlier[0].content = .markdown(.paragraph("A line long enough to wrap onto a second line in here!"), index: 0)
        let rebuilt = lists[1].0
        rebuilt.update(ChatListInputs(pieces: earlier + [toggle, reply]))
        layOut(rebuilt)

        func spacing(in controller: ChatListController) throws -> CGFloat {
            try #require(rowFrame(of: toggle.id, in: controller)).minY - #require(rowFrame(of: "e29/0", in: controller)).maxY
        }
        #expect(abs(try spacing(in: rebuilt) - spacing(in: lists[0].0)) < 0.5, "at the rebuild")
        for fraction in [0.4, 0.5, 0.6, 0.8, 0.95] {
            for ((controller, _), ease) in zip(lists, eases) {
                controller.runAnimationFrame(at: ease.start + ease.duration * fraction)
                layOut(controller)
            }
            #expect(abs(try spacing(in: rebuilt) - spacing(in: lists[0].0)) < 0.5, "at \(fraction)")
        }
        rebuilt.finishAnimations()
        layOut(rebuilt)
        #expect(rebuilt.displayGap(of: toggle.id) == 40)
    }

    /// Opening a turn while its end still folds into its row from above
    /// ends that fold, and opens the turn from the row like any other.
    @Test(arguments: [0.2, 0.6]) func openingATurnAsItsEndFoldsOpensItFromTheRow(fraction: Double) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        controller.update(ChatListInputs(pieces: earlier + work + [group, reply]))
        layOut(controller)
        layOut(controller)
        let toggle = turnRow(isExpanded: false)
        controller.update(ChatListInputs(pieces: earlier + [toggle, reply], handoffs: [toggle.id: group.id]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        controller.runAnimationFrame(at: ease.start + ease.duration * fraction)

        controller.toggle(rowID: toggle.id, turnKey: "u1", isExpanding: true)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: true)] + work + [reply]))
        layOut(controller)
        let opening = try #require(controller.heightEase(of: "a0/0"))
        controller.runAnimationFrame(at: opening.start)
        #expect(work.allSatisfy { controller.displayHeight(of: $0.id) < 0.5 && controller.opacity(of: $0.id)! < 0.01 })
        for step in 1...10 {
            controller.runAnimationFrame(at: opening.start + opening.duration * Double(step) / 10)
            layOut(controller)
            let row = try #require(rowFrame(of: toggle.id, in: controller))
            for id in work.map(\.id) where controller.displayHeight(of: id) > 0 {
                #expect(try #require(rowFrame(of: id, in: controller)).minY >= row.maxY - 0.5, "\(id) at step \(step)")
            }
        }
        controller.finishAnimations()
        layOut(controller)
        #expect(work.allSatisfy { controller.displayGap(of: $0.id) == 8 && controller.foldContentTop(of: $0.id) == nil })
        #expect(work.allSatisfy { controller.opacity(of: $0.id) == 1 })
        #expect(controller.displayGap(of: toggle.id) == 40)
    }

    /// Closing a turn while one of its groups still folds keeps that group's
    /// rows where they were, above the turn's row.
    @Test func closingATurnMidGroupFoldKeepsTheGroupsRowsInPlace() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let text = piece("a0/0", content: .markdown(.paragraph("Looking."), index: 0))
        let step = piece("a1/0", content: .markdown(.paragraph("A step the group shows."), index: 0))
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        controller.update(ChatListInputs(pieces: earlier + [text, step]))
        layOut(controller)
        layOut(controller)
        controller.update(ChatListInputs(pieces: earlier + [text]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: step.id))
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.05)
        try #require(controller.realizedIDs.contains(step.id))

        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: false), reply]))
        layOut(controller)
        let replyTop = try #require(rowFrame(of: reply.id, in: controller)).minY
        #expect(try #require(rowFrame(of: step.id, in: controller)).maxY <= replyTop + 0.5)
        #expect(try #require(rowFrame(of: step.id, in: controller)).minY >= #require(rowFrame(of: text.id, in: controller)).minY)
    }

    /// Rows a jump brings back from a fold come back without moving their
    /// text, turning the fold back as an opening run.
    @Test func rowsAJumpBringsBackFromAFoldKeepTheirText() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        let open = earlier + [turnRow(isExpanded: true)] + work + [reply]
        controller.update(ChatListInputs(pieces: open))
        layOut(controller)
        layOut(controller)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: false), reply]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.6)
        layOut(controller)
        let row = turnRow(isExpanded: true).id
        func textTops() throws -> [String: CGFloat] {
            let rowTop = try #require(rowFrame(of: row, in: controller)).minY
            var tops: [String: CGFloat] = [:]
            for id in work.map(\.id) where controller.displayHeight(of: id) > 0.5 {
                tops[id] = try #require(rowFrame(of: id, in: controller)).minY + (controller.foldContentTop(of: id) ?? 0) - rowTop
            }
            return tops
        }
        let was = try textTops()
        try #require(!was.isEmpty)

        let target = piece("x/0", content: .markdown(.paragraph("Found."), index: 0))
        controller.scrollWhenPresent(to: target.id)
        controller.update(ChatListInputs(pieces: open + [target]))
        layOut(controller)
        let now = try textTops()
        for (id, top) in was {
            #expect(abs(try #require(now[id]) - top) < 0.5, "\(id)")
        }
        controller.finishAnimations()
        layOut(controller)
        #expect(work.allSatisfy { controller.foldContentTop(of: $0.id) == nil && controller.displayGap(of: $0.id) == 8 })
    }

    /// The first row of a run folding into the row below it, coming back
    /// on its own, leaves the run's far gap to the rows still folding, so
    /// nothing drawn moves, whether a jump brings it or the reader reads
    /// from it.
    @Test(arguments: [false, true]) func aRowBackFromATurnEndFoldLeavesItsGapToTheRun(anchored: Bool) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        let after = anchored ? said("b", 40) : []
        controller.update(ChatListInputs(pieces: earlier + work + [group, reply] + after))
        layOut(controller)
        layOut(controller)
        if anchored {
            controller.scroll(to: .itemOffset("a0/0", distance: -100), animated: false)
            layOut(controller)
            layOut(controller)
        }
        let toggle = turnRow(isExpanded: false)
        controller.update(ChatListInputs(pieces: earlier + [toggle, reply] + after, handoffs: [toggle.id: group.id]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.6)
        layOut(controller)
        let far = controller.displayGap(of: "a0/0")
        try #require(far > 1)
        let clip = controller.scrollView.contentView
        if anchored {
            controller.scroll(to: .itemOffset("a0/0", distance: far + 2), animated: false)
            layOut(controller)
        }
        func spacing() throws -> CGFloat {
            try #require(rowFrame(of: toggle.id, in: controller)).minY - #require(rowFrame(of: "e29/0", in: controller)).maxY
        }
        func top() throws -> CGFloat {
            try #require(rowFrame(of: toggle.id, in: controller)).minY - clip.bounds.minY
        }
        let was = (spacing: try spacing(), top: try top())

        if anchored {
            controller.update(ChatListInputs(pieces: earlier + [work[0], toggle, reply] + after))
        } else {
            let target = piece("x/0", content: .markdown(.paragraph("Found."), index: 0))
            controller.scrollWhenPresent(to: target.id)
            controller.update(ChatListInputs(pieces: earlier + [work[0], toggle, reply] + after + [target]))
        }
        layOut(controller)
        #expect(abs(try spacing() - was.spacing) < 0.5)
        #expect(abs(try top() - was.top) < 0.5)
        // Faded out, so its own move shows nothing.
        #expect(controller.opacity(of: "a0/0")! < 0.01)
        controller.finishAnimations()
        layOut(controller)
        #expect(controller.displayGap(of: "a0/0") == 8)
    }

    enum JumpReturn: CaseIterable { case wholeRun, noOuterGap, nearTheEnd, besideAnotherFold, twice }

    /// Rows a jump brings back from a turn's end fold, whatever else the
    /// fold is doing, move the rows around them continuously.
    @Test(arguments: JumpReturn.allCases) func rowsAJumpBringsBackFromATurnEndFoldMoveNothingAtOnce(_ kind: JumpReturn) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: kind == .noOuterGap ? 0 : 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        controller.update(ChatListInputs(pieces: earlier + work + [group, reply]))
        layOut(controller)
        layOut(controller)
        let toggle = turnRow(isExpanded: false)
        controller.update(ChatListInputs(pieces: earlier + [toggle, reply], handoffs: [toggle.id: group.id]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        // On the real clock, so the eases the return starts share the fold's.
        let midway = ease.start + ease.duration * (kind == .nearTheEnd ? 0.9 : 0.6)
        while CACurrentMediaTime() < midway { usleep(1000) }
        let start = CACurrentMediaTime()
        controller.runAnimationFrame(at: start)
        func spacing() throws -> CGFloat {
            try #require(controller.layoutFrame(of: toggle.id)).minY - #require(controller.layoutFrame(of: "e29/0")).maxY
        }
        var last = try spacing()

        let target = piece("x/0", content: .markdown(.paragraph("Found."), index: 0))
        controller.scrollWhenPresent(to: target.id)
        let back: [ChatPiece] = switch kind {
        case .wholeRun: work
        case .noOuterGap, .nearTheEnd, .twice: [work[0]]
        case .besideAnotherFold: [work[0]]
        }
        let staying: [ChatPiece] = kind == .besideAnotherFold ? [toggle] : [toggle, reply]
        controller.update(ChatListInputs(pieces: earlier + back + staying + [target]))
        layOut(controller)
        #expect(abs(try spacing() - last) < 0.5, "at the return")
        last = try spacing()
        for step in 1...400 {
            let now = start + 0.002 * Double(step)
            if kind == .twice, step == 15 {
                controller.update(ChatListInputs(pieces: earlier + Array(work.prefix(2)) + staying + [target]))
                layOut(controller)
                #expect(abs(try spacing() - last) < 0.5, "at the second return")
            }
            controller.runAnimationFrame(at: now)
            let now2 = try spacing()
            #expect(abs(now2 - last) < 6, "step \(step): \(last) to \(now2)")
            last = now2
        }
        controller.finishAnimations()
        layOut(controller)
        for row in back where kind != .twice || row.id == "a0/0" {
            #expect(controller.displayGap(of: row.id) == row.topInset, "\(row.id)")
        }
        #expect(controller.displayGap(of: toggle.id) == 40)
    }

    enum OpeningMidFold: CaseIterable { case jumpWhileFading, jumpWhileClosing, findWhileFading, findWhileClosing }

    /// A jump or find that opens a turn whose end fold is still running
    /// turns the fold back from where it is drawn.
    @Test(arguments: OpeningMidFold.allCases) func aTurnOpenedMidFoldWithNoToggleTurnsTheFoldBack(_ kind: OpeningMidFold) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        controller.update(ChatListInputs(pieces: earlier + work + [group, reply]))
        layOut(controller)
        layOut(controller)
        let toggle = turnRow(isExpanded: false)
        controller.update(ChatListInputs(pieces: earlier + [toggle, reply], handoffs: [toggle.id: group.id]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        let fading = kind == .jumpWhileFading || kind == .findWhileFading
        // On the real clock, so the eases the opening starts share the fold's.
        let midway = ease.start + ease.duration * (fading ? 0.15 : 0.6)
        while CACurrentMediaTime() < midway { usleep(1000) }
        let start = CACurrentMediaTime()
        controller.runAnimationFrame(at: start)
        let opacity0 = try #require(controller.opacity(of: "a0/0"))
        try #require(fading ? opacity0 > 0.2 : opacity0 < 0.01)
        struct Drawn { var below: CGFloat; var opacity: [CGFloat]; var top: [CGFloat]; var text: [CGFloat?] }
        func drawn() throws -> Drawn {
            let replyTop = try #require(controller.layoutFrame(of: reply.id)).minY
            let tops = work.map { controller.foldContentTop(of: $0.id) ?? 0 }
            return try Drawn(
                below: replyTop - #require(controller.layoutFrame(of: "e29/0")).maxY,
                opacity: work.map { controller.opacity(of: $0.id) ?? 0 },
                top: tops,
                text: zip(work, tops).map { row, top in controller.layoutFrame(of: row.id).map { $0.minY + top - replyTop } }
            )
        }
        var last = try drawn()

        let target = piece("x/0", content: .markdown(.paragraph("Found."), index: 0))
        switch kind {
        case .jumpWhileFading, .jumpWhileClosing: controller.scrollWhenPresent(to: target.id)
        case .findWhileFading, .findWhileClosing: controller.revealText(0..<4, in: target.id, obstructedTop: 0)
        }
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: true)] + work + [reply, target]))
        layOut(controller)
        let opened = try drawn()
        #expect(abs(opened.below - last.below) < 0.5, "at the opening")
        for i in work.indices {
            #expect(abs(opened.opacity[i] - last.opacity[i]) < 0.01, "opacity of \(work[i].id) at the opening")
            #expect(abs(opened.top[i] - last.top[i]) < 0.5, "text of \(work[i].id) at the opening")
        }
        last = opened
        for step in 1...400 {
            controller.runAnimationFrame(at: start + 0.002 * Double(step))
            let now = try drawn()
            #expect(abs(now.below - last.below) < 6, "step \(step): \(last.below) to \(now.below)")
            for i in work.indices {
                #expect(abs(now.opacity[i] - last.opacity[i]) < 0.15, "step \(step): opacity of \(work[i].id)")
                if let text = now.text[i], let was = last.text[i] {
                    #expect(abs(text - was) < 6, "step \(step): text of \(work[i].id)")
                }
            }
            last = now
        }
        controller.finishAnimations()
        layOut(controller)
        #expect(work.allSatisfy { controller.displayGap(of: $0.id) == 8 && controller.opacity(of: $0.id) == 1 })
        #expect(work.allSatisfy { controller.foldContentTop(of: $0.id) == nil })
    }

    /// A run's first row coming back when nothing moves takes only its own
    /// gap, leaving the run's far gap to the summary row.
    @Test func aFirstRowBackWithNothingMovingTakesOnlyItsOwnGap() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        controller.update(ChatListInputs(pieces: earlier + work + [group, reply]))
        layOut(controller)
        layOut(controller)
        let toggle = turnRow(isExpanded: false)
        controller.update(ChatListInputs(pieces: earlier + [toggle, reply], handoffs: [toggle.id: group.id]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.6)
        layOut(controller)
        try #require(controller.displayGap(of: "a0/0") > 1)

        let host = try #require(controller.scrollView.superview)
        controller.scrollView.removeFromSuperview()
        controller.update(ChatListInputs(pieces: earlier + [work[0], toggle, reply]))
        host.addSubview(controller.scrollView)
        layOut(controller)
        for step in 0...150 {
            controller.runAnimationFrame(at: CACurrentMediaTime() + 0.002 * Double(step))
            #expect(controller.displayGap(of: "a0/0") <= 8.5, "step \(step)")
        }
        controller.finishAnimations()
        layOut(controller)
        #expect(controller.displayGap(of: "a0/0") == 8)
        #expect(controller.displayGap(of: toggle.id) == 40)
    }

    /// Rows still folding after a row that came back keep their place when
    /// that row leaves without departing.
    @Test func rowsFoldingPastAReturnedRowKeepTheirPlaceWhenItIsReplaced() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        controller.update(ChatListInputs(pieces: earlier + work + [group, reply]))
        layOut(controller)
        layOut(controller)
        let toggle = turnRow(isExpanded: false)
        controller.update(ChatListInputs(pieces: earlier + [toggle, reply], handoffs: [toggle.id: group.id]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.3)
        layOut(controller)
        controller.update(ChatListInputs(pieces: earlier + [work[0], toggle, reply]))
        layOut(controller)
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.35)
        layOut(controller)
        let returned = try #require(controller.layoutFrame(of: "a0/0"))
        let successor = piece("z0/0", content: .markdown(.paragraph("Taken over."), index: 0), topInset: 8)
        controller.update(ChatListInputs(pieces: earlier + [successor, toggle, reply], handoffs: [successor.id: "a0/0"]))
        layOut(controller)
        let taken = try #require(controller.layoutFrame(of: successor.id))
        #expect(abs(taken.minY - returned.minY) < 0.5)
        func expectBelowSuccessor(_ label: String) throws {
            let taken = try #require(controller.layoutFrame(of: successor.id))
            let replyTop = try #require(controller.layoutFrame(of: reply.id)).minY
            for row in work.dropFirst() {
                let frame = try #require(controller.layoutFrame(of: row.id))
                #expect(taken.maxY <= frame.minY + 0.5, "\(label): \(row.id)")
                #expect(frame.maxY <= replyTop + 0.5, "\(label): \(row.id)")
            }
        }
        try expectBelowSuccessor("the handoff")
        let more = piece("r/1", content: .markdown(.paragraph("More."), index: 1))
        controller.update(ChatListInputs(pieces: earlier + [successor, toggle, reply, more]))
        layOut(controller)
        try expectBelowSuccessor("the build after")
    }

    /// A find in open text expands nothing, so the reader's next click on
    /// a collapsed turn still springs it open.
    @Test func aToggleAfterAFindInOpenTextOpensAsARun() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        let open = earlier + [turnRow(isExpanded: true)] + work + [reply]
        controller.update(ChatListInputs(pieces: open))
        layOut(controller)
        layOut(controller)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: false), reply]))
        layOut(controller)
        controller.finishAnimations()
        layOut(controller)

        controller.revealText(0..<4, in: "e29/0", obstructedTop: 0)
        layOut(controller)
        controller.finishAnimations()
        layOut(controller)
        // The test host draws no text, so the line never places itself.
        controller.cancelTextReveal()
        layOut(controller)

        controller.toggle(rowID: turnRow(isExpanded: true).id, turnKey: "u1", isExpanding: true)
        controller.update(ChatListInputs(pieces: open, arrivals: Set(work.map(\.id))))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        #expect(ease.duration >= HomeSectionReveal.expandDuration(count: work.count), "\(ease.duration)")
        controller.runAnimationFrame(at: ease.start)
        #expect(work.allSatisfy { (controller.opacity(of: $0.id) ?? 0) < 0.01 })
    }

    /// Rows still folding after two rows that came back in turn keep their
    /// place below the first when the second leaves without departing.
    @Test func rowsFoldingPastTwoReturnedRowsKeepTheirPlaceWhenTheSecondLeaves() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }

        let earlier = said("e", 30)
        let work = said("a", 5, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        controller.update(ChatListInputs(pieces: earlier + work + [group, reply]))
        layOut(controller)
        layOut(controller)
        let toggle = turnRow(isExpanded: false)
        controller.update(ChatListInputs(pieces: earlier + [toggle, reply], handoffs: [toggle.id: group.id]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a0/0"))
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.3)
        layOut(controller)
        controller.update(ChatListInputs(pieces: earlier + [work[0], toggle, reply]))
        layOut(controller)
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.35)
        layOut(controller)
        controller.update(ChatListInputs(pieces: earlier + [work[0], work[1], toggle, reply]))
        layOut(controller)
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.4)
        layOut(controller)

        let host = try #require(controller.scrollView.superview)
        controller.scrollView.removeFromSuperview()
        controller.update(ChatListInputs(pieces: earlier + [work[0], toggle, reply]))
        host.addSubview(controller.scrollView)
        layOut(controller)
        let first = try #require(controller.layoutFrame(of: "a0/0"))
        let replyTop = try #require(controller.layoutFrame(of: reply.id)).minY
        for row in work.dropFirst(2) {
            let frame = try #require(controller.layoutFrame(of: row.id))
            #expect(first.maxY <= frame.minY + 0.5, "\(row.id)")
            #expect(frame.maxY <= replyTop + 0.5, "\(row.id)")
        }
    }

    /// A jump or find whose target is a row still folding away turns the
    /// whole run back, so no row, the target included, waits at no height.
    @Test(arguments: [false, true]) func aJumpIntoARowStillFoldingWithholdsNothing(find: Bool) throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        let tabID = UUID()
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let commands = ChatListCommands()
        commands.controller = controller

        let earlier = said("e", 10)
        let work = said("a", 60, topInset: 8)
        let reply = piece("r/0", content: .markdown(.paragraph("The reply."), index: 0), topInset: 40)
        let after = said("b", 40)
        controller.update(ChatListInputs(pieces: earlier + work + [group, reply] + after, tabID: tabID))
        layOut(controller)
        layOut(controller)
        controller.scroll(to: .itemOffset("a50/0", distance: -100), animated: false)
        layOut(controller)
        layOut(controller)
        let toggle = turnRow(isExpanded: false)
        controller.update(ChatListInputs(pieces: earlier + [toggle, reply] + after, tabID: tabID, handoffs: [toggle.id: group.id]))
        layOut(controller)
        let ease = try #require(controller.heightEase(of: "a50/0"))
        controller.runAnimationFrame(at: ease.start + ease.duration * 0.6)
        layOut(controller)
        let drawn = work.map(\.id).filter(controller.realizedIDs.contains)
        let target = try #require(drawn.last)

        if find {
            commands.revealMatch(ChatFindMatch(pieceID: target, range: 0..<4), turnKey: "u1", obstructedTop: 0)
        } else {
            commands.reveal(pieceID: target, turnKey: "u1")
        }
        #expect(ChatTurnExpansion.forTab(tabID).overrides["u1"] == true)
        controller.update(ChatListInputs(pieces: earlier + [turnRow(isExpanded: true)] + work + [reply] + after, tabID: tabID))
        layOut(controller)
        #expect(drawn.filter(controller.isWithheld).isEmpty, "of \(drawn.count)")
        #expect(controller.displayHeight(of: target) > 1)
        controller.finishAnimations()
        layOut(controller)
        #expect(work.allSatisfy { controller.displayGap(of: $0.id) == 8 && !controller.isWithheld($0.id) })
    }

    /// A row's own frame, without the room its host keeps for chips.
    private func rowFrame(of id: String, in controller: ChatListController) -> CGRect? {
        controller.hostFrame(of: id)?.insetBy(dx: 0, dy: ChatListItemState.overhang)
    }

    private func turnRow(isExpanded: Bool) -> ChatPiece {
        piece(ChatTurnCollapse.toggleID("u1"), content: .turnToggle(ChatTurnCollapse.Toggle(
            turnKey: "u1", isExpanded: isExpanded, duration: 9
        )), topInset: 40)
    }

    private var group: ChatPiece {
        piece("a9/0/group", content: .turnGroup(ChatTurnCollapse.Group(
            id: "a9/0/group", turnKey: "u1", isExpanded: false,
            first: .init(messageID: "a9", block: 0), last: .init(messageID: "a9", block: 0), duration: 3
        )), topInset: 8)
    }

    private func makeList() -> (ChatListController, NSWindow) {
        let controller = ChatListController()
        controller.foldSpeedOverride = 1
        controller.reducesMotionOverride = false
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
