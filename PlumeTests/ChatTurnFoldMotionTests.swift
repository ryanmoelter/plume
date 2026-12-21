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

    private func piece(_ id: String, content: ChatPiece.Content) -> ChatPiece {
        var piece = ChatPiece(id: id, messageID: id, role: .assistant, content: content, wash: .none)
        piece.turnKey = "u1"
        return piece
    }

    private func layOut(_ controller: ChatListController) {
        for _ in 0..<2 {
            controller.documentView.needsLayout = true
            controller.documentView.layoutSubtreeIfNeeded()
        }
    }
}
