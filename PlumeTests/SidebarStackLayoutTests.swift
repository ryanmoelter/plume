import SwiftUI
import Testing
@testable import Plume

/// Which edges a stack's lines in a task row draw: solid between branches
/// that sit on each other, dotted where hidden ones are passed, and absent
/// where nothing is there. Forks move one lane right, and close up when
/// their neighbors are hidden.
@MainActor
struct SidebarStackLayoutTests {
    /// Newest first: `d` on `c` on `b` on `a` on the trunk.
    private let linear: [(name: String, parent: String?)] = [("d", "c"), ("c", "b"), ("b", "a"), ("a", nil)]
    /// `x2` on `x1` fork off `a`, beside `c` on `b`.
    private let forked: [(name: String, parent: String?)] = [("x2", "x1"), ("x1", "a"), ("c", "b"), ("b", "a"), ("a", nil)]

    /// `1` is a lane, `|` a solid edge down, `:` a dotted one, `/` a bend
    /// into another lane, `^` a stub above, `_` an edge past the last line
    /// and `-1` one running up to the line before.
    private func outline(_ rows: [(name: String, parent: String?)], _ lines: [Set<String>]) -> [String] {
        SidebarStackPlace.places(rows: rows, lines: lines).map { place in
            var text = (place.hasHiddenAbove ? "^" : "") + "\(place.lane)"
            guard let edge = place.edge else { return text }
            text += edge.isDotted ? ":" : "|"
            if edge.bends { text += "/" }
            switch edge.end {
            case .line(let offset): if offset != 1 { text += offset > 0 ? "+\(offset)" : "\(offset)" }
            case .belowLastLine: text += "_"
            }
            return text
        }
    }

    @Test func aWholeStackIsOneSolidLine() {
        #expect(outline(linear, [["d"], ["c"], ["b"], ["a"]]) == ["1|", "1|", "1|", "1"])
    }

    @Test func hiddenBranchesDotTheEdgeTheySitOn() {
        #expect(outline(linear, [["d"], ["b"], ["a"]]) == ["1:", "1|", "1"])
        #expect(outline(linear, [["c"], ["b"]]) == ["^1|", "1:_"])
    }

    @Test func aSingleShownLineKeepsBothStubs() {
        #expect(outline(linear, [["b"]]) == ["^1:_"])
        #expect(outline(linear, [["d"]]) == ["1:_"])
        #expect(outline(linear, [["a"]]) == ["^1"])
    }

    @Test func aLineStandsForEveryBranchItsChipsName() {
        #expect(outline(linear, [["d", "c"], ["b", "a"]]) == ["1|", "1"])
        #expect(outline(linear, [["d", "b"], ["a"]]) == ["1:", "1"], "c is hidden between its branches")
    }

    @Test func aForkBendsIntoItsParentsLane() {
        #expect(outline(forked, [["x2"], ["x1"], ["c"], ["b"], ["a"]]) == ["1|", "1|+3", "2|", "2|/", "1"])
    }

    @Test func aForkWithAHiddenParentReachesItsNearestShownAncestor() {
        #expect(outline(forked, [["x2"], ["c"], ["b"], ["a"]]) == ["1:+3", "2|", "2|/", "1"])
        #expect(outline(forked, [["x2"], ["x1"], ["c"], ["a"]]) == ["1|", "1|+2", "2:/", "1"])
    }

    @Test func aForkWhoseOwnLinesAreHiddenWastesNoLane() {
        #expect(outline(forked, [["x2"], ["x1"], ["a"]]) == ["1|", "1:", "1"])
        #expect(outline(forked, [["c"], ["b"], ["a"]]) == ["1|", "1:", "1"])
    }

    @Test func aForkOffAnEarlierLineRunsUpToIt() {
        let rows: [(name: String, parent: String?)] = [("leaf", "root"), ("other", "root"), ("root", nil)]
        #expect(outline(rows, [["leaf", "root"], ["other"]]) == ["1", "1|-1"])
        #expect(outline(forked, [["x2", "a"], ["b"]]) == ["1:_", "2:/-1"], "c is hidden on top of b")
        #expect(outline([("leaf", "root"), ("c", "b"), ("b", "root"), ("root", nil)], [["leaf", "root"], ["c"]]) == ["1", "1:-1"])
    }

    @Test func anEdgeUpBendsPastTheEarlierLinesOwnEdge() {
        let rows: [(name: String, parent: String?)] = [("leaf", "mid"), ("other", "mid"), ("mid", "root"), ("root", nil)]
        #expect(outline(rows, [["leaf", "mid"], ["other"], ["root"]]) == ["1|+2", "2|/", "1"], "root is below, so both run down")
        let two: [(name: String, parent: String?)] = [("leaf", "root"), ("x", "root"), ("y", "root"), ("root", nil)]
        #expect(outline(two, [["leaf", "root"], ["x"], ["y"]]) == ["1", "2|/-1", "2|/-2"])
    }

    @Test func aLineWithNoEdgeIsNeverIndented() {
        #expect(outline([("a", nil), ("b", nil)], [["a"], ["b"]]) == ["1", "1"])
    }

    @Test func linesThatShareABranchChain() {
        #expect(outline(linear, [["d"], ["c"], ["c"], ["b"], ["a"]]) == ["1|", "1|", "1|", "1|", "1"])
        #expect(outline(linear, [["d", "b"], ["b"], ["a"]]) == ["1:", "1|", "1"])
        #expect(outline(linear, [["a"], ["a"]]) == ["^1|", "1"])
    }

    /// Each line's pieces: `^`, `v` or `|` for above, below or through, then
    /// the lane, `:` when dotted, `.` when it ends, `~` when it fades, and the lines it joins.
    private func pieces(_ rows: [(name: String, parent: String?)], _ lines: [Set<String>]) -> [Set<String>] {
        SidebarStackPlace.places(rows: rows, lines: lines).enumerated().map { index, place in
            Set(place.pieces.map { piece in
                let span = switch piece.span {
                case .above: "^"
                case .below: "v"
                case .through: "|"
                }
                let parent = piece.parent.map { "\(index + $0)" } ?? "?"
                return span + "\(piece.lane)" + (piece.isDotted ? ":" : "") + (piece.ends ? "." : "") + (piece.fades ? "~" : "") + " \(index + piece.child)>\(parent)"
            })
        }
    }

    @Test func eachLineDrawsWhatCrossesIt() {
        #expect(pieces(linear, [["b"], ["a"]]) == [["^1:.~ 0>?", "v1 0>1"], ["^1 0>1"]])
        #expect(pieces(forked, [["x2"], ["x1"], ["c"], ["b"], ["a"]]) == [
            ["v1 0>1"], ["^1 0>1", "v1 1>4"], ["|1 1>4", "v2 2>3"], ["|1 1>4", "^2 2>3", "v1 3>4"], ["^1 1>4", "^1 3>4"],
        ])
    }

    @Test func aDottedForkEndsOnItsParentsLane() {
        #expect(pieces(forked, [["x2"], ["c"], ["a"]]) == [["v1: 0>2"], ["|1: 0>2", "v1:. 1>2"], ["^1: 0>2"]])
    }

    @Test func aSolidPieceReplacesTheDotsItCovers() {
        let rows: [(name: String, parent: String?)] = [("d", "hidden"), ("hidden", "a"), ("c", "a"), ("a", nil)]
        #expect(pieces(rows, [["d"], ["c"], ["a"]]).last == ["^1 1>2"])
    }

    @Test func hiddenBranchesPastTheLastLineRunToItsBottom() {
        #expect(pieces(linear, [["c"], ["b"]]) == [["^1:.~ 0>?", "v1 0>1"], ["^1 0>1", "v1:.~ 1>?"]])
    }

    @Test func anEdgeUpIsDrawnByTheLinesItPasses() {
        let rows: [(name: String, parent: String?)] = [("leaf", "root"), ("x", "root"), ("y", "root"), ("root", nil)]
        #expect(pieces(rows, [["leaf", "root"], ["x"], ["y"]]) == [["v1 1>0", "v1 2>0"], ["^1 1>0", "|1 2>0"], ["^1 2>0"]])
    }

    /// A 20 pt line with an 8 pt icon 6 pt down, and 1 pt to the next line.
    private func points(_ piece: SidebarStackPlace.Piece, lane: Int = 1, isCurrent: Bool = false) -> [CGPoint] {
        SidebarStackPieceShape(
            piece: piece, lane: lane, isCurrent: isCurrent, icon: CGRect(x: 0, y: 6, width: 8, height: 8), top: 0, bottom: 20, spacing: 1
        ).points
    }

    @Test func piecesMeetTheNextLineAndStopShortOfTheIcon() {
        #expect(points(.init(span: .above, lane: 1, isDotted: false)) == [CGPoint(x: 4, y: 0), CGPoint(x: 4, y: 6 - SidebarStackGraph.nodeGap)])
        #expect(points(.init(span: .below, lane: 1, isDotted: false)) == [CGPoint(x: 4, y: 14 + SidebarStackGraph.nodeGap), CGPoint(x: 4, y: 21)])
        #expect(points(.init(span: .through, lane: 1, isDotted: false), lane: 2) == [CGPoint(x: -6, y: 0), CGPoint(x: -6, y: 21)])
        let current = points(.init(span: .below, lane: 1, isDotted: false), isCurrent: true)
        #expect(current.first?.y == 14 + SidebarStackGraph.nodeGap + SidebarStackGraph.currentOutset)
    }

    @Test func aStubStaysClearOfTheLineAbove() {
        #expect(points(.init(span: .above, lane: 1, isDotted: true, ends: true)).first?.y == SidebarStackGraph.stubGap)
    }

    @Test func aStubFadesFromTheIconOut() throws {
        let above = SidebarStackPieceShape(
            piece: .init(span: .above, lane: 1, isDotted: true, ends: true, fades: true),
            lane: 1, isCurrent: false, icon: CGRect(x: 0, y: 12, width: 8, height: 8), top: 0, bottom: 30, spacing: 1
        )
        #expect(try #require(above.fade) == (start: 12 - SidebarStackGraph.nodeGap, end: 0))
        var piece = above.piece
        piece.fades = false
        #expect(SidebarStackPieceShape(piece: piece, lane: 1, isCurrent: false, icon: above.icon, top: 0, bottom: 30, spacing: 1).fade == nil)
    }

    @Test func aStubKeepsItsLengthOnTheCheckedOutLine() {
        var place = SidebarStackPlace(edge: .init(end: .belowLastLine, isDotted: true), hasHiddenAbove: true)
        let room = SidebarStackGraph.room(for: place, hasChipRow: false)
        place.isCurrent = true
        let currentRoom = SidebarStackGraph.room(for: place, hasChipRow: false)
        #expect(currentRoom.above - room.above == SidebarStackGraph.currentOutset)
        #expect(currentRoom.below - room.below == SidebarStackGraph.currentOutset)
    }

    @Test func aForksLastDotSitsOnItsParentsLine() throws {
        let points = points(.init(span: .below, lane: 1, isDotted: true, ends: true), lane: 2)
        let dots = SidebarStackGraph.dots(along: points, includesEnd: true)
        let last = try #require(dots.last)
        #expect(abs(last.x + 6) < 0.001 && abs(last.y - 20) < 0.001)
        #expect(dots.first == points.first)
    }

    @Test func dotsKeepTheirPitchAcrossLines() {
        func dots(_ from: CGFloat, _ to: CGFloat, includesEnd: Bool) -> [CGFloat] {
            SidebarStackGraph.dots(along: [CGPoint(x: 0, y: from), CGPoint(x: 0, y: to)], includesEnd: includesEnd).map(\.y)
        }
        let all = dots(0, 10, includesEnd: false) + dots(10, 24, includesEnd: true)
        let pitches = zip(all, all.dropFirst()).map { $1 - $0 }
        #expect(pitches.allSatisfy { abs($0 - SidebarStackGraph.dotPitch) < 0.5 })
        #expect(all.last == 24)
    }
}

/// When a row's lines move and arrive: never over a line still fading out.
struct RowLineChangeTests {
    private let phase = RowLineMotion.phase

    @Test func arrivingLinesWaitForTheirRoom() {
        let change = RowLineChange(from: ["a", "b"], to: ["a", "n", "b"])
        #expect(change.moveDelay == 0 && change.arrivalDelay == phase && change.shrinkDelay == 0)
    }

    @Test func aReplacedLineLeavesTheOthersInPlace() {
        let change = RowLineChange(from: ["a", "old", "b"], to: ["a", "new", "b"])
        #expect(change.moveDelay == 0 && change.arrivalDelay == phase && change.shrinkDelay == phase)
        #expect(!RowLineChange(from: ["old", "b"], to: ["new", "new chips", "b"]).movesLate, "b moves away from the old line")
    }

    @Test func linesWaitForOnesTheyWouldCross() {
        let up = RowLineChange(from: ["old", "b"], to: ["b", "new"])
        #expect(up.moveDelay == phase && up.arrivalDelay == 2 * phase)
        #expect(RowLineChange(from: ["a", "old"], to: ["new", "a"]).movesLate)
        #expect(!RowLineChange(from: ["a", "old"], to: ["a"]).movesLate)
    }

    @Test func aChangeWaitsForWhatTheLastOneHasLeaving() {
        let first = RowLineChange(from: ["a", "old", "b"], to: ["a", "b"])
        let during = first.next(to: ["a", "b", "b chips"], elapsed: phase / 2)
        #expect(during.shrinkDelay == phase && during.moveDelay == phase)
        #expect(during.next(to: ["a", "b"], elapsed: phase / 2).hasLeaving, "still the first change's line")
        let after = first.next(to: ["a", "b", "b chips"], elapsed: first.arrivalDelay)
        #expect(after.shrinkDelay == 0 && after.moveDelay == 0)
    }
}

/// Chips fold from the end, and the count takes room of its own.
struct ChipRowLayoutTests {
    private func shownCount(room: CGFloat, chips: Int = 3) -> Int {
        ChipRowLayout.shownCount(room: room, chips: Array(repeating: 40, count: chips), overflow: { _ in 20 })
    }

    @Test func everyChipShowsWhenTheyFit() {
        #expect(shownCount(room: 128) == 3)
        #expect(shownCount(room: 40, chips: 1) == 1)
    }

    @Test func chipsFoldOneAtATimeAndLeaveRoomForTheCount() {
        #expect(shownCount(room: 127) == 2)
        #expect(shownCount(room: 107) == 1)
        #expect(shownCount(room: 63) == 0)
        #expect(shownCount(room: 0) == 0)
    }
}
