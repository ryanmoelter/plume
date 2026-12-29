import CoreGraphics
import Foundation
import QuartzCore
import Testing
@testable import Plume

@MainActor
struct PaneResizePlanTests {
    private let panes = TaskStore.PaneSelection(taskID: UUID(), shown: [UUID(), UUID()])
    private let split = SplitLayout(paneCount: 2, fraction: 0.35, width: 901, minimumPaneWidth: 200)
    private let size = CGSize(width: 901, height: 600)
    private let stripHeight: CGFloat = 43

    private func state(_ pane: Int?, panes: TaskStore.PaneSelection? = nil, chats: [UUID] = []) -> PaneResizePlan.State {
        PaneResizePlan.State(panes: panes ?? self.panes, layout: split.maximizing(pane), height: size.height, chatTabIDs: chats)
    }

    @Test(arguments: [0, 1])
    func maximizingAndRestoringShareTheSameMovingCorner(_ pane: Int) throws {
        let maximize = try #require(PaneResizePlan(from: state(nil), to: state(pane), reduceMotion: false))
        let restore = try #require(PaneResizePlan(from: state(pane), to: state(nil), reduceMotion: false))
        let narrow = split.panes[pane]
        let slices = maximize.slices(in: size, stripHeight: stripHeight)
        #expect(slices[0] == CGRect(x: narrow.x, y: 0, width: narrow.width, height: size.height))
        #expect(slices[0].union(slices[1]) == CGRect(origin: .zero, size: size))
        #expect(slices[0].width + slices[1].width == size.width)
        #expect(restore.slices(in: size, stripHeight: stripHeight) == [CGRect(origin: .zero, size: size)])
        #expect(maximize.snapshotOffset == -narrow.x)
        #expect(restore.snapshotOffset == narrow.x)
        #expect(restore.otherPane(in: size) == slices[1])
        #expect(maximize.delaysFade == (pane == 1))
        #expect(restore.delaysFade)
        #expect(maximize.wipeOffset(width: size.width) == (pane == 0 ? 586 : -316))
        #expect(restore.wipeOffset(width: size.width) == (pane == 0 ? -586 : 0))
    }

    @Test(arguments: [0, 1])
    func theRetainedChatMovesBetweenBottomCentersWhileTheStripKeepsItsLeadingEdge(_ pane: Int) throws {
        let chats = [panes.shown[pane]]
        let both = state(nil, chats: chats)
        let full = state(pane, chats: chats)
        let maximize = try #require(PaneResizePlan(from: both, to: full, reduceMotion: false))
        let restore = try #require(PaneResizePlan(from: full, to: both, reduceMotion: false))
        let outgoing = maximize.slices(in: size, stripHeight: stripHeight)
        let incoming = restore.slices(in: size, stripHeight: stripHeight)
        try #require(outgoing.count == 3 && incoming.count == 2)
        let narrow = outgoing[0]
        let wide = incoming[0]
        #expect(narrow.minY == stripHeight && wide.minY == stripHeight)
        #expect(narrow.maxY == size.height && wide.maxY == size.height)
        #expect(narrow.midX + maximize.snapshotOffset == wide.midX)
        #expect(wide.midX + restore.snapshotOffset == narrow.midX)
        #expect(outgoing[2].maxY == narrow.minY && incoming[1].maxY == wide.minY)
        #expect(outgoing[2].minX + maximize.stripOffset == incoming[1].minX)
        #expect(incoming[1].minX + restore.stripOffset == outgoing[2].minX)
        #expect(maximize.delaysFade && restore.delaysFade)
        #expect(maximize.wipeOffset(width: size.width) == maximize.snapshotOffset)
        let moved = wide.offsetBy(dx: restore.snapshotOffset, dy: 0)
        let mask = moved.offsetBy(dx: restore.wipeOffset(width: size.width), dy: 0)
        #expect(wide.intersection(moved).intersection(mask) == narrow)

        let other = try #require(PaneResizePlan(from: both, to: state(1 - pane, chats: chats), reduceMotion: false))
        #expect(!other.centersChat)
        #expect(other.snapshotOffset == -split.panes[1 - pane].x)
    }

    @Test func onlyHeadlessAgentsUseTheChatAnchor() {
        let agent = TaskTab(kind: .agent, orderIndex: 0)
        agent.transport = .headless
        #expect(ContentReadiness.Target.kind(of: agent) == .chat)
        agent.transport = .terminal
        #expect(ContentReadiness.Target.kind(of: agent) != .chat)
        #expect(ContentReadiness.Target.kind(of: TaskTab(kind: .terminal, orderIndex: 1)) != .chat)
        #expect(ContentReadiness.Target.kind(of: TaskTab(kind: .file, orderIndex: 2)) != .chat)
    }

    @Test(arguments: [0, 1])
    func theFocusBarFollowsThePaneEdgeEvenWhenMaximizingTheUnfocusedChat(_ pane: Int) throws {
        let both = state(nil, chats: panes.shown)
        let full = state(pane, chats: panes.shown)
        let maximize = try #require(PaneResizePlan(from: both, to: full, reduceMotion: false))
        let restore = try #require(PaneResizePlan(from: full, to: both, reduceMotion: false))
        let expanding = PaneFocusBar(plan: maximize, width: size.width, focusedPane: 1 - pane)
        let shrinking = PaneFocusBar(plan: restore, width: size.width, focusedPane: pane)
        #expect(expanding.trailing == (pane == 1))
        #expect(expanding.startWidth == split.panes[pane].width)
        #expect(expanding.endWidth == size.width)
        #expect(shrinking.trailing == expanding.trailing)
        #expect(shrinking.startWidth == expanding.endWidth)
        #expect(shrinking.endWidth == expanding.startWidth)

        let entering = PaneFocusBar(plan: restore, width: size.width, focusedPane: 1 - pane)
        #expect(entering.trailing == (pane == 0))
        #expect(entering.startWidth == 0)
        #expect(entering.endWidth == split.panes[1 - pane].width)
    }

    @Test(arguments: [0, 1])
    func reduceMotionOnlyCrossfadesTheWholeView(_ pane: Int) throws {
        let full = state(pane, chats: panes.shown)
        let both = state(nil, chats: panes.shown)
        for (from, to) in [(full, both), (both, full)] {
            let plan = try #require(PaneResizePlan(from: from, to: to, reduceMotion: true))
            #expect(plan.slices(in: size, stripHeight: stripHeight) == [CGRect(origin: .zero, size: size)])
            #expect(plan.stripOffset == 0)
            #expect(plan.snapshotOffset == 0)
            #expect(!plan.delaysFade)
            #expect(plan.wipeOffset(width: size.width) == 0)
        }
    }

    @Test func selectingANewHiddenTabRestoresTheSplitButChangingTheRetainedTabDoesNotAnimate() {
        var changed = panes
        changed.shown[1] = UUID()
        let restored = state(nil, panes: changed)
        #expect(PaneResizePlan(from: state(0), to: restored, reduceMotion: false) != nil)
        #expect(PaneResizePlan(from: state(1), to: restored, reduceMotion: false) == nil)
        #expect(PaneResizePlan(from: state(nil), to: restored, reduceMotion: false) == nil)
    }

    @Test func taskSwitchesAndClosingASplitDoNotRestoreAPane() {
        let other = TaskStore.PaneSelection(taskID: UUID(), shown: panes.shown)
        let closing = TaskStore.PaneSelection(taskID: panes.taskID, shown: [panes.shown[0]])
        #expect(PaneResizePlan(from: state(0), to: state(nil, panes: other), reduceMotion: false) == nil)
        #expect(PaneResizePlan(from: state(0), to: state(nil, panes: closing), reduceMotion: false) == nil)
    }

    @Test func coverKeepsItsStartingFrameUntilTheAnimationsPlay() throws {
        let motion = PaneResizeMotion()
        let departing = CALayer()
        let picture = CALayer()
        picture.position.x = 316
        motion.exit(departing)
        motion.slide(picture, by: -316)
        motion.fade(picture, delayed: true)

        #expect(picture.position.x == 316)
        #expect(picture.opacity == 1)
        #expect(departing.opacity == 1)
        #expect(CATransform3DIsIdentity(departing.transform))
        let slide = try #require(picture.animation(forKey: "position.x"))
        let fade = try #require(picture.animation(forKey: "opacity"))
        let scale = try #require(departing.animation(forKey: "transform"))
        #expect(slide.beginTime == scale.beginTime)
        #expect(fade.beginTime >= slide.beginTime)
        #expect(fade.beginTime < slide.beginTime + slide.duration)
        #expect(fade.duration == motion.crossfade)
        let slideEnd = slide.beginTime + slide.duration
        let fadeEnd = fade.beginTime + fade.duration
        #expect(abs(fadeEnd - slideEnd) < 0.000001)
        for animation in [slide, fade, scale] {
            #expect(animation.fillMode == .both)
            #expect(!animation.isRemovedOnCompletion)
        }
    }
}
