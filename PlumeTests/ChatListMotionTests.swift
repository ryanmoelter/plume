import Foundation
import SwiftUI
import Testing
@testable import Plume

/// Which pieces grow into place when the chat list rebuilds: the ones that
/// were not there before, and none at all on a first build; and which
/// height changes ease, which is any of a point or more; and how long a
/// fold takes.
@MainActor
struct ChatListMotionTests {
    private func arrivals(previous: [String], current: [String]) -> Set<String> {
        ChatListMotion.arrivals(previous: previous, current: current)
    }

    @Test func namesOnlyTheIDsThatWereNotThereBefore() {
        #expect(arrivals(previous: ["a", "b"], current: ["a", "b", "c"]) == ["c"])
    }

    @Test func aPieceLeavingBringsNoArrivals() {
        #expect(arrivals(previous: ["a", "b", "c"], current: ["a", "c"]).isEmpty)
    }

    @Test func reorderingAloneBringsNoArrivals() {
        #expect(arrivals(previous: ["a", "b"], current: ["b", "a"]).isEmpty)
    }

    @Test func aReplacedPieceCountsAsAnArrival() {
        #expect(arrivals(previous: ["a", "b"], current: ["a", "c"]) == ["c"])
    }

    @Test func theFirstBuildGrowsNothing() {
        #expect(arrivals(previous: [], current: ["a", "b", "c"]).isEmpty)
    }

    @Test func aChangeOfAPointOrMoreEases() {
        #expect(ChatListMotion.easesHeightChange(from: 100, to: 101))
        #expect(ChatListMotion.easesHeightChange(from: 100, to: 40))
    }

    @Test func aChangeUnderAPointSnaps() {
        #expect(!ChatListMotion.easesHeightChange(from: 100, to: 100.4))
        #expect(!ChatListMotion.easesHeightChange(from: 100, to: 99.01))
        #expect(!ChatListMotion.easesHeightChange(from: 100, to: 100))
    }

    /// 0.3 s plus 0.015 s per square-root point, capped at 0.75 s: a row
    /// of 100 pt adds 0.15 s, and 900 pt reaches the cap.
    @Test func aFoldTakesLongerForMoreHeightButNeverDrags() {
        #expect(ChatListMotion.foldDuration(height: 0) == 0.3)
        #expect(abs(ChatListMotion.foldDuration(height: 100) - 0.45) < 0.0001)
        #expect(abs(ChatListMotion.foldDuration(height: 400) - 0.6) < 0.0001)
        #expect(abs(ChatListMotion.foldDuration(height: 900) - 0.75) < 0.0001)
        #expect(ChatListMotion.foldDuration(height: 5_000) == 0.75)
        #expect(ChatListMotion.foldDuration(height: -10) == 0.3)
    }

    /// `fade` empties the run before it closes any of it, the row nearest the
    /// summary row last; `gather` fades and closes every row together.
    @Test(arguments: [ChatFoldRun.Edge.above, .below]) func onlyTheFadingStylesFade(edge: ChatFoldRun.Edge) {
        func frames(_ style: ChatFoldStyle, at elapsed: CGFloat) -> [ChatFoldRun.Frame] {
            let rows = ["a", "b", "c"].map { ChatFoldRun.Row(id: $0, gap: 0, height: 40) }
            let open = ChatFoldRun.Frame(height: 40, contentTop: 0, opacity: 1)
            var run = ChatFoldRun(
                style: style, edge: edge, isOpening: false, rows: rows, start: 0, drawn: [open, open, open]
            )
            run.elapsed = elapsed
            return edge == .above ? run.frames : run.frames.reversed()
        }
        let fading = frames(.fade, at: 0.2)
        #expect(fading.map(\.height) == [40, 40, 40])
        #expect(fading[0].opacity > fading[1].opacity && fading[1].opacity > fading[2].opacity)
        #expect(frames(.fade, at: 0.36).allSatisfy { $0.opacity == 0 })
        #expect(frames(.gather, at: 0.5) == Array(repeating: frames(.gather, at: 0.5)[0], count: 3))
        #expect(frames(.gather, at: 0.5)[0].opacity == 0.5)
        #expect(frames(.slide, at: 0.5).map(\.height) == [0, 20, 40])
        #expect(frames(.slide, at: 0.5).allSatisfy { $0.opacity == 1 })
    }

    /// A row closed to zero clips everything; one that isn't folding keeps
    /// its overhang for chips.
    @Test func aClosedFoldingRowDrawsNothing() {
        let closed = CGRect(x: 0, y: 0, width: 300, height: 0)
        #expect(OverflowClip(allowsOverflow: false, overhang: 0).path(in: closed).boundingRect.height == 0)
        #expect(OverflowClip(allowsOverflow: false).path(in: closed).boundingRect.height == 2 * ChatListItemState.overhang)
    }

    /// The turn's last group hands off to the turn's row as the turn folds
    /// at its end, and the pair is never carried to a later build.
    @Test func theLastGroupHandsOffToTheTurnRow() {
        func group(_ message: String) -> ChatPiece {
            let place = ChatTurnCollapse.GroupPlace(messageID: message, block: 1)
            let group = ChatTurnCollapse.Group(
                id: ChatTurnCollapse.Group.id(messageID: message, block: 1), turnKey: "u1",
                isExpanded: false, first: place, last: place
            )
            return ChatPiece(id: group.id, messageID: message, role: .assistant, content: .turnGroup(group), wash: .none)
        }
        func text(_ id: String) -> ChatPiece {
            ChatPiece(id: id, messageID: id, role: .assistant, content: .markdown(.paragraph(id), index: 0), wash: .none)
        }
        let toggle = ChatPiece(
            id: ChatTurnCollapse.toggleID("u1"), messageID: "a1", role: .assistant,
            content: .turnToggle(ChatTurnCollapse.Toggle(turnKey: "u1", isExpanded: false)), wash: .none
        )
        let previous = [text("a1/0"), group("a1"), text("a2/0"), group("a2"), text("reply")]
        let current = [toggle, text("reply")]
        let handoffs = ChatListMotion.handoffs(previous: previous, current: current) { _ in nil }
        #expect(handoffs == [toggle.id: group("a2").id])
        #expect(ChatListMotion.handoffs([:], carrying: handoffs, current: current.map(\.id)).isEmpty)
    }
}
