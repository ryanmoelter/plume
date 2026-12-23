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
    private func snapped(_ leading: CGFloat, available: CGFloat, region: CGFloat = 32) -> CGFloat {
        SplitSnapping.snappedLeadingWidth(leading, available: available, minimumPaneWidth: 360, regionWidth: region)
    }

    @Test(arguments: [500, 750, 1000] as [CGFloat])
    func snapsWithinHalfARegionOfEachPoint(point: CGFloat) {
        #expect(snapped(point, available: 1500) == point)
        #expect(snapped(point - 16, available: 1500) == point)
        #expect(snapped(point + 16, available: 1500) == point)
        #expect(snapped(point - 17, available: 1500) == point - 17)
        #expect(snapped(point + 17, available: 1500) == point + 17)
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
        drag.move(toDividerX: 760, in: layout(0.5))
        #expect(drag.rawFraction == 760.0 / 1500)
        drag.end(in: task, layout: layout(0.5))
        #expect(drag.rawFraction == nil)
        #expect(layout(task.splitFraction).dividerX == 750)
    }

    @Test func releaseKeepsTheDividerWhereItIsDrawn() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, in: layout(0.5))
        let start = Date()
        drag.spring.step(to: start)
        drag.spring.step(to: start.addingTimeInterval(1.0 / 60))
        let drawnBefore = try #require(drag.rawFraction.map(layout)?.movingDivider(by: drag.spring.offset).dividerX)
        drag.end(in: task, layout: layout(0.5))
        let drawnAfter = layout(task.splitFraction).movingDivider(by: drag.spring.offset).dividerX
        // Reduce Motion skips the spring, so the divider is already at the snap point.
        #expect(drawnAfter == (reducesMotion ? 750 : drawnBefore))
    }

    @Test func springSettlesOnItsTarget() {
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, in: layout(0.5))
        var date = Date()
        for _ in 0..<120 {
            drag.spring.step(to: date)
            date.addTimeInterval(1.0 / 60)
        }
        #expect(drag.spring.offset == -10)
        #expect(!drag.spring.isMoving)
    }

    @Test func cancelReturnsToTheCommittedPosition() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = SplitDividerDrag()
        let committed = layout(task.splitFraction)
        drag.move(toDividerX: 600, in: committed)
        drag.cancel(committed: committed)
        #expect(drag.rawFraction == nil)
        #expect(task.splitFraction == 0.5)
        #expect(committed.movingDivider(by: drag.spring.offset).dividerX == (reducesMotion ? 750 : 600))
    }

    @Test func aGrabDuringTheSettleStartsWhereTheDividerIsDrawn() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = SplitDividerDrag()
        drag.begin(in: task)
        drag.move(toDividerX: 760, in: layout(0.5))
        let start = Date()
        drag.spring.step(to: start)
        drag.spring.step(to: start.addingTimeInterval(1.0 / 60))
        drag.end(in: task, layout: layout(0.5))
        let drawn = try #require(layout(task.splitFraction).movingDivider(by: drag.spring.offset).dividerX)
        drag.begin(in: task)
        #expect(drag.spring.offset == 0)
        drag.move(toDividerX: drawn + 5, in: layout(task.splitFraction))
        #expect(drag.rawFraction == Double(drawn + 5) / 1500)
    }

    @Test func clearDropsTheOffsetAtOnce() {
        let drag = SplitDividerDrag()
        drag.move(toDividerX: 760, in: layout(0.5))
        drag.clear()
        #expect(drag.rawFraction == nil)
        #expect(drag.spring.offset == 0)
        #expect(!drag.spring.isMoving)
    }

    @Test func movingTheDividerHoldsEachPaneToItsFloor() {
        #expect(layout(0.5).movingDivider(by: 10).dividerX == 760)
        #expect(layout(0.5).movingDivider(by: -1000).dividerX == 360)
        #expect(layout(0.5).movingDivider(by: 0.4).dividerX == 750)
    }
}
