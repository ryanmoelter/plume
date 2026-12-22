import AppKit
import Testing
@testable import Plume

/// Rows that open or close inside a bubble still on screen fade their text
/// alone, so the bubble's fill stays solid; a bubble arriving whole fades
/// whole.
@MainActor
struct ChatBubbleFadeTests {
    private let dimensions = Dimensions(bodySize: 13)

    @Test func unfoldingFadesOnlyTheText() throws {
        let (controller, window) = makeList()
        defer {
            controller.tearDown()
            window.close()
        }
        let folded = userPieces(expanded: false)
        controller.update(ChatListInputs(pieces: folded))
        layOut(controller)

        let open = userPieces(expanded: true)
        let added = Set(open.map(\.id)).subtracting(folded.map(\.id))
        controller.update(ChatListInputs(pieces: open, arrivals: added))
        layOut(controller)
        let arriving = open.map(\.id).filter { added.contains($0) && controller.realizedIDs.contains($0) }
        try #require(!arriving.isEmpty)
        #expect(arriving.allSatisfy { controller.hostOpacity(of: $0) == 1 && controller.opacity(of: $0) == 0 })

        let ease = try #require(controller.heightEase(of: arriving[0]))
        controller.runAnimationFrame(at: ease.start + ease.duration / 2)
        let opacity = try #require(controller.opacity(of: arriving[0]))
        #expect(opacity > 0 && opacity < 1)
        #expect(controller.hostOpacity(of: arriving[0]) == 1)

        controller.finishAnimations()
        layOut(controller)
        #expect(arriving.allSatisfy { controller.hostOpacity(of: $0) == 1 && controller.opacity(of: $0) == 1 })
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

    private func userPieces(expanded: Bool) -> [ChatPiece] {
        let text = (1...20).map { "Line \($0)." }.joined(separator: "\n\n")
        return ChatPieceSplitter.pieces(
            for: [ChatMessage(id: "u", role: .user, blocks: [.markdown(text)], timestamp: nil)],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedUserMessages: expanded ? ["u"] : [],
            dimensions: dimensions
        )
    }

    private func makeList() -> (ChatListController, NSWindow) {
        let controller = ChatListController()
        controller.foldSpeedOverride = 1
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
