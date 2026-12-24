import Foundation
import Testing
@testable import Plume

struct SpacingScaleTests {
    private func steps(_ base: CGFloat) -> [CGFloat] {
        let scale = SpacingScale(base: base)
        return [
            scale.xxxs, scale.xxs, scale.xs, scale.s, scale.base,
            scale.l, scale.xl, scale.xxl, scale.xxxl, scale.xxxxl
        ]
    }

    @Test func theStepsAtBaseSixteen() {
        #expect(steps(16) == [2, 4, 8, 12, 16, 24, 32, 48, 64, 96])
    }

    @Test(arguments: [11, 13, 16, 28] as [CGFloat])
    func everyStepIsAWholePointAboveTheOneBefore(base: CGFloat) {
        let steps = steps(base)
        #expect(steps.allSatisfy { $0 == $0.rounded() })
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 < $1 })
    }
}
