import CoreGraphics
import Testing

@testable import Plume

/// How a table's columns share a width too narrow for all of them: the widest
/// give way first, down to the next widest, so narrow columns keep theirs.
struct TableLayoutTests {
    private func fitted(_ ideal: [CGFloat], into available: CGFloat?) -> [CGFloat] {
        TableLayout(columnCount: ideal.count).fitted(ideal, into: available)
    }

    @Test(arguments: [nil, 160, 500] as [CGFloat?])
    func columnsThatFitKeepTheirIdealWidths(available: CGFloat?) {
        #expect(fitted([40, 100, 20], into: available) == [40, 100, 20])
    }

    @Test func onlyTheWidestColumnShrinksWhileItStaysWidest() {
        #expect(fitted([40, 300, 60], into: 250) == [40, 150, 60])
    }

    @Test func theWidestColumnsLevelOffBeforeANarrowOneShrinks() {
        #expect(fitted([40, 300, 200], into: 240) == [40, 100, 100])
    }

    @Test func columnsAllOfOneWidthShrinkEvenly() {
        #expect(fitted([100, 100, 100], into: 150) == [50, 50, 50])
    }

    @Test func everyColumnShrinksOnceNoneIsNarrower() {
        #expect(fitted([40, 300, 200], into: 90) == [30, 30, 30])
    }

    @Test func aColumnNeverGoesBelowZero() {
        #expect(fitted([10, 10], into: -20) == [0, 0])
    }
}
