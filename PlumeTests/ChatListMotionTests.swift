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

    /// A fold runs on a Home section's clock: every row fades out together,
    /// then the space closes toward the summary row with the rows held
    /// against it. Opening opens the space from the row, and each row fades
    /// in once the opening is halfway through it, nearest first.
    @Test(arguments: [ChatFoldRun.Edge.above, .below]) func aFoldFadesThenCloses(edge: ChatFoldRun.Edge) {
        let rows = ["a", "b", "c"].map { ChatFoldRun.Row(id: $0, gap: 0, height: 40) }
        let open = ChatFoldRun.Frame(height: 40, contentTop: 0, opacity: 1)
        var run = ChatFoldRun(edge: edge, isOpening: false, rows: rows, count: 3, drawn: [open, open, open])
        let fade = HomeSectionReveal.collapseFadeDuration
        #expect(abs(run.duration - fade - HomeSectionReveal.collapseDuration(count: 3)) < 0.0001)
        func frames(at time: TimeInterval) -> [ChatFoldRun.Frame] {
            run.elapsed = CGFloat(time / run.duration)
            return edge == .above ? run.frames : run.frames.reversed()
        }
        let fading = frames(at: fade / 2)
        #expect(fading.map(\.height) == [40, 40, 40])
        #expect(fading.allSatisfy { $0.opacity == fading[0].opacity && $0.opacity > 0 && $0.opacity < 1 })
        let closing = frames(at: fade + HomeSectionReveal.collapseDuration(count: 3) / 3)
        #expect(closing.allSatisfy { $0.opacity == 0 })
        // Nearest the summary row first in the list, so the far end goes first.
        #expect(closing[0].height == 40 && closing[2].height < 40)
        #expect(frames(at: run.duration).allSatisfy { $0.height == 0 })

        let shut = ChatFoldRun.Frame(height: 0, contentTop: 0, opacity: 0)
        var opening = ChatFoldRun(edge: edge, isOpening: true, rows: rows, count: 3, drawn: [shut, shut, shut])
        #expect(opening.edge == .above)
        #expect(opening.duration > HomeSectionReveal.expandDuration(count: 3))
        opening.elapsed = CGFloat(HomeSectionReveal.expandDuration(count: 3) / 2 / opening.duration)
        let midway = opening.frames
        #expect(midway[0].height == 40 && midway[2].height < 40)
        #expect(midway[0].opacity > midway[1].opacity && midway[1].opacity >= midway[2].opacity)
        opening.elapsed = 1
        #expect(opening.frames == Array(repeating: open, count: 3))
    }

    /// Dropping a row from a run mid-fold leaves every other row drawn as
    /// it was: its height, its place in the fade and where its content sits.
    @Test(arguments: [
        (true, ChatFoldRun.Edge.above, 0), (true, .above, 2), (false, .above, 1), (false, .below, 0), (false, .below, 3),
    ]) func droppingARowMidFoldMovesNoOther(isOpening: Bool, edge: ChatFoldRun.Edge, dropped: Int) {
        let rows = ["a", "b", "c", "d"].map { ChatFoldRun.Row(id: $0, gap: 8, height: 40) }
        let open = ChatFoldRun.Frame(height: 48, contentTop: 8, opacity: 1)
        let shut = ChatFoldRun.Frame(height: 0, contentTop: 0, opacity: 0)
        var run = ChatFoldRun(
            edge: edge, isOpening: isOpening, rows: rows, count: 4, drawn: Array(repeating: isOpening ? shut : open, count: 4)
        )
        run.elapsed = isOpening ? 0.3 : 0.55
        var expected = run.frames
        let partial = expected.filter { $0.height > 0.5 && $0.height < 47.5 }
        #expect(!partial.isEmpty)
        run.reshape { $0.remove(at: dropped) }
        expected.remove(at: dropped)
        for (frame, was) in zip(run.frames, expected) {
            #expect(abs(frame.height - was.height) < 0.01)
            #expect(abs(frame.contentTop - was.contentTop) < 0.01)
            #expect(abs(frame.opacity - was.opacity) < 0.01)
        }
        run.elapsed = 1
        #expect(run.frames.allSatisfy { $0.height == (isOpening ? 48 : 0) })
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
