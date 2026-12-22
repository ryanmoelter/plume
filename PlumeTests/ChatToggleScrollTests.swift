import CoreGraphics
import Testing
@testable import Plume

/// Opening a turn's row or group keeps it and what it opened in view:
/// the list scrolls only as far as it must, never past the row, and an
/// item taller than the viewport shows from its row down. What it covers
/// is the run it brought, or for a turn's row the whole turn, and it ends
/// at the bottom when only the working indicator follows it.
@MainActor
struct ChatToggleScrollTests {
    private func distance(current: CGFloat, height: CGFloat) -> CGFloat {
        ChatToggleScroll.distance(current: current, itemHeight: height, viewport: 600, leadingInset: 20, trailingInset: 100)
    }

    @Test func anItemThatFitsStaysPut() {
        #expect(distance(current: -200, height: 300) == -200)
    }

    @Test func anItemRunningPastTheBottomScrollsUpOnlyThatFar() {
        // Its end sits at 400 + 300 = 700 below the viewport's top; 500 shows.
        #expect(distance(current: -400, height: 300) == -200)
    }

    @Test func anItemTallerThanTheViewportShowsFromItsRow() {
        #expect(distance(current: -400, height: 900) == -20)
    }

    @Test func aRowUnderTheTopInsetComesDownIntoView() {
        #expect(distance(current: 0, height: 50) == -20)
    }

    private func piece(_ id: String, turn: String? = "u1", content: ChatPiece.Content = .markdown(.paragraph("x"), index: 0)) -> ChatPiece {
        var piece = ChatPiece(id: id, messageID: id, role: .assistant, content: content, wash: .none)
        piece.turnKey = turn
        return piece
    }

    @Test func aGroupCoversTheRunItBrought() {
        let pieces = [piece("g"), piece("s1"), piece("s2"), piece("text"), piece("g2")]
        let end = ChatToggleScroll.itemEnd(after: 0, in: pieces, turnKey: nil, previousIDs: ["g", "text", "g2"])
        #expect(end == 2)
        #expect(!ChatToggleScroll.endsAtBottom(end, in: pieces))
    }

    @Test func aTurnsRowCoversTheWholeTurn() {
        let pieces = [piece("u1/turn"), piece("w1"), piece("reply"), piece("u2", turn: nil)]
        let end = ChatToggleScroll.itemEnd(after: 0, in: pieces, turnKey: "u1", previousIDs: ["u1/turn", "reply", "u2"])
        #expect(end == 2)
        #expect(!ChatToggleScroll.endsAtBottom(end, in: pieces))
    }

    @Test func onlyTheWorkingIndicatorAfterItIsTheBottom() {
        let pieces = [piece("g"), piece("s1"), piece("working", turn: nil, content: .working)]
        let end = ChatToggleScroll.itemEnd(after: 0, in: pieces, turnKey: nil, previousIDs: ["g", "working"])
        #expect(end == 1)
        #expect(ChatToggleScroll.endsAtBottom(end, in: pieces))
        #expect(ChatToggleScroll.endsAtBottom(0, in: [piece("g")]))
    }
}
