import CoreGraphics
import Testing

@testable import Plume

/// The strip stagger starts each chip's fade a step after its neighbor's, in
/// the given direction, and squeezes the steps so a long strip takes no
/// longer than a short one. New chips arrive near the end of the old chips'
/// departure, never before the new strip commits. Only chips in the strip's
/// band take part, and the background patch comes from a column clear of
/// every chip.
@MainActor
struct StripStaggerTests {
    private let chips = [
        CGRect(x: 8, y: 6, width: 100, height: 23),
        CGRect(x: 114, y: 6, width: 100, height: 23),
        CGRect(x: 220, y: 6, width: 100, height: 23),
    ]

    @Test func leftToRightDelaysFollowTheChipsOrder() {
        let delays = StripStagger.delays(of: chips, order: .leftToRight, step: 0.02, maxSpread: 1)
        #expect(delays == [0, 0.02, 0.04])
    }

    @Test func rightToLeftStartsWithTheLastChip() {
        let delays = StripStagger.delays(of: chips, order: .rightToLeft, step: 0.02, maxSpread: 1)
        #expect(delays == [0.04, 0.02, 0])
    }

    @Test func delaysFollowPositionNotArrayOrder() {
        let shuffled = [chips[2], chips[0], chips[1]]
        let delays = StripStagger.delays(of: shuffled, order: .leftToRight, step: 0.02, maxSpread: 1)
        #expect(delays == [0.04, 0, 0.02])
    }

    @Test func manyChipsShareTheMaximumSpread() {
        let many = (0..<7).map { CGRect(x: CGFloat($0) * 50, y: 0, width: 40, height: 20) }
        let delays = StripStagger.delays(of: many, order: .leftToRight, step: 0.02, maxSpread: 0.06)
        #expect(abs((delays.max() ?? 0) - 0.06) < 1e-9)
        #expect(abs(delays[1] - 0.01) < 1e-9)
    }

    @Test func aSingleChipStartsAtOnce() {
        #expect(StripStagger.delays(of: [chips[0]], order: .rightToLeft) == [0])
        #expect(StripStagger.delays(of: [], order: .rightToLeft).isEmpty)
    }

    @Test func arrivalOverlapsTheEndOfTheDeparture() {
        let start = StripStagger.arrivalStart(committedAt: 0.05, departureEndsAt: 0.14, overlap: 0.04)
        #expect(abs(start - 0.10) < 1e-9)
    }

    @Test func arrivalNeverPrecedesTheCommit() {
        let start = StripStagger.arrivalStart(committedAt: 0.2, departureEndsAt: 0.14, overlap: 0.04)
        #expect(start == 0.2)
    }

    @Test func chipsOutsideTheBandAreDroppedAndOverhangsClipped() {
        let band = CGRect(x: 0, y: 0, width: 300, height: 36)
        let frames = [chips[0], chips[2], CGRect(x: 10, y: 100, width: 50, height: 20)]
        let inBand = StripStagger.chips(frames, in: band)
        #expect(inBand == [chips[0], CGRect(x: 220, y: 6, width: 80, height: 23)])
    }

    @Test func theBlankColumnSitsAtTheTrailingEdge() {
        let band = CGRect(x: 0, y: 0, width: 400, height: 36)
        #expect(StripStagger.blankColumn(in: band, avoiding: chips) == CGRect(x: 397, y: 0, width: 1, height: 36))
    }

    @Test func noBlankColumnWhenAChipReachesTheEdge() {
        let band = CGRect(x: 0, y: 0, width: 320, height: 36)
        #expect(StripStagger.blankColumn(in: band, avoiding: chips) == nil)
    }

    @Test func globalFramesHangFromTheWindowTop() {
        let global = CGRect(x: 229, y: 58, width: 231, height: 23)
        let flipped = StripStagger.contentRect(fromGlobal: global, titleInset: 0, leftInset: 0, contentHeight: 900, isFlipped: true)
        #expect(flipped == global)
        let inset = StripStagger.contentRect(fromGlobal: global, titleInset: 28, leftInset: 0, contentHeight: 872, isFlipped: true)
        #expect(inset == CGRect(x: 229, y: 30, width: 231, height: 23))
        let unflipped = StripStagger.contentRect(fromGlobal: global, titleInset: 0, leftInset: 0, contentHeight: 900, isFlipped: false)
        #expect(unflipped == CGRect(x: 229, y: 819, width: 231, height: 23))
    }
}
