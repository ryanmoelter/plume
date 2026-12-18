import CoreGraphics
import QuartzCore
import Testing

@testable import Plume

/// Over one distance and one duration, an outgoing view leaves at the speed
/// the incoming one arrives with. The exit starts at rest and the entry ends
/// at rest. Slopes are checked both from the control points and numerically
/// on the curve itself.
@MainActor
struct SwitchEasingTests {
    /// Ease-in ends, and ease-out starts, at 1 / 0.58.
    @Test func theHalvesMeetAtOneSlope() {
        #expect(abs(SwitchEasing.exit.endSlope - 1 / 0.58) < 1e-9)
        #expect(abs(SwitchEasing.entry.startSlope - SwitchEasing.exit.endSlope) < 1e-9)
    }

    @Test func theControlPointsAreTheSystemCurves() {
        for curve in [SwitchEasing.exit, SwitchEasing.entry, SwitchEasing.fade] {
            var c1: [Float] = [0, 0], c2: [Float] = [0, 0]
            curve.timingFunction.getControlPoint(at: 1, values: &c1)
            curve.timingFunction.getControlPoint(at: 2, values: &c2)
            #expect(abs(Double(c1[0]) - curve.c1.x) < 1e-6 && abs(Double(c1[1]) - curve.c1.y) < 1e-6)
            #expect(abs(Double(c2[0]) - curve.c2.x) < 1e-6 && abs(Double(c2[1]) - curve.c2.y) < 1e-6)
        }
    }

    @Test func exitStartsAndEntryEndsAtRest() {
        #expect(SwitchEasing.exit.startSlope == 0)
        #expect(SwitchEasing.entry.endSlope == 0)
    }

    @Test func theSlopesHoldOnTheCurveItself() {
        let h = 1e-6
        let exitEnd = (1 - Self.progress(SwitchEasing.exit, at: 1 - h)) / h
        let entryStart = Self.progress(SwitchEasing.entry, at: h) / h
        #expect(abs(exitEnd - SwitchEasing.exit.endSlope) < 2e-2)
        #expect(abs(entryStart - SwitchEasing.entry.startSlope) < 2e-2)
    }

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
