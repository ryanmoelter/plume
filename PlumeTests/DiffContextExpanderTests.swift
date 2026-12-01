import Foundation
import Testing
@testable import Plume

/// A 100-line file with line 10 and line 50 changed, one hunk each with no
/// context, so three gaps hide 1–9, 11–49 and 51–100.
struct DiffContextExpanderTests {
    typealias Gap = DiffContextExpander.Gap
    typealias Expansion = DiffContextExpander.Expansion

    static let newLines = (1...100).map { "line \($0)" }

    static func changed(_ number: Int, section: String) -> DiffHunk {
        DiffHunk(
            header: "@@ -\(number),1 +\(number),1 @@ \(section)",
            oldStart: number, oldCount: 1, newStart: number, newCount: 1,
            lines: [
                DiffLine(kind: .removed, text: "old \(number)", oldNumber: number, newNumber: nil),
                DiffLine(kind: .added, text: "new \(number)", oldNumber: nil, newNumber: number),
            ]
        )
    }

    static let hunks = [changed(10, section: "first"), changed(50, section: "second")]

    @Test func gapsCoverTheTopTheMiddleAndTheBottom() {
        let gaps = DiffContextExpander.gaps(of: Self.hunks, newLineCount: 100)
        #expect(gaps == [
            Gap(index: 0, old: 1..<10, new: 1..<10),
            Gap(index: 1, old: 11..<50, new: 11..<50),
            Gap(index: 2, old: 51..<101, new: 51..<101),
        ])
    }

    @Test func anUnknownNewSideHasNoBottomGap() {
        let gaps = DiffContextExpander.gaps(of: Self.hunks, newLineCount: nil)
        #expect(gaps.count == 3)
        #expect(gaps[2] == nil)
    }

    @Test func aNewFileHasNoGaps() {
        let hunk = DiffHunk(
            header: "@@ -0,0 +1,3 @@", oldStart: 0, oldCount: 0, newStart: 1, newCount: 3,
            lines: (1...3).map { DiffLine(kind: .added, text: "line \($0)", oldNumber: nil, newNumber: $0) }
        )
        #expect(DiffContextExpander.gaps(of: [hunk], newLineCount: 3) == [nil, nil])
    }

    @Test func aDeletedFileHasNoGaps() {
        let hunk = DiffHunk(
            header: "@@ -1,3 +0,0 @@", oldStart: 1, oldCount: 3, newStart: 0, newCount: 0,
            lines: (1...3).map { DiffLine(kind: .removed, text: "line \($0)", oldNumber: $0, newNumber: nil) }
        )
        #expect(DiffContextExpander.gaps(of: [hunk], newLineCount: nil) == [nil, nil])
    }

    @Test func expandingDownAppendsContextToTheHunkAbove() {
        let result = DiffContextExpander.expand(Self.hunks, newLines: Self.newLines, expansions: [1: Expansion(fromTop: 5)])
        #expect(result.hunks.count == 2)
        #expect(result.hunks[0].lines.compactMap(\.newNumber) == [10, 11, 12, 13, 14, 15])
        #expect(result.hunks[0].lines.last?.text == "line 15")
        #expect(result.hunks[0].header == "@@ -10,6 +10,6 @@ first")
        #expect(result.gaps[1] == Gap(index: 1, old: 16..<50, new: 16..<50))
    }

    @Test func expandingUpAtTheTopPrependsContextAndKeepsTheHeading() {
        let result = DiffContextExpander.expand(Self.hunks, newLines: Self.newLines, expansions: [0: Expansion(fromBottom: 3)])
        #expect(result.hunks[0].lines.compactMap(\.newNumber) == [7, 8, 9, 10])
        #expect(result.hunks[0].header == "@@ -7,4 +7,4 @@ first")
        #expect(result.gaps[0] == Gap(index: 0, old: 1..<7, new: 1..<7))
    }

    @Test func showingAWholeGapMergesTheHunksBesideIt() {
        let result = DiffContextExpander.expand(Self.hunks, newLines: Self.newLines, expansions: [1: .all])
        #expect(result.hunks.count == 1)
        #expect(result.hunks[0].header == "@@ -10,41 +10,41 @@ first")
        #expect(result.gaps.map { $0?.index } == [0, 2])
    }

    @Test func stepsFromBothEndsThatMeetCoalesce() {
        let result = DiffContextExpander.expand(
            Self.hunks, newLines: Self.newLines, expansions: [1: Expansion(fromTop: 20, fromBottom: 25)]
        )
        #expect(result.hunks.count == 1)
        #expect(result.hunks[0].lines.compactMap(\.newNumber) == Array(10...50))
    }

    @Test func expandingTheBottomGapRunsToTheEndOfTheFile() {
        let result = DiffContextExpander.expand(Self.hunks, newLines: Self.newLines, expansions: [2: .all])
        #expect(result.hunks.last?.lines.last?.newNumber == 100)
        #expect(result.gaps.last == .some(nil))
    }

    @Test func revealingWidensFromTheNearerEnd() {
        let gap = Gap(index: 1, old: 11..<50, new: 11..<50)
        #expect(DiffContextExpander.revealing(newLine: 14, in: gap, expansion: Expansion()) == Expansion(fromTop: 7))
        #expect(DiffContextExpander.revealing(newLine: 45, in: gap, expansion: Expansion()) == Expansion(fromBottom: 8))
        let shown = Expansion(fromTop: 10)
        #expect(DiffContextExpander.revealing(newLine: 15, in: gap, expansion: shown) == shown)
    }
}
