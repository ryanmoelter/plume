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

    @Test(arguments: [0, 1])
    func draggingTheSelectedTabHandsItOffAndLeavesTheOtherPaneInPlace(_ kept: Int) throws {
        let single = state([chat])
        let split = state(kept == 0 ? [terminal, chat] : [chat, terminal])
        let open = try #require(PaneResizePlan(from: single, to: split, reduceMotion: false, retaining: kept))
        let close = try #require(PaneResizePlan(from: split, to: single, reduceMotion: false, retaining: kept))
        #expect(open.handsOffTab && close.handsOffTab)
        #expect(open.pane == kept && close.pane == kept)
        #expect(open.narrow == split.layout.panes[kept])
        #expect(open.enteringTabs == split.panes.shown)
        #expect(close.enteringTabs == [chat])
        #expect(open.entryOffset == (kept == 0 ? -1 : 1) * SwitchTransitionStyle.tabOffset)
        #expect(close.entryOffset == -open.entryOffset)
        let size = CGSize(width: 1001, height: 700)
        for plan in [open, close] {
            let slices = plan.slices(in: size, stripHeight: 43)
            #expect(slices.last == CGRect(x: 0, y: 0, width: size.width, height: 43))
            #expect(slices.dropLast().allSatisfy { $0.minY == 43 })
        }
        let reduced = try #require(PaneResizePlan(from: single, to: split, reduceMotion: true, retaining: kept))
        #expect(reduced.handsOffTab && reduced.entryOffset == 0)
    }

    @Test func aLinkEntersFromTheExistingPaneWithoutWaitingForATabExit() throws {
        let plan = try #require(PaneResizePlan(from: state([chat]), to: state([chat, terminal]), reduceMotion: false, retaining: 0))
        #expect(!plan.handsOffTab)
        #expect(plan.enteringTabs == [terminal])
        #expect(plan.entryOffset == -SwitchTransitionStyle.tabOffset)
        #expect(PaneResizeMotion(handoff: plan.handsOffTab).entryDelay == 0)
    }

    @Test func sourceFinishesBeforeTheMovedTabCanAppear() {
        for closing in [true, false] {
            let motion = PaneResizeMotion(closing: closing, handoff: true)
            #expect(motion.entryDelay >= motion.crossfade)
            #expect(motion.totalDuration >= motion.entryDelay + motion.crossfade)
            #expect(motion.expansionDelay == motion.entryDelay)
        }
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
