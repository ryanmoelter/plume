import AppKit
import Foundation
import SwiftUI

/// The divider positions a split snaps to, and how it springs there. All
/// widths are in points, measured as the leading pane's width.
nonisolated enum SplitSnapping {
    static let ratios: [Double] = [1.0 / 3, 1.0 / 2, 2.0 / 3]
    /// The full width of each snap region, centered on its snap point.
    static let regionWidth: CGFloat = 64
    /// Onto a snap point. Leaving one is slower, so the point reads as a
    /// notch the divider has to be pulled out of.
    static let snapIn = Spring(duration: 0.2, bounce: 0)
    static let snapOut = Spring(duration: 0.6, bounce: 0)

    /// Where a divider dragged to `leading` settles: the snap point whose
    /// region holds it, or `leading` itself.
    static func snappedLeadingWidth(
        _ leading: CGFloat, available: CGFloat, minimumPaneWidth: CGFloat, regionWidth: CGFloat = regionWidth
    ) -> CGFloat {
        snapPoint(for: leading, available: available, minimumPaneWidth: minimumPaneWidth, regionWidth: regionWidth)
            ?? leading
    }

    /// The snap point whose region holds `leading`, if any. A snap point the
    /// pane floors make unreachable never snaps, and regions shrink so they
    /// never overlap and none covers more than half the range the divider
    /// can move in.
    static func snapPoint(
        for leading: CGFloat, available: CGFloat, minimumPaneWidth: CGFloat, regionWidth: CGFloat = regionWidth
    ) -> CGFloat? {
        let low = minimumPaneWidth
        let high = available - minimumPaneWidth
        guard high > low else { return nil }
        let points = ratios.map { (available * CGFloat($0)).rounded() }.filter { (low...high).contains($0) }
        var halfRegion = min(regionWidth / 2, (high - low) / 4)
        for (lower, upper) in zip(points, points.dropFirst()) {
            halfRegion = min(halfRegion, (upper - lower) / 2 - 1)
        }
        guard let nearest = points.min(by: { abs($0 - leading) < abs($1 - leading) }),
              abs(nearest - leading) <= halfRegion
        else { return nil }
        return nearest
    }
}

/// A divider drag in progress, and the spring that moves what is drawn.
///
/// Entering a snap region pins the divider: the spring runs on its position,
/// toward the snap point, and the pointer moving inside the region doesn't
/// move it. Leaving the region springs the gap between the divider and the
/// pointer back to zero, so the divider catches up. Velocity carries across
/// both hand-overs so nothing hitches, and a snap stops dead on its point
/// rather than overshooting it.
@MainActor
@Observable
final class SplitDividerDrag {
    /// Where the pointer has the divider, written to the task once on release.
    private(set) var rawFraction: Double?
    let spring = SnapSpring()
    /// The task the drag and spring belong to, so another task never draws them.
    private(set) var taskID: UUID?
    /// The snap point the divider is pinned to. While set, the spring's value
    /// is the divider's position; otherwise it is the offset from the base.
    private(set) var pinned: CGFloat?
    /// The leading width the offset is measured from: the pointer's during a
    /// drag, the committed one after it.
    private(set) var base: CGFloat = 0
    /// Where the pointer had the divider at the last move, which is where
    /// it is drawn now. A snap starts from there, not from the new pointer
    /// position, which can already be past the snap point.
    private var previousRaw: CGFloat?
    /// While catching up, the divider moves only toward the pointer. Pointer
    /// events arrive in steps, and between them the spring alone would
    /// drift the divider backward.
    @ObservationIgnored private var catchUpDirection: CGFloat = 0
    @ObservationIgnored private var lastDrawn: CGFloat = 0

    /// What to move the divider by from where the pointer, or the committed
    /// fraction, puts it.
    var offset: CGFloat {
        pinned == nil ? spring.value : spring.value - base
    }

    /// The grab starts from where the divider is drawn, `dividerX`, so a
    /// settling spring stops there rather than leaving the divider off the
    /// pointer, and a first move into a snap region snaps from there.
    func begin(in task: WorkTask, atDividerX dividerX: CGFloat) {
        taskID = task.id
        pinned = nil
        previousRaw = dividerX
        spring.stop()
    }

    /// `layout` supplies only the width and pane floors. `velocity` is the
    /// pointer's, in points per second.
    func move(toDividerX x: CGFloat, velocity: CGFloat, in layout: SplitLayout) {
        rawFraction = layout.fraction(forDividerAt: x.rounded())
        guard let (raw, point) = leadingWidths(in: layout) else { return }
        let drawn = pinned == nil ? (previousRaw ?? raw) + spring.value : spring.value
        let pointerVelocity = Double(min(max(velocity, -Self.maximumVelocity), Self.maximumVelocity))
        let drawnVelocity = pinned == nil ? pointerVelocity + spring.velocity : spring.velocity
        base = raw
        previousRaw = raw
        switch (pinned, point) {
        case (nil, let point?):
            pinned = point
            spring.start(from: drawn, velocity: drawnVelocity, to: point, with: SplitSnapping.snapIn, stoppingAtTarget: true)
        case (_?, nil):
            pinned = nil
            catchUpDirection = raw > drawn ? 1 : -1
            lastDrawn = drawn
            spring.start(
                from: drawn - raw, velocity: drawnVelocity - pointerVelocity, to: 0, with: SplitSnapping.snapOut,
                limitedBy: { [weak self] in self?.towardThePointer($0) ?? $0 }
            )
        case (let old?, let point?) where old != point:
            pinned = point
            spring.start(from: drawn, velocity: drawnVelocity, to: point, with: SplitSnapping.snapIn, stoppingAtTarget: true)
        default:
            break
        }
    }

    /// Commits the snap point when the divider is pinned, and keeps it where
    /// it is drawn so the spring settles from there.
    func end(in task: WorkTask, layout: SplitLayout) {
        guard let (raw, point) = leadingWidths(in: layout) else { return }
        let committed = point ?? raw
        TaskStore.setSplitFraction(layout.fraction(forDividerAt: committed), in: task)
        rawFraction = nil
        if pinned != nil {
            spring.start(
                from: spring.value - committed, velocity: spring.velocity, to: 0, with: SplitSnapping.snapIn,
                stoppingAtTarget: true
            )
        } else {
            spring.start(from: raw + spring.value - committed, velocity: spring.velocity, to: 0, with: SplitSnapping.snapOut)
        }
        pinned = nil
        base = committed
    }

    /// Returns to the committed position. This and `resetToEven` jump rather
    /// than spring: either can cross the whole width, and every frame of a
    /// spring resizes the panes' terminals.
    func cancel() {
        rawFraction = nil
        pinned = nil
        previousRaw = nil
        spring.stop()
    }

    func resetToEven(in task: WorkTask) {
        cancel()
        TaskStore.setSplitFraction(0.5, in: task)
    }

    /// Drops the drag and the spring with no animation, as a task switch does.
    func clear() {
        taskID = nil
        cancel()
    }

    /// Returns `offset` itself unless it would move the divider backward.
    private func towardThePointer(_ offset: CGFloat) -> CGFloat {
        let floor = catchUpDirection > 0 ? min(lastDrawn, base) : max(lastDrawn, base)
        let drawn = base + offset
        guard catchUpDirection > 0 ? drawn < floor : drawn > floor else {
            lastDrawn = drawn
            return offset
        }
        lastDrawn = floor
        return floor - base
    }

    /// A flick shouldn't arrive at a snap point implausibly fast.
    private static let maximumVelocity: CGFloat = 3000

    /// Measured against `layout`'s current width, so a resize mid-drag
    /// still commits a snap point of the new width.
    private func leadingWidths(in layout: SplitLayout) -> (raw: CGFloat, point: CGFloat?)? {
        guard let rawFraction else { return nil }
        let raw = layout.clampedDividerX((layout.availableWidth * CGFloat(rawFraction)).rounded())
        let point = SplitSnapping.snapPoint(
            for: raw, available: layout.availableWidth, minimumPaneWidth: layout.minimumPaneWidth
        )
        return (raw, point)
    }
}

/// A time-based spring for one value in points, stepped by `SnapSpringClock`.
@MainActor
@Observable
final class SnapSpring {
    private(set) var value: CGFloat = 0
    private(set) var isMoving = false
    /// Points per second.
    @ObservationIgnored private(set) var velocity: Double = 0

    @ObservationIgnored private var target: CGFloat = 0
    @ObservationIgnored private var lastStep: Date?
    @ObservationIgnored private var spring = SplitSnapping.snapIn
    @ObservationIgnored private var stopsAtTarget = false
    @ObservationIgnored private var limit: ((CGFloat) -> CGFloat)?

    /// With `stoppingAtTarget`, the value stops dead on reaching the target
    /// instead of overshooting it, however fast it arrives.
    func start(
        from newValue: CGFloat, velocity newVelocity: Double, to newTarget: CGFloat, with newSpring: Spring,
        stoppingAtTarget: Bool = false, limitedBy newLimit: ((CGFloat) -> CGFloat)? = nil
    ) {
        spring = newSpring
        stopsAtTarget = stoppingAtTarget
        limit = newLimit
        value = newValue
        velocity = newVelocity
        target = newTarget
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || (value == target && (velocity == 0 || stopsAtTarget)) {
            finish()
        } else if !isMoving {
            // From now, so the first frame already moves rather than holding still.
            lastStep = Date()
            isMoving = true
        }
    }

    func stop() {
        target = 0
        finish()
    }

    func step(to date: Date) {
        guard isMoving else { return }
        defer { lastStep = date }
        guard let lastStep else { return }
        // A stall shouldn't jump the divider to the end.
        let delta = min(date.timeIntervalSince(lastStep), 0.1)
        guard delta > 0 else { return }
        var next = Double(value)
        spring.update(value: &next, velocity: &velocity, target: Double(target), deltaTime: delta)
        if let limited = limit.map({ Double($0(CGFloat(next))) }), limited != next {
            next = limited
            velocity = 0
        }
        let crossed = (next - Double(target)).sign != (Double(value) - Double(target)).sign
        if (stopsAtTarget && crossed) || (abs(next - Double(target)) < 0.25 && abs(velocity) < 2) {
            finish()
        } else {
            value = CGFloat(next)
        }
    }

    private func finish() {
        value = target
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
