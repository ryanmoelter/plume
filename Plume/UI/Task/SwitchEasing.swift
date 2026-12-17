import QuartzCore
import SwiftUI

/// The curves every switch animation uses, for Core Animation and SwiftUI
/// alike.
///
/// `exit` accelerates out and `entry` decelerates in. Each is the other
/// turned half a turn about the curve's center, so an exit ends at the slope
/// the entry starts with. Over the same distance and duration, the outgoing
/// view leaves at the speed the incoming one arrives with, and the two halves
/// read as one motion split by the load. `fade` is for opacity alone.
enum SwitchEasing {
    struct Curve: Equatable {
        let c1: CGPoint
        let c2: CGPoint

        var timingFunction: CAMediaTimingFunction {
            CAMediaTimingFunction(controlPoints: Float(c1.x), Float(c1.y), Float(c2.x), Float(c2.y))
        }

        var unitCurve: UnitCurve {
            .bezier(startControlPoint: UnitPoint(x: c1.x, y: c1.y), endControlPoint: UnitPoint(x: c2.x, y: c2.y))
        }

        func animation(duration: TimeInterval) -> Animation {
            .timingCurve(unitCurve, duration: duration)
        }

        /// Progress per unit of time at the start, as a multiple of the
        /// average speed.
        var startSlope: Double { c1.x == 0 ? .infinity : c1.y / c1.x }
        var endSlope: Double { c2.x == 1 ? .infinity : (1 - c2.y) / (1 - c2.x) }

        /// The curve turned half a turn: `reversed(t) = 1 - self(1 - t)`.
        var reversed: Curve {
            Curve(c1: CGPoint(x: 1 - c2.x, y: 1 - c2.y), c2: CGPoint(x: 1 - c1.x, y: 1 - c1.y))
        }
    }

    static let exit = Curve(c1: CGPoint(x: 0.4, y: 0), c2: CGPoint(x: 0.8, y: 0.5))
    static let entry = exit.reversed
    static let fade = Curve(c1: CGPoint(x: 0.42, y: 0), c2: CGPoint(x: 0.58, y: 1))
}
