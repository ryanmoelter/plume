import QuartzCore
import SwiftUI

/// The curves every switch animation uses, for Core Animation and SwiftUI
/// alike: the system's ease-in for what leaves, ease-out for what arrives,
/// and ease-in-ease-out for a fade in place.
///
/// Ease-in ends at the slope ease-out starts with, so over one distance and
/// one duration the outgoing view leaves at the speed the incoming one
/// arrives with, and the two halves read as one motion split by the load.
enum SwitchEasing {
    struct Curve: Equatable {
        let name: CAMediaTimingFunctionName
        let c1: CGPoint
        let c2: CGPoint

        var timingFunction: CAMediaTimingFunction { CAMediaTimingFunction(name: name) }

        func animation(duration: TimeInterval) -> Animation {
            switch name {
            case .easeIn: .easeIn(duration: duration)
            case .easeOut: .easeOut(duration: duration)
            default: .easeInOut(duration: duration)
            }
        }

        /// Progress per unit of time at the start, as a multiple of the
        /// average speed. A control point on its end point leaves the
        /// tangent to the other one.
        var startSlope: Double {
            let p = c1 == .zero ? c2 : c1
            return p.x == 0 ? .infinity : p.y / p.x
        }

        var endSlope: Double {
            let p = c2 == CGPoint(x: 1, y: 1) ? c1 : c2
            return p.x == 1 ? .infinity : (1 - p.y) / (1 - p.x)
        }
    }

    static let exit = Curve(name: .easeIn, c1: CGPoint(x: 0.42, y: 0), c2: CGPoint(x: 1, y: 1))
    static let entry = Curve(name: .easeOut, c1: .zero, c2: CGPoint(x: 0.58, y: 1))
    static let fade = Curve(name: .easeInEaseOut, c1: CGPoint(x: 0.42, y: 0), c2: CGPoint(x: 0.58, y: 1))
}
