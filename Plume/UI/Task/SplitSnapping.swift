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
    static let snapOut = Spring(duration: 0.45, bounce: 0)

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
/// Entering a snap region pins the divider: it springs onto the snap point
/// with the speed it had, stops dead there, and the pointer moving inside the
/// region doesn't move it. Leaving the region eases it from where it was
/// drawn to the pointer. It is always drawn between those two, so it can't
/// jump past the pointer or fall back, whichever way the pointer goes.
@MainActor
@Observable
final class SplitDividerDrag {
    private enum Motion: Equatable {
        /// The spring's value is the divider's position.
        case pinned(to: CGFloat)
        /// The spring's value is how much of the way from `anchor` to the
        /// base the divider has covered, from 0 to 1.
        case catchingUp(from: CGFloat)
    }

    /// Where the pointer has the divider, written to the task once on release.
    private(set) var rawFraction: Double?
    let spring = SnapSpring()
    /// The task the drag and spring belong to, so another task never draws them.
    private(set) var taskID: UUID?
    /// Nil while the divider follows the pointer exactly.
    private var motion: Motion?
    /// The leading width the offset is measured from: the pointer's during a
    /// drag, the committed one after it.
    private(set) var base: CGFloat = 0

    /// What to move the divider by from where the pointer, or the committed
    /// fraction, puts it.
    var offset: CGFloat {
        switch motion {
        case nil: 0
        case .pinned: spring.value - base
        case .catchingUp(let anchor): (anchor - base) * (1 - spring.value)
        }
    }

    /// `dividerX` is where the divider is drawn, so a grab stops a settling
    /// divider there, and a first move into a snap region snaps from there.
    func begin(taskID: UUID, atDividerX dividerX: CGFloat) {
        self.taskID = taskID
        motion = nil
        base = dividerX
        spring.stop()
    }

    /// `layout` supplies only the width and pane floors. `pointerVelocity` is
    /// in points per second.
    func move(toDividerX x: CGFloat, velocity pointerVelocity: CGFloat, in layout: SplitLayout) {
        rawFraction = layout.fraction(forDividerAt: x.rounded())
        guard let (raw, point) = leadingWidths(in: layout) else { return }
        let drawn = base + offset
        let drawnVelocity = drawnVelocity(pointerVelocity: pointerVelocity)
        base = raw
        if let point {
            guard motion != .pinned(to: point) else { return }
            motion = .pinned(to: point)
            spring.start(
                from: drawn, velocity: Self.velocity(drawnVelocity, toward: point - drawn),
                to: point, with: SplitSnapping.snapIn, tolerance: 0.25
            )
        } else if case .pinned = motion {
            motion = .catchingUp(from: drawn)
            let gap = raw - drawn
            spring.start(
                from: 0, velocity: gap == 0 ? 0 : Self.velocity(drawnVelocity, toward: gap) / gap,
                to: 1, with: SplitSnapping.snapOut, tolerance: 0.002
            )
        }
    }

    /// Commits the snap point when the divider is pinned. The spring carries
    /// on from where the divider is drawn.
    func end(in task: WorkTask, layout: SplitLayout) {
        guard let (raw, point) = leadingWidths(in: layout) else { return }
        let committed = point ?? raw
        TaskStore.setSplitFraction(layout.fraction(forDividerAt: committed), in: task)
        rawFraction = nil
        base = committed
        // A resize since the last move can have moved the snap point.
        if case .pinned(let pinned) = motion, pinned != committed {
            motion = nil
            spring.stop()
        }
    }

    /// Returns to the committed position. This and `resetToEven` jump rather
    /// than spring: either can cross the whole width, and every frame of a
    /// spring resizes the panes' terminals.
    func cancel() {
        rawFraction = nil
        motion = nil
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

    /// A flick shouldn't arrive at a snap point implausibly fast.
    private static let maximumVelocity: CGFloat = 3000

    private func drawnVelocity(pointerVelocity: CGFloat) -> CGFloat {
        let pointerVelocity = min(max(pointerVelocity, -Self.maximumVelocity), Self.maximumVelocity)
        return switch motion {
        case nil: pointerVelocity
        case .pinned: spring.velocity
        case .catchingUp(let anchor): pointerVelocity * spring.value + (base - anchor) * spring.velocity
        }
    }

    /// `velocity`, or 0 when it points away from where the divider is headed.
    private static func velocity(_ velocity: CGFloat, toward distance: CGFloat) -> CGFloat {
        velocity * distance > 0 ? velocity : 0
    }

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

/// A time-based spring for one value, stepped by `SnapSpringClock`. It stops
/// dead on reaching its target, however fast it arrives.
@MainActor
@Observable
final class SnapSpring {
    private(set) var value: CGFloat = 0
    private(set) var isMoving = false
    /// Per second, in the value's own unit.
    @ObservationIgnored private(set) var velocity: CGFloat = 0

    @ObservationIgnored private var target: CGFloat = 0
    @ObservationIgnored private var tolerance: CGFloat = 0
    @ObservationIgnored private var lastStep: Date?
    @ObservationIgnored private var spring = SplitSnapping.snapIn

    /// The spring finishes within `tolerance` of the target.
    func start(
        from newValue: CGFloat, velocity newVelocity: CGFloat, to newTarget: CGFloat,
        with newSpring: Spring, tolerance newTolerance: CGFloat
    ) {
        spring = newSpring
        tolerance = newTolerance
        value = newValue
        velocity = newVelocity
        target = newTarget
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || value == target {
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
        var next = value
        spring.update(value: &next, velocity: &velocity, target: target, deltaTime: delta)
        let crossed = (next < target) != (value < target)
        if crossed || abs(next - target) < tolerance {
            finish()
        } else {
            value = next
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
