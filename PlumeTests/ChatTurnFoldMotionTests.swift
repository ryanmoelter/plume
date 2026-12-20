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
