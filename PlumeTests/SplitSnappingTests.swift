import AppKit
import Foundation
import SwiftData
import Testing
@testable import Plume

/// A dragged divider snaps to a third, a half or two thirds of the width
/// within a region of `SplitSnapping.regionWidth` around each, and only to
/// snap points both pane floors allow. Regions never overlap and never cover
/// most of the range the divider can move in.
struct SplitSnappingTests {
    private func snapped(_ leading: CGFloat, available: CGFloat, region: CGFloat = SplitSnapping.regionWidth) -> CGFloat {
        SplitSnapping.snappedLeadingWidth(leading, available: available, minimumPaneWidth: 360, regionWidth: region)
    }

    @Test(arguments: [500, 750, 1000] as [CGFloat])
    func snapsWithinHalfARegionOfEachPoint(point: CGFloat) {
        let half = SplitSnapping.regionWidth / 2
        #expect(snapped(point, available: 1500) == point)
        #expect(snapped(point - half, available: 1500) == point)
        #expect(snapped(point + half, available: 1500) == point)
        #expect(snapped(point - half - 1, available: 1500) == point - half - 1)
        #expect(snapped(point + half + 1, available: 1500) == point + half + 1)
    }

    @Test func leavesPositionsBetweenRegionsAlone() {
        #expect(snapped(625, available: 1500) == 625)
        #expect(snapped(360, available: 1500) == 360)
    }

    @Test func snapsToBothThirdsWhenTheyAreJustReachable() {
        // 1080 / 3 = 360, the leading floor; 2/3 = 720, the trailing floor.
        #expect(snapped(370, available: 1080) == 360)
        #expect(snapped(710, available: 1080) == 720)
    }

    @Test func neverSnapsToAThirdTheFloorsRuleOut() {
        // 900 / 3 = 300 and 2/3 = 600 both leave a pane under 360.
        #expect(snapped(360, available: 900) == 360)
        #expect(snapped(540, available: 900) == 540)
        #expect(snapped(460, available: 900) == 450)
    }

    @Test func aNarrowRangeKeepsMostOfItUnsnapped() {
        // The divider moves only between 360 and 380, so the half's region
        // shrinks to a quarter of that on each side.
        #expect(snapped(375, available: 740) == 370)
        #expect(snapped(376, available: 740) == 376)
        #expect(snapped(360, available: 740) == 360)
    }

    @Test func tooNarrowForBothFloorsNeverSnaps() {
        #expect(snapped(345, available: 700) == 345)
    }

    @Test func wideRegionsStopShortOfEachOther() {
        // Points 250 apart cap each region at 124 on either side.
        #expect(snapped(625, available: 1500, region: 400) == 625)
        #expect(snapped(626, available: 1500, region: 400) == 750)
        #expect(snapped(624, available: 1500, region: 400) == 500)
    }
}

@MainActor
struct SplitDividerDragTests {
    private func makeTask() throws -> (WorkTask, ModelContext) {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        return (TaskStore.createTask(in: context, siblings: []), context)
    }

    private func layout(_ fraction: Double) -> SplitLayout {
        SplitLayout(paneCount: 2, fraction: fraction, width: 1501, minimumPaneWidth: 360)
    }

    private var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    @Test func releaseCommitsTheSnappedPosition() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        #expect(drag.rawFraction == 760.0 / 1500)
        drag.end(in: task, layout: layout(0.5))
        #expect(drag.rawFraction == nil)
        #expect(layout(task.splitFraction).dividerX == 750)
    }

    @Test func releaseKeepsTheDividerWhereItIsDrawn() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        let start = Date()
        drag.spring.step(to: start)
        drag.spring.step(to: start.addingTimeInterval(1.0 / 60))
        let drawnBefore = try #require(drag.rawFraction.map(layout)?.movingDivider(by: drag.offset).dividerX)
        drag.end(in: task, layout: layout(0.5))
        let drawnAfter = layout(task.splitFraction).movingDivider(by: drag.offset).dividerX
        // Reduce Motion skips the spring, so the divider is already at the snap point.
        #expect(drawnAfter == (reducesMotion ? 750 : drawnBefore))
    }

    @Test func springSettlesOnItsTarget() {
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        var date = Date()
        for _ in 0..<120 {
            drag.spring.step(to: date)
            date.addTimeInterval(1.0 / 60)
        }
        #expect(drag.offset == -10)
        #expect(!drag.spring.isMoving)
    }

    @Test func cancelReturnsToTheCommittedPositionAtOnce() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, velocity: 0, in: layout(task.splitFraction))
        drag.cancel()
        #expect(drag.rawFraction == nil)
        #expect(drag.offset == 0)
        #expect(task.splitFraction == 0.5)
    }

    @Test func aGrabDuringTheSettleStartsWhereTheDividerIsDrawn() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = SplitDividerDrag()
        drag.begin(in: task, atDividerX: 750)
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        let start = Date()
        drag.spring.step(to: start)
        drag.spring.step(to: start.addingTimeInterval(1.0 / 60))
        drag.end(in: task, layout: layout(0.5))
        let drawn = try #require(layout(task.splitFraction).movingDivider(by: drag.offset).dividerX)
        drag.begin(in: task, atDividerX: drawn)
        #expect(drag.offset == 0)
        drag.move(toDividerX: drawn + 5, velocity: 0, in: layout(task.splitFraction))
        #expect(drag.rawFraction == Double(drawn + 5) / 1500)
    }

    private func settle(_ drag: SplitDividerDrag) {
        var date = Date()
        for _ in 0..<120 {
            drag.spring.step(to: date)
            date.addTimeInterval(1.0 / 60)
        }
    }

    @Test func movingInsideARegionLeavesThePinnedDividerAlone() {
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        settle(drag)
        drag.move(toDividerX: 768, velocity: 0, in: layout(0.5))
        #expect(drag.offset == -18)
        #expect(!drag.spring.isMoving)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func leavingARegionCatchesUpFromThePinnedPosition() {
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        settle(drag)
        drag.move(toDividerX: 800, velocity: 0, in: layout(0.5))
        #expect(drag.pinned == nil)
        #expect(drag.offset == -50)
        settle(drag)
        #expect(drag.offset == 0)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func leavingARegionSpringsSlowerThanEntering() {
        func remainingGapAfterATenthOfASecond(_ drag: SplitDividerDrag) -> CGFloat {
            let gap = abs(drag.pinned.map { $0 - (drag.base + drag.offset) } ?? drag.offset)
            let start = Date()
            drag.spring.step(to: start)
            drag.spring.step(to: start.addingTimeInterval(0.1))
            return abs(drag.pinned.map { drag.spring.value - $0 } ?? drag.offset) / gap
        }
        let entering = SplitDividerDrag()
        entering.move(toDividerX: 800, velocity: 0, in: layout(0.5))
        entering.move(toDividerX: 770, velocity: 0, in: layout(0.5))
        let leaving = SplitDividerDrag()
        leaving.move(toDividerX: 770, velocity: 0, in: layout(0.5))
        settle(leaving)
        leaving.move(toDividerX: 800, velocity: 0, in: layout(0.5))
        #expect(remainingGapAfterATenthOfASecond(leaving) > remainingGapAfterATenthOfASecond(entering))
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func enteringARegionFastStopsDeadOnTheSnapPoint() {
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 800, velocity: 0, in: layout(0.5))
        drag.move(toDividerX: 774, velocity: -3000, in: layout(0.5))
        var date = Date()
        var drawn: [CGFloat] = []
        for _ in 0..<60 {
            drag.spring.step(to: date)
            drawn.append(drag.spring.value)
            date.addTimeInterval(1.0 / 60)
        }
        #expect(drawn.allSatisfy { $0 >= 750 })
        #expect(drawn.last == 750)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func jumpingPastTheSnapPointSnapsFromWhereTheDividerWasDrawn() {
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 700, velocity: 0, in: layout(0.5))
        drag.move(toDividerX: 770, velocity: 0, in: layout(0.5))
        #expect(drag.spring.value == 700)
        var date = Date()
        var drawn: [CGFloat] = []
        for _ in 0..<60 {
            drag.spring.step(to: date)
            drawn.append(drag.spring.value)
            date.addTimeInterval(1.0 / 60)
        }
        #expect(drawn.allSatisfy { $0 <= 750 })
        #expect(drawn.last == 750)
    }

    @Test func grabbingADividerOnASnapPointKeepsItThere() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = SplitDividerDrag()
        drag.begin(in: task, atDividerX: 750)
        drag.move(toDividerX: 756, velocity: 1000, in: layout(0.5))
        #expect(drag.pinned == 750)
        #expect(drag.spring.value == 750)
        #expect(!drag.spring.isMoving)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func catchingUpNeverMovesTheDividerBackward() {
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        settle(drag)
        drag.move(toDividerX: 800, velocity: 3000, in: layout(0.5))
        var date = Date()
        var drawn: [CGFloat] = []
        for _ in 0..<60 {
            drag.spring.step(to: date)
            drawn.append(drag.base + drag.offset)
            date.addTimeInterval(1.0 / 60)
        }
        #expect(zip(drawn, drawn.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(drawn.last == 800)
    }

    @Test func clearDropsTheOffsetAtOnce() {
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        drag.clear()
        #expect(drag.rawFraction == nil)
        #expect(drag.offset == 0)
        #expect(!drag.spring.isMoving)
    }

    @Test func movingTheDividerHoldsEachPaneToItsFloor() {
        #expect(layout(0.5).movingDivider(by: 10).dividerX == 760)
        #expect(layout(0.5).movingDivider(by: -1000).dividerX == 360)
        #expect(layout(0.5).movingDivider(by: 0.4).dividerX == 750)
    }
}
