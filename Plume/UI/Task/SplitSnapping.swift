import AppKit
import Foundation
import SwiftUI

/// The divider positions a split snaps to, and how it springs there. All
/// widths are in points, measured as the leading pane's width.
nonisolated enum SplitSnapping {
    static let ratios: [Double] = [1.0 / 3, 1.0 / 2, 2.0 / 3]
    /// The full width of each snap region, centered on its snap point.
    static let regionWidth: CGFloat = 32
    static let spring = Spring(duration: 0.3, bounce: 0)

    /// Where a divider dragged to `leading` settles: the snap point whose
    /// region holds it, or `leading` itself. A snap point the pane floors
    /// make unreachable never snaps, and regions shrink so they never
    /// overlap or cover more than half the range the divider can move in.
    static func snappedLeadingWidth(
        _ leading: CGFloat, available: CGFloat, minimumPaneWidth: CGFloat, regionWidth: CGFloat = regionWidth
    ) -> CGFloat {
        let low = minimumPaneWidth
        let high = available - minimumPaneWidth
        guard high > low else { return leading }
        let points = ratios.map { (available * CGFloat($0)).rounded() }.filter { (low...high).contains($0) }
        var halfRegion = min(regionWidth / 2, (high - low) / 4)
        for (lower, upper) in zip(points, points.dropFirst()) {
            halfRegion = min(halfRegion, (upper - lower) / 2 - 1)
        }
        guard let nearest = points.min(by: { abs($0 - leading) < abs($1 - leading) }),
              abs(nearest - leading) <= halfRegion
        else { return leading }
        return nearest
    }
}

/// A divider drag in progress, and the spring that eases what is drawn from
/// the pointer's position toward the snapped one. What is drawn is the raw
/// position plus `spring.offset`, whose target is snapped minus raw.
@MainActor
@Observable
final class SplitDividerDrag {
    /// Where the pointer has the divider, written to the task once on release.
    private(set) var rawFraction: Double?
    let spring = SnapSpring()
    /// The task the drag and spring belong to, so another task never draws them.
    private(set) var taskID: UUID?

    /// The grab starts from where the divider is drawn, so a settling spring
    /// stops there rather than leaving the divider off the pointer.
    func begin(in task: WorkTask) {
        taskID = task.id
        spring.stop()
    }

    /// `layout` supplies only the width and pane floors.
    func move(toDividerX x: CGFloat, in layout: SplitLayout) {
        rawFraction = layout.fraction(forDividerAt: x.rounded())
        guard let (raw, snapped) = leadingWidths(in: layout) else { return }
        spring.retarget(snapped - raw)
    }

    /// Commits the snapped position, not the one mid-spring, and keeps the
    /// divider where it is drawn so the spring settles from there.
    func end(in task: WorkTask, layout: SplitLayout) {
        guard let (raw, snapped) = leadingWidths(in: layout) else { return }
        TaskStore.setSplitFraction(layout.fraction(forDividerAt: snapped), in: task)
        rawFraction = nil
        spring.rebase(by: snapped - raw)
    }

    /// Springs back to the committed position.
    func cancel(committed: SplitLayout) {
        guard let (raw, _) = leadingWidths(in: committed), let committedLeading = committed.dividerX else { return }
        rawFraction = nil
        spring.rebase(by: committedLeading - raw)
    }

    /// Commits an even split and springs there from where the divider is drawn.
    func resetToEven(in task: WorkTask, live: SplitLayout) {
        taskID = task.id
        rawFraction = nil
        TaskStore.setSplitFraction(0.5, in: task)
        guard let drawn = live.dividerX,
              let even = SplitLayout(
                  paneCount: 2, fraction: 0.5, width: live.width, minimumPaneWidth: live.minimumPaneWidth
              ).dividerX
        else { return spring.stop() }
        spring.stop()
        spring.rebase(by: even - drawn)
    }

    /// Drops the drag and the spring with no animation, as a task switch does.
    func clear() {
        taskID = nil
        rawFraction = nil
        spring.stop()
    }

    /// Measured against `layout`'s current width, so a resize mid-drag
    /// still commits a snap point of the new width.
    private func leadingWidths(in layout: SplitLayout) -> (raw: CGFloat, snapped: CGFloat)? {
        guard let rawFraction else { return nil }
        let raw = layout.clampedDividerX((layout.availableWidth * CGFloat(rawFraction)).rounded())
        let snapped = SplitSnapping.snappedLeadingWidth(
            raw, available: layout.availableWidth, minimumPaneWidth: layout.minimumPaneWidth
        )
        return (raw, snapped)
    }
}

/// A time-based spring for one value in points, stepped by `SnapSpringClock`.
@MainActor
@Observable
final class SnapSpring {
    private(set) var offset: CGFloat = 0
    private(set) var isMoving = false

    @ObservationIgnored private var target: CGFloat = 0
    @ObservationIgnored private var velocity: Double = 0
    @ObservationIgnored private var lastStep: Date?

    func retarget(_ newTarget: CGFloat) {
        target = newTarget
        settleOrStart()
    }

    /// Moves the base the offset is measured from by `delta`, leaving what
    /// is drawn unchanged, and heads for zero.
    func rebase(by delta: CGFloat) {
        offset -= delta
        target = 0
        settleOrStart()
    }

    func stop() {
        offset = 0
        target = 0
        velocity = 0
        lastStep = nil
        isMoving = false
    }

    func step(to date: Date) {
        guard isMoving else { return }
        defer { lastStep = date }
        guard let lastStep else { return }
        // A stall shouldn't jump the divider to the end.
        let delta = min(date.timeIntervalSince(lastStep), 0.1)
        guard delta > 0 else { return }
        var value = Double(offset)
        SplitSnapping.spring.update(value: &value, velocity: &velocity, target: Double(target), deltaTime: delta)
        if abs(value - Double(target)) < 0.25, abs(velocity) < 2 {
            finish()
        } else {
            offset = CGFloat(value)
        }
    }

    private func settleOrStart() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || offset == target {
            finish()
        } else if !isMoving {
            lastStep = nil
            isMoving = true
        }
    }

    private func finish() {
        offset = target
        velocity = 0
        lastStep = nil
        isMoving = false
    }
}

/// Steps a `SnapSpring` once per frame while it moves, and not at all otherwise.
struct SnapSpringClock: View {
    let spring: SnapSpring

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !spring.isMoving)) { context in
            Color.clear.onChange(of: context.date) { _, date in spring.step(to: date) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
