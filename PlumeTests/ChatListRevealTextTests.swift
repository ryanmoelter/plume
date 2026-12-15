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
