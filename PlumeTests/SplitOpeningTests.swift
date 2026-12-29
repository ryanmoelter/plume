import Foundation
import QuartzCore
import Testing
@testable import Plume

@MainActor
struct SplitOpeningTests {
    private let task = UUID()
    private let chat = UUID()
    private let terminal = UUID()

    private func state(_ shown: [UUID]) -> PaneResizePlan.State {
        PaneResizePlan.State(
            panes: .init(taskID: task, shown: shown),
            layout: SplitLayout(paneCount: shown.count, fraction: 0.35, width: 1001, minimumPaneWidth: 300),
            height: 700, chatTabIDs: [chat]
        )
    }

    @Test(arguments: [0, 1])
    func splitAndMergeFollowTheSameTabOnEitherSide(_ side: Int) throws {
        let single = state([chat])
        let split = state(side == 0 ? [chat, terminal] : [terminal, chat])
        let open = try #require(PaneResizePlan(from: single, to: split, reduceMotion: false))
        let close = try #require(PaneResizePlan(from: split, to: single, reduceMotion: false))
        #expect(open.restoring && !open.closing)
        #expect(close.closing && close.hasDepartingPane)
        #expect(open.pane == side && close.pane == side)
        #expect(open.centersChat && close.centersChat)
        #expect(open.snapshotOffset == -close.snapshotOffset)
        #expect(open.narrow == split.layout.panes[side])
        let keepTerminal = try #require(PaneResizePlan(from: split, to: state([terminal]), reduceMotion: false))
        #expect(!keepTerminal.centersChat)
        #expect(keepTerminal.snapshotOffset == -split.layout.panes[1 - side].x)
    }

    @Test func splittingAParentCanReplaceThePreviouslyShownChild() throws {
        let single = state([chat])
        let split = state([terminal, UUID()])
        let open = try #require(PaneResizePlan(from: single, to: split, reduceMotion: false))
        #expect(open.restoring && open.pane == 0)
        #expect(open.centersChat)
    }

    @Test func closingWithoutASharedTabOrWidthChangeSkipsTheTransition() {
        let single = state([chat])
        var split = state([chat, terminal])
        #expect(PaneResizePlan(from: split, to: state([UUID()]), reduceMotion: false) == nil)
        split.layout = split.layout.maximizing(0)
        #expect(PaneResizePlan(from: split, to: single, reduceMotion: false) == nil)
    }

    @Test func closingGivesTheDepartingPaneAHeadStart() throws {
        let motion = PaneResizeMotion(closing: true)
        let departing = CALayer()
        let kept = CALayer()
        motion.exit(departing)
        motion.slide(kept, by: 100)
        motion.fade(kept, delayed: true)
        let scale = try #require(departing.animation(forKey: "transform"))
        let exit = try #require(departing.animation(forKey: "opacity"))
        let slide = try #require(kept.animation(forKey: "position.x"))
        let fade = try #require(kept.animation(forKey: "opacity"))
        #expect(scale.beginTime == exit.beginTime)
        #expect(scale.beginTime < slide.beginTime)
        #expect(slide.beginTime < exit.beginTime + exit.duration)
        #expect(fade.beginTime < slide.beginTime + slide.duration)
        #expect(abs(fade.beginTime + fade.duration - slide.beginTime - slide.duration) < 0.000001)
    }
}
