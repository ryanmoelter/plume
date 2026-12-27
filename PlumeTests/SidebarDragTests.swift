import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import Plume

@MainActor
struct SidebarDragItemTests {
    @Test(arguments: [
        SidebarDragItem.tab(UUID()), .task(UUID()), .group(UUID()),
    ])
    func payloadRoundTrips(item: SidebarDragItem) {
        #expect(SidebarDragItem(payload: item.payload) == item)
    }

    @Test(arguments: [
        "",
        UUID().uuidString,
        "plume-tab:not-a-uuid",
        "plume-window:\(UUID().uuidString)",
        "some dragged text",
    ])
    func foreignTextIsNoItem(payload: String) {
        #expect(SidebarDragItem(payload: payload) == nil)
    }
}

@MainActor
struct SidebarDropRulesTests {
    private let a = UUID(), b = UUID(), c = UUID()

    @Test func tabLandsInATaskWhereverItIsOver() {
        for y: CGFloat in [1, 20, 39] {
            #expect(SidebarDropRules.placement(of: .tab(a), over: .task(b), y: y, height: 40) == .into)
        }
    }

    @Test func taskReordersByWhichHalfItIsOver() {
        #expect(SidebarDropRules.placement(of: .task(a), over: .task(b), y: 10, height: 40) == .before)
        #expect(SidebarDropRules.placement(of: .task(a), over: .task(b), y: 30, height: 40) == .after)
    }

    @Test func taskLandsInAGroup() {
        #expect(SidebarDropRules.placement(of: .task(a), over: .group(b), y: 5, height: 20) == .into)
    }

    @Test func groupReordersAmongGroupsOnly() {
        #expect(SidebarDropRules.placement(of: .group(a), over: .group(b), y: 15, height: 20) == .after)
        #expect(SidebarDropRules.placement(of: .group(a), over: .task(b), y: 15, height: 20) == nil)
        #expect(SidebarDropRules.placement(of: .tab(a), over: .group(b), y: 15, height: 20) == nil)
    }

    @Test func droppingOnItselfDoesNothing() {
        #expect(SidebarDropRules.placement(of: .task(a), over: .task(a), y: 5, height: 40) == nil)
        #expect(SidebarDropRules.placement(of: .group(a), over: .group(a), y: 5, height: 20) == nil)
    }

    @Test func moveOffsetsMatchArrayMove() throws {
        let ids = [a, b, c]

        let beforeFirst = try #require(SidebarDropRules.move(c, .before, a, in: ids))
        var moved = ids
        moved.move(fromOffsets: IndexSet(integer: beforeFirst.from), toOffset: beforeFirst.to)
        #expect(moved == [c, a, b])

        let afterLast = try #require(SidebarDropRules.move(a, .after, c, in: ids))
        moved = ids
        moved.move(fromOffsets: IndexSet(integer: afterLast.from), toOffset: afterLast.to)
        #expect(moved == [b, c, a])

        let afterFirst = try #require(SidebarDropRules.move(c, .after, a, in: ids))
        moved = ids
        moved.move(fromOffsets: IndexSet(integer: afterFirst.from), toOffset: afterFirst.to)
        #expect(moved == [a, c, b])
    }

    @Test func moveNeedsBothInTheList() {
        #expect(SidebarDropRules.move(UUID(), .before, a, in: [a, b]) == nil)
        #expect(SidebarDropRules.move(a, .before, UUID(), in: [a, b]) == nil)
        #expect(SidebarDropRules.move(a, .into, b, in: [a, b]) == nil)
    }
}

/// Every way a drag leaves or ends clears the feedback it drew, and nothing
/// draws once the drag is over.
@MainActor
struct InAppDragTests {
    private let a = UUID(), b = UUID(), task = UUID(), otherTask = UUID()

    private func dragWithFeedback() -> InAppDrag {
        let drag = InAppDrag()
        drag.begin(.task(a))
        drag.showSidebarIndicator(SidebarDropIndicator(target: .task(b), placement: .before))
        drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: 1))
        return drag
    }

    @Test func updatesDrawFeedbackDuringADrag() {
        let drag = dragWithFeedback()
        #expect(drag.sidebarIndicator == SidebarDropIndicator(target: .task(b), placement: .before))
        #expect(drag.tabPlacement == TabStripPlacement(taskID: task, pane: 0, position: 1))
    }

    @Test func aForeignDragDrawsNothing() {
        let drag = InAppDrag()
        drag.showSidebarIndicator(SidebarDropIndicator(target: .task(b), placement: .into))
        drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: 0))
        #expect(drag.sidebarIndicator == nil)
        #expect(drag.tabPlacement == nil)
    }

    @Test func exitClearsOnlyItsOwnTarget() {
        let drag = dragWithFeedback()
        drag.clearSidebarIndicator(on: .task(a))
        drag.clearTabPlacement(in: otherTask, pane: 0)
        #expect(drag.sidebarIndicator != nil)
        #expect(drag.tabPlacement != nil)

        drag.clearSidebarIndicator(on: .task(b))
        drag.clearTabPlacement(in: task, pane: 0)
        #expect(drag.sidebarIndicator == nil)
        #expect(drag.tabPlacement == nil)
    }

    @Test func dropHandsOverTheItemAndClearsEverything() {
        let drag = dragWithFeedback()
        #expect(drag.takeForDrop() == .task(a))
        #expect(drag.item == nil)
        #expect(drag.sidebarIndicator == nil)
        #expect(drag.tabPlacement == nil)
        #expect(drag.takeForDrop() == nil)
    }

    @Test func anUpdateAfterTheDropDrawsNothing() {
        let drag = dragWithFeedback()
        _ = drag.takeForDrop()
        drag.showSidebarIndicator(SidebarDropIndicator(target: .task(b), placement: .after))
        drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: 2))
        #expect(drag.sidebarIndicator == nil)
        #expect(drag.tabPlacement == nil)
    }

    /// The drop arrives after the button comes up, and has to find the
    /// preview still in place.
    @Test func releaseKeepsThePreviewUntilTheGraceEnds() async {
        let drag = InAppDrag(releaseGrace: .milliseconds(1))
        drag.begin(.tab(a))
        let placement = TabStripPlacement(taskID: task, pane: 0, position: 0)
        drag.showTabPlacement(placement)
        let release = drag.buttonReleased()
        #expect(drag.tabPlacement == placement)
        #expect(drag.item == .tab(a))
        await release.value
        #expect(drag.item == nil)
        #expect(drag.tabPlacement == nil)
    }

    @Test func theItemLiftsWithItsFirstPlacementAndSettlesWhenTheDragEnds() {
        let drag = InAppDrag()
        drag.begin(.tab(a))
        #expect(!drag.isLifted)
        drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: 0))
        #expect(drag.isLifted)
        _ = drag.takeForDrop()
        #expect(!drag.isLifted)
    }

    @Test func eachMoveOfTheBlankTicksButItsFirstPlacementDoesNot() {
        var ticks = 0
        let drag = InAppDrag(tickCooldown: .zero) { ticks += 1 }
        func show(_ position: Int) {
            drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: position))
        }
        drag.begin(.tab(a))
        show(0)
        #expect(ticks == 0)
        show(1)
        show(1)
        show(0)
        #expect(ticks == 2)
        _ = drag.takeForDrop()
        show(1)
        #expect(ticks == 2)
        drag.begin(.tab(a), isReplayed: true)
        show(0)
        show(1)
        #expect(ticks == 2)
    }

    @Test func leavingAndComingBackToTheSamePlaceDoesNotTickAgain() {
        var ticks = 0
        let drag = InAppDrag(tickCooldown: .zero) { ticks += 1 }
        drag.begin(.tab(a))
        for position in [0, 1] {
            drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: position))
        }
        drag.clearTabPlacement(in: task, pane: 0)
        drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: 1))
        #expect(ticks == 1)
    }

    @Test func movesInQuickSuccessionTickOnce() {
        var ticks = 0
        let drag = InAppDrag(tickCooldown: .seconds(60)) { ticks += 1 }
        drag.begin(.tab(a))
        for position in 0..<4 {
            drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: position))
        }
        #expect(ticks == 1)
    }

    @Test func aCancelledSessionEndsOnlyItsOwnItem() async throws {
        let drag = InAppDrag(releaseGrace: .milliseconds(1))
        drag.begin(.tab(a))
        #expect(drag.cancelled(.tab(b)) == nil)
        #expect(drag.item == .tab(a))
        await drag.cancelled(.tab(a))?.value
        #expect(drag.item == nil)
        #expect(!drag.isLifted)
    }

    @Test func aDroppedItemWaitsWhereItWasLetGo() {
        let drag = InAppDrag()
        drag.begin(.tab(a))
        drag.end()
        let offset = CGSize(width: 20, height: 4)
        drag.land(.tab(a), from: offset)
        #expect(drag.landing == InAppDrag.Landing(item: .tab(a), offset: offset))
        drag.settle()
        #expect(drag.landing?.offset != offset)
    }

    @Test func theHeldCenterStaysWithinTheItem() {
        let held = HeldFrame(size: CGSize(width: 100, height: 20), centerOffset: CGSize(width: 400, height: -5))
        #expect(held.center(pointer: CGPoint(x: 10, y: 10)) == CGPoint(x: 60, y: 5))
    }

    @Test func aDragBegunDuringTheGraceSurvivesTheRelease() async {
        let drag = InAppDrag(releaseGrace: .milliseconds(1))
        drag.begin(.tab(a))
        let release = drag.buttonReleased()
        drag.begin(.task(b))
        await release.value
        #expect(drag.item == .task(b))
    }

    @Test func beginClearsFeedbackLeftByAnEarlierDrag() {
        let drag = dragWithFeedback()
        drag.begin(.tab(b))
        #expect(drag.item == .tab(b))
        #expect(drag.sidebarIndicator == nil)
        #expect(drag.tabPlacement == nil)
    }
}
