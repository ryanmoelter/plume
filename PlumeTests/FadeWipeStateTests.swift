import Foundation
import Testing
@testable import Plume

/// A wipe draws the old and new text at once until it finishes. Changes that
/// land mid-wipe only retarget it, so it always settles on the latest text,
/// and a completion from a retired wipe changes nothing.
@MainActor
struct FadeWipeStateTests {
    @Test func aChangeWipesFromTheOldTextToTheNew() {
        var wipe = FadeWipeState("Old")
        #expect(wipe.retarget("New") == .wipe)
        #expect(wipe.outgoing == "Old")
        #expect(wipe.shown == "New")
        #expect(wipe.finish() == .none)
        #expect(wipe.outgoing == nil)
        #expect(wipe.phase == .idle)
    }

    @Test func theSameTextStartsNothing() {
        var wipe = FadeWipeState("Same")
        #expect(wipe.retarget("Same") == .none)
        #expect(wipe.phase == .idle)
        #expect(wipe.outgoing == nil)
    }

    @Test func changesMidWipeRunOneMoreWipeToTheLatest() {
        var wipe = FadeWipeState("A")
        _ = wipe.retarget("B")
        #expect(wipe.retarget("C") == .none)
        #expect(wipe.retarget("D") == .none)
        #expect(wipe.shown == "B")
        #expect(wipe.finish() == .wipe)
        #expect(wipe.outgoing == "B")
        #expect(wipe.shown == "D")
        #expect(wipe.finish() == .none)
        #expect(wipe.phase == .idle)
    }

    @Test func changingBackMidWipeWipesBackToTheOriginal() {
        var wipe = FadeWipeState("A")
        _ = wipe.retarget("B")
        _ = wipe.retarget("A")
        #expect(wipe.finish() == .wipe)
        #expect(wipe.outgoing == "B")
        #expect(wipe.shown == "A")
    }

    @Test func settlingDropsTheWipeInFlight() {
        var wipe = FadeWipeState("A")
        _ = wipe.retarget("B")
        wipe.settle(on: "C")
        #expect(wipe.shown == "C")
        #expect(wipe.outgoing == nil)
        #expect(wipe.finish() == .none)
    }

    @Test func aCompletionFromASettledWipeChangesNothing() {
        var wipe = FadeWipeState("A")
        _ = wipe.retarget("B")
        let stale = wipe.step
        wipe.settle(on: "B")
        _ = wipe.retarget("C")
        #expect(wipe.stepFinished(stale) == .none)
        #expect(wipe.phase == .wiping)
        #expect(wipe.outgoing == "B")
        #expect(wipe.shown == "C")
    }

    @Test func aCompletionFromAnEarlierWipeChangesNothing() {
        var wipe = FadeWipeState("A")
        _ = wipe.retarget("B")
        let first = wipe.step
        _ = wipe.retarget("C")
        _ = wipe.finish()
        #expect(wipe.stepFinished(first) == .none)
        #expect(wipe.outgoing == "B")
        #expect(wipe.shown == "C")
    }
}

private extension FadeWipeState {
    mutating func finish() -> Step {
        stepFinished(step)
    }
}

/// In `.follows`, the wipe starts with the old text whole and the new one
/// hidden, ends with the new text whole and the old one gone, and never lets
/// the two overlap on the way.
@MainActor
struct FadeWipeEdgesTests {
    private let softness = FadeWipeEdges.softness

    @Test(arguments: [(240.0, 90.0), (90.0, 240.0), (200.0, 200.0)])
    func followingWidthsStartWithTheOldTextAndEndWithTheNew(old: CGFloat, new: CGFloat) throws {
        let start = FadeWipeEdges(progress: 0, mode: .follows, outgoingWidth: old, incomingWidth: new)
        #expect(start.lead + softness <= 0)
        #expect(try #require(start.end) - softness >= old)
        #expect(start.trail <= 0)

        let end = FadeWipeEdges(progress: 1, mode: .follows, outgoingWidth: old, incomingWidth: new)
        #expect(end.trail - softness >= new)
        #expect(end.lead >= min(old, try #require(end.end)))
        #expect(end.width == new)
    }

    @Test(arguments: [(240.0, 90.0), (90.0, 240.0)])
    func theOldTextStaysAGapAheadOfTheNew(old: CGFloat, new: CGFloat) {
        for step in 0...20 {
            let edges = FadeWipeEdges(progress: CGFloat(step) / 20, mode: .follows, outgoingWidth: old, incomingWidth: new)
            #expect(edges.lead - edges.trail >= FadeWipeEdges.gap)
        }
    }

    /// Neither text finishes early, so a shorter new text never sits whole
    /// beside the old one's tail.
    @Test func aShorterNewTextClearsTheOldOneWhenItFinishes() {
        let midway = FadeWipeEdges(progress: 0.8, mode: .follows, outgoingWidth: 240, incomingWidth: 90)
        #expect(midway.trail - softness < 90)
        #expect(midway.lead < 240)
    }

    /// Whatever follows the wipe sits right after the text on screen: never
    /// past both texts' visible ends, and never over the new one.
    @Test(arguments: [(240.0, 90.0), (90.0, 240.0), (200.0, 210.0)])
    func theWidthHugsTheTextOnScreen(old: CGFloat, new: CGFloat) throws {
        var previous = old
        for step in 0...40 {
            let edges = FadeWipeEdges(progress: CGFloat(step) / 40, mode: .follows, outgoingWidth: old, incomingWidth: new)
            let width = try #require(edges.width)
            #expect(width >= min(max(edges.trail, 0), new))
            #expect(width <= max(old, min(max(edges.trail, 0), new)))
            #expect(new > old ? width >= previous : width <= previous)
            previous = width
        }
    }

    @Test func theWidestWidthKeepsTheOldTextWhole() {
        let edges = FadeWipeEdges(progress: 0.5, mode: .widest, outgoingWidth: 240, incomingWidth: 90)
        #expect(edges.end == nil)
        #expect(edges.lead - edges.trail == FadeWipeEdges.gap)
    }
}
