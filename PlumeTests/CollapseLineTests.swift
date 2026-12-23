import CoreGraphics
import Testing
@testable import Plume

/// The lit part of a collapse line stays within each drawn length, its fade
/// stops stay ordered, and a finished spread reaches both ends of the line.
@MainActor
struct CollapseLineTests {
    @Test(arguments: [0, 5, 14, 40, 200, CGFloat.infinity])
    func litStrokeStaysWithinTheLength(reach: CGFloat) {
        let frame = CGRect(x: 0, y: 100, width: 1, height: 60)
        for originY: CGFloat in [40, 100, 130, 160, 220] {
            guard let lit = CollapseLineLitStroke(originY: originY, reach: reach, frame: frame) else { continue }
            #expect(lit.top >= 0)
            #expect(lit.bottom <= frame.height)
            #expect(lit.top < lit.bottom)
            #expect(lit.stopLocations == lit.stopLocations.sorted())
            #expect(lit.stopLocations.allSatisfy { (0...1).contains($0) })
        }
    }

    @Test func finishedSpreadIsSolidToTheFarEnd() throws {
        let spans: [ClosedRange<CGFloat>] = [100...160, 170...300]
        let reach = CollapseLineHighlight.spreadReach(from: 120, over: spans)
        let lit = try #require(CollapseLineLitStroke(
            originY: 120, reach: reach, frame: CGRect(x: 0, y: 170, width: 1, height: 130)
        ))
        let fullColorEnd = lit.spreadBottom - lit.fadeFraction * (lit.spreadBottom - lit.spreadTop)
        #expect(fullColorEnd >= lit.bottom - 0.001)
    }
}
