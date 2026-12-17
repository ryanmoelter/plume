import Foundation
import Testing
@testable import Plume

/// A morph grows the strip from 100 pt to 300 pt. A chip inside the old width
/// shows at once; one further out waits until the spring's width reaches it.
@MainActor
struct TabStripMorphTests {
    private let duration = 0.4

    @Test func chipInsideOldWidthShowsAtOnce() {
        #expect(TabStripMorph.chipDelay(chipMidX: 80, from: 100, to: 300, duration: duration) == 0)
    }

    @Test func shrinkingStripShowsEveryChipAtOnce() {
        #expect(TabStripMorph.chipDelay(chipMidX: 250, from: 300, to: 100, duration: duration) == 0)
    }

    @Test func fartherChipWaitsLonger() {
        let near = TabStripMorph.chipDelay(chipMidX: 150, from: 100, to: 300, duration: duration)
        let far = TabStripMorph.chipDelay(chipMidX: 280, from: 100, to: 300, duration: duration)
        #expect(near > 0)
        #expect(far > near)
        #expect(far <= duration)
    }

    @Test func delayMatchesHomeSpring() {
        let delay = TabStripMorph.chipDelay(chipMidX: 200, from: 100, to: 300, duration: duration)
        #expect(abs(delay - HomeSectionReveal.time(reaching: 0.5, duration: duration)) < 0.0001)
    }
}
