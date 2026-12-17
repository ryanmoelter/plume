import Testing
@testable import Plume

/// The focused pane's tab takes the selected wash, a tab showing in the
/// other pane the gray one, and any other tab none.
struct TabChipWashTests {
    @Test func theFocusedTabIsSelected() {
        #expect(TabChipWashKind(isSelected: true, isShown: true) == .selected)
    }

    @Test func aTabInTheOtherPaneIsShown() {
        #expect(TabChipWashKind(isSelected: false, isShown: true) == .shown)
    }

    @Test func aHiddenTabHasNoWash() {
        #expect(TabChipWashKind(isSelected: false, isShown: false) == nil)
    }
}
