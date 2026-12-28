import CoreGraphics
import Foundation
import Testing
@testable import Plume

/// A split opening: the pane holding the tab that was on screen narrows from
/// the full width, and the other starts past its edge at its final width.
@MainActor
struct SplitOpeningTests {
    private let task = UUID()
    private let chat = UUID()
    private let page = UUID()

    private func layout() -> SplitLayout {
        SplitLayout(paneCount: 2, fraction: 0.5, width: 1001, minimumPaneWidth: 300)
    }

    @Test func newRightPaneEntersFromTheTrailingEdge() {
        let start = layout().opening(narrowingPane: 0, progress: 0)
        #expect(start.panes == [.init(x: 0, width: 1001), .init(x: 1002, width: 500)])
        let half = layout().opening(narrowingPane: 0, progress: 0.5)
        #expect(half.panes == [.init(x: 0, width: 751), .init(x: 752, width: 500)])
        #expect(half.dividerX == 751)
    }

    @Test func newLeftPaneEntersFromTheLeadingEdge() {
        let start = layout().opening(narrowingPane: 1, progress: 0)
        #expect(start.panes == [.init(x: -501, width: 500), .init(x: 0, width: 1001)])
        let half = layout().opening(narrowingPane: 1, progress: 0.5)
        #expect(half.panes == [.init(x: -250, width: 500), .init(x: 251, width: 750)])
        #expect(half.dividerX == 250)
    }

    @Test(arguments: [0, 1])
    func finishesAtTheCommittedLayout(pane: Int) {
        #expect(layout().opening(narrowingPane: pane, progress: 1) == layout())
    }

    @Test func thePaneKeepingTheShownTabNarrows() {
        let one = SplitOpening.Panes(taskID: task, shown: [chat])
        #expect(SplitOpening.narrowingPane(from: one, to: .init(taskID: task, shown: [chat, page])) == 0)
        #expect(SplitOpening.narrowingPane(from: one, to: .init(taskID: task, shown: [page, chat])) == 1)
    }

    @Test func nothingElseOpens() {
        let one = SplitOpening.Panes(taskID: task, shown: [chat])
        let two = SplitOpening.Panes(taskID: task, shown: [chat, page])
        #expect(SplitOpening.narrowingPane(from: nil, to: two) == nil)
        #expect(SplitOpening.narrowingPane(from: two, to: one) == nil)
        #expect(SplitOpening.narrowingPane(from: two, to: two) == nil)
        #expect(SplitOpening.narrowingPane(from: one, to: .init(taskID: UUID(), shown: [chat, page])) == nil)
    }

    @Test func theFirstSplitFrameStartsAtTheFullWidthBeforeAnyUpdate() {
        let opening = SplitOpening()
        opening.update(.init(taskID: task, shown: [chat]), reduceMotion: false)
        let two = SplitOpening.Panes(taskID: task, shown: [chat, page])
        #expect(opening.frame(for: two, reduceMotion: false) == .init(narrowingPane: 0, progress: 0))
        #expect(opening.frame(for: two, reduceMotion: true) == nil)
        opening.update(two, reduceMotion: false)
        #expect(opening.frame(for: two, reduceMotion: false) == .init(narrowingPane: 0, progress: 0))
        opening.stop()
        #expect(opening.frame(for: two, reduceMotion: false) == nil)
    }

    /// Nothing here steps the spring, as in a window that isn't drawn.
    @Test(.hangGuard) func anOpeningWhoseClockNeverTicksEndsAtTheDeadline() async {
        let opening = SplitOpening(deadline: .milliseconds(50))
        opening.update(.init(taskID: task, shown: [chat]), reduceMotion: false)
        let two = SplitOpening.Panes(taskID: task, shown: [chat, page])
        opening.update(two, reduceMotion: false)
        #expect(opening.frame(for: two, reduceMotion: false) != nil)
        await waitForObservedCondition { opening.frame(for: two, reduceMotion: false) == nil }
        #expect(opening.frame(for: two, reduceMotion: false) == nil)
    }

    @Test func terminalsAndVMsTakeTheFinalWidthAtOnce() {
        #expect(SplitOpening.takesFinalWidthAtOnce(kind: .terminal, transport: .headless))
        #expect(SplitOpening.takesFinalWidthAtOnce(kind: .vm, transport: .headless))
        #expect(SplitOpening.takesFinalWidthAtOnce(kind: .agent, transport: .terminal))
        #expect(!SplitOpening.takesFinalWidthAtOnce(kind: .agent, transport: .headless))
        #expect(!SplitOpening.takesFinalWidthAtOnce(kind: .web, transport: .headless))
    }
}
