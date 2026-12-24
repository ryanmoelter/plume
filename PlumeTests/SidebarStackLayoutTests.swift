import CoreGraphics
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
    /// into another lane, `^` a stub above and `_` an edge past the last line.
    private func outline(_ rows: [(name: String, parent: String?)], _ lines: [Set<String>]) -> [String] {
        SidebarStackPlace.places(rows: rows, lines: lines).map { place in
            var text = (place.hasHiddenAbove ? "^" : "") + "\(place.lane)"
            guard let edge = place.edge else { return text }
            text += edge.isDotted ? ":" : "|"
            if edge.bends { text += "/" }
            switch edge.end {
            case .line(let offset): if offset > 1 { text += "+\(offset)" }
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

    @Test func edgesStopShortOfTheIconsTheyJoin() {
        func node(_ place: SidebarStackPlace, lane: Int, y: CGFloat) -> SidebarStackGraph.Node {
            let x = CGFloat(lane - 1) * SidebarStackGraph.laneStep
            return SidebarStackGraph.Node(
                place: place, icon: CGRect(x: x, y: y + 3, width: 8, height: 8), block: CGRect(x: 0, y: y, width: 100, height: 20)
            )
        }
        let places = SidebarStackPlace.places(rows: [("b", "a"), ("a", nil)], lines: [["b"], ["a"]])
        let nodes = [4: node(places[0], lane: 1, y: 0), 5: node(places[1], lane: 1, y: 20)]
        let bounds = SidebarStackGraph.edges(from: 4, nodes: nodes).solid.boundingRect
        #expect(bounds.minX == 4 && bounds.maxX == 4)
        #expect(bounds.minY == 11 + SidebarStackGraph.nodeGap)
        #expect(bounds.maxY == 23 - SidebarStackGraph.nodeGap)
        #expect(SidebarStackGraph.edges(from: 5, nodes: nodes).solid.isEmpty)

        let fork = SidebarStackPlace(lane: 2, edge: .init(end: .belowLastLine, isDotted: true, bends: true))
        let stub = SidebarStackGraph.edges(from: 0, nodes: [0: node(fork, lane: 2, y: 0)])
        #expect(stub.solid.isEmpty)
        #expect(stub.dotted.currentPoint == CGPoint(x: 4, y: 20))
    }
}

/// The title truncates, then the identifier hides, then chips fold.
struct LinkedLineFoldTests {
    private func fit(room: CGFloat, title: CGFloat? = 200, chips: Int = 3) -> LinkedLineFold {
        LinkedLineFold.fit(
            room: room, title: title, identifier: 50, chips: Array(repeating: 40, count: chips), overflow: { _ in 20 }
        )
    }

    @Test func theIdentifierHidesBeforeAnyChipFolds() {
        #expect(fit(room: 56 + 50 + 120) == LinkedLineFold(showsIdentifier: true, chipCount: 3))
        #expect(fit(room: 56 + 50 + 119) == LinkedLineFold(showsIdentifier: false, chipCount: 3))
        #expect(fit(room: 56 + 120) == LinkedLineFold(showsIdentifier: false, chipCount: 3))
    }

    @Test func chipsThenFoldOneAtATime() {
        #expect(fit(room: 56 + 119) == LinkedLineFold(showsIdentifier: false, chipCount: 2))
        #expect(fit(room: 56 + 99) == LinkedLineFold(showsIdentifier: false, chipCount: 1))
        #expect(fit(room: 56 + 59) == LinkedLineFold(showsIdentifier: false, chipCount: 0))
        #expect(fit(room: 0) == LinkedLineFold(showsIdentifier: false, chipCount: 0))
    }

    @Test func aShortTitleNeedsOnlyItsOwnWidth() {
        #expect(fit(room: 20 + 50 + 120, title: 20) == LinkedLineFold(showsIdentifier: true, chipCount: 3))
    }

    @Test func withoutATitleTheIdentifierStays() {
        #expect(fit(room: 60, title: nil) == LinkedLineFold(showsIdentifier: true, chipCount: 0))
    }
}
