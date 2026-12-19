import Foundation
import Testing
@testable import Plume

struct DiffSplitPairingTests {
    static func context(_ old: Int, _ new: Int) -> DiffLine {
        DiffLine(kind: .context, text: "same \(new)", oldNumber: old, newNumber: new)
    }

    static func removed(_ old: Int, _ text: String? = nil) -> DiffLine {
        DiffLine(kind: .removed, text: text ?? "old \(old)", oldNumber: old, newNumber: nil)
    }

    static func added(_ new: Int, _ text: String? = nil) -> DiffLine {
        DiffLine(kind: .added, text: text ?? "new \(new)", oldNumber: nil, newNumber: new)
    }

    @Test func contextSitsOnBothSidesAndUnevenRunsLeaveTheTailEmpty() {
        let lines = [
            Self.context(1, 1),
            Self.removed(2), Self.removed(3), Self.removed(4),
            Self.added(2),
            Self.context(5, 3),
            Self.added(4), Self.added(5),
        ]
        #expect(DiffSplitPairing.pairs(lines) == [
            .init(left: 0, right: 0),
            .init(left: 1, right: 4),
            .init(left: 2, right: nil),
            .init(left: 3, right: nil),
            .init(left: 5, right: 5),
            .init(left: nil, right: 6),
            .init(left: nil, right: 7),
        ])
    }

    @Test func anAdditionBeforeARemovalDoesNotPairWithIt() {
        let lines = [Self.added(1), Self.removed(1)]
        #expect(DiffSplitPairing.pairs(lines) == [.init(left: nil, right: 0), .init(left: 1, right: nil)])
    }

    @Test func aMissingNewlinePairsAndKeepsItsMark() {
        var old = Self.removed(3, "tail")
        old.missingNewline = true
        let rows = DiffSplitPairing.rows([old, Self.added(3, "tail")])
        #expect(rows.count == 1)
        #expect(rows[0].left?.missingNewline == true)
        #expect(rows[0].right?.missingNewline == false)
    }

    @Test func changedRangesSkipTheCommonPrefixAndSuffix() throws {
        let ranges = try #require(DiffSplitPairing.changedRanges("let count = 1", "let count = 42"))
        #expect(ranges.old == 12..<13)
        #expect(ranges.new == 12..<14)
    }

    @Test func linesThatShareLittleGetNoEmphasis() {
        #expect(DiffSplitPairing.changedRanges("abc", "xyz") == nil)
        #expect(DiffSplitPairing.changedRanges("a long line here", "a totally different one") == nil)
    }

    @Test func changedRangesNeverSplitASurrogatePair() throws {
        // U+1F600 and U+1F601 share their high surrogate.
        let ranges = try #require(DiffSplitPairing.changedRanges("a😀b", "a😁b"))
        #expect(ranges.old == 1..<3)
        #expect(ranges.new == 1..<3)
    }
}
