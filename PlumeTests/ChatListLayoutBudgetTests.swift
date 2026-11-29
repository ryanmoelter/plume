import AppKit
import Testing
@testable import Plume

/// Layout passes past the per-turn budget wait for the next run-loop turn, where the list lays out again.
@MainActor
struct ChatListLayoutBudgetTests {
    private let viewportHeight: CGFloat = 600

    @Test func passesPastTheBudgetWaitForTheNextTurn() async throws {
        let (controller, window) = makeList(width: 400)
        defer { close(controller, window) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.passesThisTurn == 0)
        let passesBefore = controller.passesRun

        let extra = 10
        for _ in 0..<(ChatListController.passBudgetPerTurn + extra) {
            controller.documentView.needsLayout = true
            controller.documentView.layoutSubtreeIfNeeded()
        }
        #expect(controller.passesThisTurn == ChatListController.passBudgetPerTurn + extra)
        #expect(controller.passesRun == passesBefore + ChatListController.passBudgetPerTurn)

        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.passesThisTurn == 0)

        // The window's display cycle runs the follow-up pass in some turns and not others.
        controller.documentView.layoutSubtreeIfNeeded()
        #expect(controller.passesRun == passesBefore + ChatListController.passBudgetPerTurn + 1)
    }

    /// Scrolled to the top, with enough rows below that the bottom is out of
    /// the realized window.
    private func makeList(width: CGFloat) -> (ChatListController, NSWindow) {
        let controller = ChatListController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: viewportHeight),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = controller.scrollView
        let pieces = (0..<200).map { index in
            ChatPiece(
                id: "m/\(index)", messageID: "m", role: .assistant,
                content: .markdown(.paragraph("Paragraph \(index) of a reply long enough to wrap onto a second line in a narrow list."), index: index),
                wash: .none
            )
        }
        controller.update(ChatListInputs(pieces: pieces, animate: false))
        layOut(controller)
        let clip = controller.scrollView.contentView
        clip.scroll(to: .zero)
        controller.scrollView.reflectScrolledClipView(clip)
        layOut(controller)
        return (controller, window)
    }

    private func close(_ controller: ChatListController, _ window: NSWindow) {
        controller.tearDown()
        window.close()
    }

    /// An offscreen window's display cycle doesn't reliably lay it out.
    private func layOut(_ controller: ChatListController) {
        for _ in 0..<2 {
            controller.documentView.needsLayout = true
            controller.documentView.layoutSubtreeIfNeeded()
        }
    }
}
