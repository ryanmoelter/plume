import Foundation

/// Whether a mounted tab is on screen, and whether it is the focused one.
///
/// Every tab of the selected task stays mounted so its terminal keeps
/// running, so "mounted" says nothing about visibility and each tab has to be
/// told. On screen and focused differ only while the task is split: both
/// panes render unless one is maximized. Only the focused pane takes first
/// responder. A task that isn't selected is unmounted entirely,
/// and an unmounted view has no window, which already stops it rendering.
enum TabVisibility {
    static func onScreen(_ shown: [UUID], maximizedPane: Int?) -> [UUID] {
        guard let pane = maximizedPane, shown.indices.contains(pane) else { return shown }
        return [shown[pane]]
    }

    static func isOnScreen(tabID: UUID, paneTabIDs: [UUID]) -> Bool {
        paneTabIDs.contains(tabID)
    }

    static func isFocused(tabID: UUID, selectedTabID: UUID?) -> Bool {
        tabID == selectedTabID
    }
}
