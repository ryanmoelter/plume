import AppKit
import Testing
@testable import Plume

/// Revealing a find match with motion off lands anchored, and a later
/// rebuild leaves it there while the match's line waits to lay out; a match
/// at the end of the transcript lands following the bottom.
@MainActor
struct ChatListRevealTextTests {
    private let tabID = UUID()

    @Test func anUnanimatedRevealFinishesItsFollowUp() async throws {
        let (controller, window) = makeList()
        defer { close(controller, window) }

        controller.revealText(0..<4, in: "m/10", obstructedTop: 60)
        layOut(controller)
        await drainMainQueue()
        layOut(controller)

        let landed = controller.readingPosition
        guard case .anchor = landed else {
            Issue.record("Revealed far above the bottom, the reader should be anchored, not \(landed)")
            return
        }
        controller.update(ChatListInputs(pieces: pieces(count: 81), tabID: tabID, animate: false))
        layOut(controller)
        await drainMainQueue()
        #expect(controller.readingPosition == landed)
    }

    @Test func aMatchAtTheBottomLandsFollowing() async throws {
        let (controller, window) = makeList()
        defer { close(controller, window) }
        controller.scroll(to: .offset(0), animated: false)
        layOut(controller)
        #expect(controller.readingPosition != .bottom)

        controller.revealText(0..<4, in: "m/79", obstructedTop: 60)
        layOut(controller)
        await drainMainQueue()
        layOut(controller)

        #expect(controller.readingPosition == .bottom)
    }

    private func makeList() -> (ChatListController, NSWindow) {
        let controller = ChatListController()
        controller.readingPositions = ChatReadingPositions()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = controller.scrollView
        controller.update(ChatListInputs(pieces: pieces(count: 80), tabID: tabID, animate: false))
        layOut(controller)
        return (controller, window)
    }

    private func close(_ controller: ChatListController, _ window: NSWindow) {
        controller.tearDown()
        window.close()
    }

    private func pieces(count: Int) -> [ChatPiece] {
        (0..<count).map { index in
            let text = "Heading \(index) " + String(repeating: "long enough to wrap several times ", count: 6)
            return ChatPiece(
                id: "m/\(index)",
                messageID: "m",
                role: .assistant,
                content: .markdown(.heading(level: 2, text: text), index: index),
                wash: .none
            )
        }
    }

    private func layOut(_ controller: ChatListController) {
        for _ in 0..<2 {
            controller.documentView.needsLayout = true
            controller.documentView.layoutSubtreeIfNeeded()
        }
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

/// A 600 pt viewport with 60 pt covered at the top and 90 at the foot leaves
/// a 450 pt band, whose middle third runs 210...360 below the viewport's top.
@MainActor
struct ChatTextRevealPlacementTests {
    private let placement = ChatTextRevealPlacement(viewportHeight: 600, top: 60, bottom: 90)

    @Test func aLineInTheMiddleThirdStaysPut() {
        #expect(placement.offset(placing: 1210, 1230, from: 1000) == nil)
        #expect(placement.offset(placing: 1340, 1360, from: 1000) == nil)
    }

    @Test func aLineBelowLandsOnTheThirdsLowerEdge() {
        #expect(placement.offset(placing: 1500, 1520, from: 1000) == CGFloat(1520 - 360))
        // Past the composer, out of sight.
        #expect(placement.offset(placing: 2000, 2020, from: 1000) == CGFloat(2020 - 360))
    }

    @Test func aLineAboveLandsOnTheThirdsUpperEdge() {
        #expect(placement.offset(placing: 1100, 1120, from: 1000) == CGFloat(1100 - 210))
        // Under the find bar.
        #expect(placement.offset(placing: 1020, 1040, from: 1000) == CGFloat(1020 - 210))
        #expect(placement.offset(placing: 400, 420, from: 1000) == CGFloat(400 - 210))
    }

    /// The line sits where the scroll to its piece left it, near the band's
    /// top, which the shortest way would read as a line above.
    @Test func aLineOfUnknownPlaceLandsOnTheEdgeTheStepComesFrom() {
        #expect(placement.offset(placing: 1100, 1120, stepping: .forward) == CGFloat(1120 - 360))
        #expect(placement.offset(placing: 1100, 1120, stepping: .backward) == CGFloat(1100 - 210))
    }
}
