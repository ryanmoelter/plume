import CoreGraphics
import Testing

@testable import Plume

/// The exit curve ends at the slope the entry curve starts with, so an
/// outgoing view leaves at the speed the incoming one arrives with. The
/// exit starts at rest and the entry ends at rest. Slopes are checked both
/// from the control points and numerically on the curve itself.
@MainActor
struct SwitchEasingTests {
    @Test func exitEndsAtTheEntrysStartingSlope() {
        #expect(abs(SwitchEasing.exit.endSlope - SwitchEasing.entry.startSlope) < 1e-9)
        #expect(SwitchEasing.exit.endSlope > 1)
    }

    @Test func exitStartsAndEntryEndsAtRest() {
        #expect(SwitchEasing.exit.startSlope == 0)
        #expect(SwitchEasing.entry.endSlope == 0)
    }

    @Test func theSlopesHoldOnTheCurveItself() {
        let h = 1e-4
        let exitEnd = (1 - Self.progress(SwitchEasing.exit, at: 1 - h)) / h
        let entryStart = Self.progress(SwitchEasing.entry, at: h) / h
        #expect(abs(exitEnd - SwitchEasing.exit.endSlope) < 1e-2)
        #expect(abs(entryStart - exitEnd) < 1e-2)
    }

    /// The task switch's shrink and grow cover the same distance over the
    /// same duration, so matching slopes mean matching speeds.
    @Test func aTaskSwitchLeavesAtTheSpeedItArrives() {
        let distance = Double(1 - SwitchTransitionStyle.taskScale)
        let outSpeed = SwitchEasing.exit.endSlope * distance / SwitchTransitionStyle.taskDuration
        let inSpeed = SwitchEasing.entry.startSlope * distance / SwitchTransitionStyle.taskDuration
        #expect(abs(outSpeed - inSpeed) < 1e-9)
    }

    @Test func aTabSwitchLeavesAtTheSpeedItArrives() {
        let distance = Double(SwitchTransitionStyle.tabOffset)
        let outSpeed = SwitchEasing.exit.endSlope * distance / SwitchTransitionStyle.tabDuration
        let inSpeed = SwitchEasing.entry.startSlope * distance / SwitchTransitionStyle.tabDuration
        #expect(abs(outSpeed - inSpeed) < 1e-9)
    }

    @Test func reversingTwiceGivesTheSameCurve() {
        #expect(SwitchEasing.exit.reversed.reversed == SwitchEasing.exit)
    }

    /// The curve's progress at time `x`, found by bisecting its parameter.
    private static func progress(_ curve: SwitchEasing.Curve, at x: Double) -> Double {
        func bezier(_ p1: Double, _ p2: Double, _ t: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t
        }
        var low = 0.0, high = 1.0
        for _ in 0..<80 {
            let mid = (low + high) / 2
            if bezier(curve.c1.x, curve.c2.x, mid) < x { low = mid } else { high = mid }
        }
        return bezier(curve.c1.y, curve.c2.y, (low + high) / 2)
    }
}
