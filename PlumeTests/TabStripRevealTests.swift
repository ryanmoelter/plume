import Foundation
import Testing
@testable import Plume

/// A parent P with children A and B, then a loose tab Z. Expanding P shows A
/// and B in strip order; collapsing it hides them. A chip fades in only once
/// the opening has passed its whole slot, so a later chip starts later.
@MainActor
struct TabStripRevealTests {
    private let p = UUID(), a = UUID(), b = UUID(), z = UUID()

    private func grouping(collapsed: Bool) -> TabStripGrouping {
        TabStripGrouping([
            .init(id: p, parentID: nil, childrenCollapsed: collapsed),
            .init(id: a, parentID: p),
            .init(id: b, parentID: p),
            .init(id: z, parentID: nil),
        ])
    }

    @Test func expandingShowsTheChildrenInStripOrder() {
        #expect(TabStripReveal.shown(from: grouping(collapsed: true), to: grouping(collapsed: false)) == [a, b])
        #expect(TabStripReveal.hidden(from: grouping(collapsed: true), to: grouping(collapsed: false)).isEmpty)
    }

    @Test func collapsingHidesTheChildrenInStripOrder() {
        #expect(TabStripReveal.hidden(from: grouping(collapsed: false), to: grouping(collapsed: true)) == [a, b])
        #expect(TabStripReveal.shown(from: grouping(collapsed: false), to: grouping(collapsed: true)).isEmpty)
    }

    @Test func laterChipsFadeInLater() {
        let first = TabStripReveal.chipDelay(index: 0, count: 2)
        let second = TabStripReveal.chipDelay(index: 1, count: 2)
        #expect(first > 0)
        #expect(second > first)
        #expect(second <= HomeSectionReveal.expandDuration(count: 2) * SwitchTransitionStyle.slowFactor)
    }

    @Test func aChipWaitsUntilTheOpeningHasPassedIt() {
        for index in 0..<3 {
            #expect(TabStripReveal.chipDelay(index: index, count: 3) > HomeSectionReveal.rowDelay(index: index, count: 3))
        }
    }
}
