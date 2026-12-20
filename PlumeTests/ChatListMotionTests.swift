import Foundation
import Testing
@testable import Plume

/// Which pieces grow into place when the chat list rebuilds: the ones that
/// were not there before, and none at all on a first build; and which
/// height changes ease, which is any of a point or more; and how long a
/// fold takes and how its rows fade as they close up.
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

    @Test func aFoldingRowStaysReadableThroughHalfItsCloseUp() {
        #expect(ChatListMotion.foldOpacity(progress: 0) == 1)
        #expect(ChatListMotion.foldOpacity(progress: 0.5) == 1)
        #expect(ChatListMotion.foldOpacity(progress: 0.75) == 0.75)
        #expect(ChatListMotion.foldOpacity(progress: 1) == 0)
    }
}
