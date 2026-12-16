import Foundation
import Testing
@testable import Plume

/// A tab switch animates only the panes whose shown tab changed, entering
/// from the side of the strip the picked tab sits on; a newer switch always
/// supersedes an older one.
@MainActor
struct SwitchTransitionTests {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    @Test func pickingATabToTheRightEntersFromTrailing() {
        let switches = TabSwitchPlan.paneSwitches(before: [a], after: [c], order: [a, b, c])
        #expect(switches == [PaneSwitch(pane: 0, outgoingTabID: a, incomingTabID: c, direction: .fromTrailing)])
    }

    @Test func pickingATabToTheLeftEntersFromLeading() {
        let switches = TabSwitchPlan.paneSwitches(before: [c], after: [a], order: [a, b, c])
        #expect(switches.map(\.direction) == [.fromLeading])
    }

    @Test func onlyThePaneWhoseTabChangedSwitches() {
        let switches = TabSwitchPlan.paneSwitches(before: [a, c], after: [a, d], order: [a, b, c, d])
        #expect(switches == [PaneSwitch(pane: 1, outgoingTabID: c, incomingTabID: d, direction: .fromTrailing)])
    }

    @Test func focusingTheOtherPaneSwitchesNothing() {
        #expect(TabSwitchPlan.paneSwitches(before: [a, c], after: [a, c], order: [a, b, c, d]).isEmpty)
    }

    @Test func openingOrClosingASplitSwitchesNothing() {
        #expect(TabSwitchPlan.paneSwitches(before: [a], after: [a, c], order: [a, b, c]).isEmpty)
        #expect(TabSwitchPlan.paneSwitches(before: [a, c], after: [a], order: [a, b, c]).isEmpty)
    }

    @Test func aTabMissingFromTheOrderHasNoDirection() {
        let switches = TabSwitchPlan.paneSwitches(before: [d], after: [a], order: [a, b, c])
        #expect(switches.map(\.direction) == [TabSwitchDirection.none])
    }

    @Test func theLatestSwitchWins() {
        var ledger = SwitchTransitionLedger()
        let first = ledger.begin()
        let second = ledger.begin()
        #expect(!ledger.isCurrent(first))
        #expect(ledger.isCurrent(second))
    }
}
