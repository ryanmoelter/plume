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

    private func grab(at dividerX: CGFloat) -> SplitDividerDrag {
        let drag = SplitDividerDrag()
        drag.begin(taskID: UUID(), atDividerX: dividerX)
        return drag
    }

    private func drawn(_ drag: SplitDividerDrag) -> CGFloat { drag.base + drag.offset }

    /// Where the divider is drawn on each of `count` frames.
    private func frames(_ drag: SplitDividerDrag, count: Int = 120) -> [CGFloat] {
        let start = Date()
        return (0..<count).map { frame in
            drag.spring.step(to: start.addingTimeInterval(Double(frame) / 60))
            return drawn(drag)
        }
    }

    private var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    @Test func releaseCommitsTheSnappedPosition() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = grab(at: 700)
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        #expect(drag.rawFraction == 760.0 / 1500)
        drag.end(in: task, layout: layout(0.5))
        #expect(drag.rawFraction == nil)
        #expect(layout(task.splitFraction).dividerX == 750)
    }

    @Test func releaseKeepsTheDividerWhereItIsDrawn() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = grab(at: 700)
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
        let drag = grab(at: 700)
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        #expect(frames(drag).last == 750)
        #expect(!drag.spring.isMoving)
    }

    @Test func cancelReturnsToTheCommittedPositionAtOnce() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = grab(at: 700)
        drag.move(toDividerX: 760, velocity: 0, in: layout(task.splitFraction))
        drag.cancel()
        #expect(drag.rawFraction == nil)
        #expect(drag.offset == 0)
        #expect(task.splitFraction == 0.5)
    }

    @Test func aGrabDuringTheSettleStartsWhereTheDividerIsDrawn() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = grab(at: 700)
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        let start = Date()
        drag.spring.step(to: start)
        drag.spring.step(to: start.addingTimeInterval(1.0 / 60))
        drag.end(in: task, layout: layout(0.5))
        let drawn = try #require(layout(task.splitFraction).movingDivider(by: drag.offset).dividerX)
        drag.begin(taskID: task.id, atDividerX: drawn)
        #expect(drag.offset == 0)
        drag.move(toDividerX: drawn + 5, velocity: 0, in: layout(task.splitFraction))
        #expect(drag.rawFraction == Double(drawn + 5) / 1500)
    }

    /// A drag pinned to the half point, at rest.
    private func pinnedAtHalf() -> SplitDividerDrag {
        let drag = grab(at: 750)
        drag.move(toDividerX: 760, velocity: 0, in: layout(0.5))
        return drag
    }

    @Test func movingInsideARegionLeavesThePinnedDividerAlone() {
        let drag = pinnedAtHalf()
        drag.move(toDividerX: 768, velocity: 1000, in: layout(0.5))
        #expect(drawn(drag) == 750)
        #expect(!drag.spring.isMoving)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func enteringARegionFastStopsDeadOnTheSnapPoint() {
        let drag = grab(at: 800)
        drag.move(toDividerX: 774, velocity: -3000, in: layout(0.5))
        #expect(drawn(drag) == 800)
        let positions = frames(drag)
        #expect(positions.allSatisfy { $0 >= 750 })
        #expect(positions.last == 750)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func jumpingPastTheSnapPointSnapsFromWhereTheDividerWasDrawn() {
        let drag = grab(at: 700)
        drag.move(toDividerX: 770, velocity: 0, in: layout(0.5))
        #expect(drawn(drag) == 700)
        let positions = frames(drag)
        #expect(positions.allSatisfy { $0 <= 750 })
        #expect(positions.last == 750)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func leavingARegionEasesOutToThePointer() {
        let drag = pinnedAtHalf()
        drag.move(toDividerX: 800, velocity: 3000, in: layout(0.5))
        #expect(drawn(drag) == 750)
        let positions = frames(drag)
        #expect(zip(positions, positions.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(positions[1] - positions[0] < positions[3] - positions[2])
        #expect(positions.last == 800)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func leavingARegionSpringsSlowerThanEntering() {
        let entering = grab(at: 800)
        entering.move(toDividerX: 770, velocity: 0, in: layout(0.5))
        let leaving = pinnedAtHalf()
        leaving.move(toDividerX: 800, velocity: 0, in: layout(0.5))
        let left = 800 - frames(leaving, count: 7)[6]
        let entered = frames(entering, count: 7)[6] - 750
        #expect(left > entered)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion), arguments: [890, 800, 700, 600] as [CGFloat])
    func aPointerReversingDuringCatchUpKeepsTheDividerBetweenItAndTheSnapPoint(pointer: CGFloat) {
        let drag = pinnedAtHalf()
        drag.move(toDividerX: 900, velocity: 600, in: layout(0.5))
        _ = frames(drag, count: 10)
        drag.move(toDividerX: pointer, velocity: -3000, in: layout(0.5))
        let range = min(750, pointer)...max(750, pointer)
        #expect(range.contains(drawn(drag)))
        let positions = frames(drag)
        #expect(positions.allSatisfy(range.contains))
        #expect(positions.last == pointer)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion), arguments: [0, 1, 10])
    func releasingDuringCatchUpCarriesOnToThePointer(framesBeforeRelease: Int) throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = pinnedAtHalf()
        drag.move(toDividerX: 800, velocity: 3000, in: layout(0.5))
        _ = frames(drag, count: framesBeforeRelease)
        let before = drawn(drag)
        drag.end(in: task, layout: layout(0.5))
        #expect(drawn(drag) == before)
        let positions = frames(drag)
        #expect(zip([before] + positions, positions).allSatisfy { $0 <= $1 })
        #expect(positions.last == 800)
    }

    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func reenteringARegionDuringCatchUpSnapsFromWhereTheDividerIsDrawn() {
        let drag = pinnedAtHalf()
        drag.move(toDividerX: 900, velocity: 600, in: layout(0.5))
        _ = frames(drag, count: 10)
        drag.move(toDividerX: 790, velocity: -600, in: layout(0.5))
        let before = drawn(drag)
        drag.move(toDividerX: 780, velocity: -600, in: layout(0.5))
        #expect(drawn(drag) == before)
        let positions = frames(drag)
        #expect(positions.allSatisfy { (750...before).contains($0) })
        #expect(positions.last == 750)
    }

    @Test func releasingAfterAResizeCommitsTheNewSnapPoint() throws {
        let (task, context) = try makeTask()
        _ = context
        let drag = pinnedAtHalf()
        let wider = SplitLayout(paneCount: 2, fraction: 0.5, width: 1701, minimumPaneWidth: 360)
        drag.end(in: task, layout: wider)
        #expect(task.splitFraction == 0.5)
        #expect(drag.offset == 0)
    }

    @Test func grabbingADividerOnASnapPointKeepsItThere() {
        let drag = grab(at: 750)
        drag.move(toDividerX: 756, velocity: 1000, in: layout(0.5))
        #expect(drawn(drag) == 750)
        #expect(!drag.spring.isMoving)
    }

    @Test func clearDropsTheOffsetAtOnce() {
        let drag = grab(at: 700)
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
