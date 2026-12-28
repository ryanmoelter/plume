import Foundation
import Testing
@testable import Plume

@MainActor
struct TabVisibilityTests {
    @Test(arguments: [0, 1])
    func maximizingKeepsTheOriginalPaneIndexAndFillsTheDetail(_ pane: Int) {
        let tabs = [UUID(), UUID()]
        let split = SplitLayout(paneCount: 2, fraction: 0.35, width: 900, minimumPaneWidth: 200)
        let layout = split.maximizing(pane)

        #expect(layout.visiblePanes == [pane])
        #expect(layout.pane(pane) == SplitLayout.Pane(x: 0, width: 900))
        #expect(layout.pane(1 - pane) == split.pane(1 - pane))
        #expect(layout.dividerX == nil)
        #expect(TabVisibility.onScreen(tabs, maximizedPane: pane) == [tabs[pane]])
        #expect(TabVisibility.onScreen(tabs, maximizedPane: nil) == tabs)
    }

    @Test func onlyTheSelectedTabIsOnScreenWithoutASplit() {
        let (selected, other) = (UUID(), UUID())

        #expect(TabVisibility.isOnScreen(tabID: selected, paneTabIDs: [selected]))
        #expect(!TabVisibility.isOnScreen(tabID: other, paneTabIDs: [selected]))
    }

    @Test func noTabIsOnScreenWithoutASelection() {
        #expect(!TabVisibility.isOnScreen(tabID: UUID(), paneTabIDs: []))
    }

    @Test func bothPanesAreOnScreenButOnlyOneIsFocused() {
        let (left, right, hidden) = (UUID(), UUID(), UUID())
        let panes = [left, right]

        #expect(TabVisibility.isOnScreen(tabID: left, paneTabIDs: panes))
        #expect(TabVisibility.isOnScreen(tabID: right, paneTabIDs: panes))
        #expect(!TabVisibility.isOnScreen(tabID: hidden, paneTabIDs: panes))
        #expect(TabVisibility.isFocused(tabID: right, selectedTabID: right))
        #expect(!TabVisibility.isFocused(tabID: left, selectedTabID: right))
    }
}
