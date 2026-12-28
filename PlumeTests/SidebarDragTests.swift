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

/// Every way a drag leaves or ends clears the feedback it drew, and nothing
/// draws once the drag is over.
@MainActor
struct InAppDragTests {
    private let a = UUID(), b = UUID(), task = UUID(), otherTask = UUID()

    private func dragWithFeedback() -> InAppDrag {
        let drag = InAppDrag()
        drag.begin(.task(a))
        drag.showSidebarPlacement(SidebarPlacement(slot: .task(group: nil, index: 1)))
        drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: 1))
        return drag
    }

    @Test func updatesDrawFeedbackDuringADrag() {
        let drag = dragWithFeedback()
        #expect(drag.sidebarPlacement == SidebarPlacement(slot: .task(group: nil, index: 1)))
        #expect(drag.tabPlacement == TabStripPlacement(taskID: task, pane: 0, position: 1))
    }

    @Test func aForeignDragDrawsNothing() {
        let drag = InAppDrag()
        drag.showSidebarPlacement(SidebarPlacement(target: .task(b)))
        drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: 0))
        #expect(drag.sidebarPlacement == nil)
        #expect(drag.tabPlacement == nil)
    }

    @Test func exitClearsOnlyItsOwnTarget() {
        let drag = dragWithFeedback()
        drag.clearTabPlacement(in: otherTask, pane: 0)
        #expect(drag.sidebarPlacement != nil)
        #expect(drag.tabPlacement != nil)

        drag.clearSidebarPlacement()
        drag.clearTabPlacement(in: task, pane: 0)
        #expect(drag.sidebarPlacement == nil)
        #expect(drag.tabPlacement == nil)
    }

    @Test func theDropClearsEverything() {
        let drag = dragWithFeedback()
        drag.end()
        #expect(drag.item == nil)
        #expect(drag.sidebarPlacement == nil)
        #expect(drag.tabPlacement == nil)
    }

    @Test func anUpdateAfterTheDropDrawsNothing() {
        let drag = dragWithFeedback()
        drag.end()
        drag.showSidebarPlacement(SidebarPlacement(slot: .task(group: nil, index: 2)))
        drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: 2))
        #expect(drag.sidebarPlacement == nil)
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
        drag.end()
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
        drag.end()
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
        #expect(drag.sidebarPlacement == nil)
        #expect(drag.tabPlacement == nil)
    }

    @Test func restingOnAClosedGroupOpensItUntilTheDragLeaves() async {
        let drag = InAppDrag(springDelay: .milliseconds(1))
        drag.begin(.task(a))
        drag.showSidebarPlacement(SidebarPlacement(slot: .task(group: nil, index: 0), target: .group(b)))
        #expect(drag.sprungGroups.isEmpty)
        await drag.springing?.value
        #expect(drag.sprungGroups == [b])
        #expect(drag.sidebarPlacement == SidebarPlacement(slot: .task(group: b, index: 0)))
        drag.clearSidebarPlacement()
        #expect(drag.sprungGroups.isEmpty)
    }

    @Test func passingOverAClosedGroupLeavesItClosed() async {
        let drag = InAppDrag(springDelay: .milliseconds(1))
        drag.begin(.task(a))
        drag.showSidebarPlacement(SidebarPlacement(target: .group(b)))
        drag.showSidebarPlacement(SidebarPlacement(slot: .task(group: nil, index: 0)))
        await drag.springing?.value
        #expect(drag.sprungGroups.isEmpty)
    }

    @Test func aHeldGroupFoldsUntilItsDragIsOver() async {
        let drag = InAppDrag(releaseGrace: .milliseconds(1))
        drag.begin(.group(a))
        #expect(drag.foldedGroup == nil)
        drag.showSidebarPlacement(SidebarPlacement(slot: .group(index: 0)))
        #expect(drag.foldedGroup == a)
        drag.clearSidebarPlacement()
        #expect(drag.foldedGroup == a)
        await drag.buttonReleased().value
        #expect(drag.foldedGroup == nil)

        drag.begin(.group(a))
        drag.showSidebarPlacement(SidebarPlacement(slot: .group(index: 1)))
        drag.end()
        #expect(drag.foldedGroup == a)
        drag.settle()
        #expect(drag.foldedGroup == nil)
    }

    @Test func aHeldTaskFoldsNothing() {
        let drag = InAppDrag()
        drag.begin(.task(a))
        drag.showSidebarPlacement(SidebarPlacement(slot: .task(group: nil, index: 0)))
        #expect(drag.foldedGroup == nil)
    }

    @Test func aTabLeavesItsStripForAnotherTaskOrANewPane() {
        let drag = InAppDrag()
        drag.begin(.tab(a))
        drag.showTabPlacement(TabStripPlacement(taskID: task, pane: 0, position: 0))
        #expect(!drag.isTabLeavingStrip)
        drag.showSidebarPlacement(SidebarPlacement(target: .task(b)))
        #expect(drag.isTabLeavingStrip)
        drag.clearSidebarPlacement()
        #expect(!drag.isTabLeavingStrip)
        drag.showSplit(of: task)
        #expect(drag.isTabLeavingStrip)
        drag.end()
        #expect(!drag.isTabLeavingStrip)
        #expect(!drag.movesSidebarRows)
    }
}
