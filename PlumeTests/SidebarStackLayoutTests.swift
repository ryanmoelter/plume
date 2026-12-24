import AppKit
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

    /// Alpha down the middle of a 10 x 40 canvas, sampled at 1x per point.
    private func alphas(_ edges: [(edges: SidebarStackGraph.Edges, visibility: CGFloat)]) throws -> [CGFloat] {
        let canvas = Canvas { context, _ in SidebarStackGraph.draw(edges, color: .black, opacity: 0.35, in: context) }
        let renderer = ImageRenderer(content: canvas.frame(width: 10, height: 40))
        renderer.scale = 1
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        return (0..<40).map { bitmap.colorAt(x: 4, y: $0)?.alphaComponent ?? 0 }
    }

    private func line(from top: CGFloat, to bottom: CGFloat) -> Path {
        Path { $0.move(to: CGPoint(x: 4.5, y: top)); $0.addLine(to: CGPoint(x: 4.5, y: bottom)) }
    }

    @Test func overlappingEdgesDrawNoDarkerThanOne() throws {
        let long = SidebarStackGraph.Edges(solid: line(from: 2, to: 38))
        let short = SidebarStackGraph.Edges(solid: line(from: 20, to: 38))
        let alphas = try alphas([(long, 1), (short, 1)])
        #expect(abs(alphas[10] - 0.35) < 0.02)
        #expect(abs(alphas[30] - alphas[10]) < 0.01)
        let arriving = try self.alphas([(long, 1), (short, 0.5)])
        #expect(abs(arriving[30] - alphas[10]) < 0.01)
        #expect(abs(try self.alphas([(long, 0.5)])[10] - 0.175) < 0.02)
    }

    @Test func aSolidEdgeClearsTheDotsItCovers() throws {
        let solid = SidebarStackGraph.Edges(solid: line(from: 2, to: 38))
        let dotted = SidebarStackGraph.Edges(dotted: line(from: 2, to: 38))
        // Past the solid line's ends the dots' round caps still show.
        #expect(try alphas([(solid, 1), (dotted, 1)])[4..<36] == alphas([(solid, 1)])[4..<36])
    }

    @Test func aDottedForkStopsWhereItJoinsItsParentsLane() {
        let rows: [(name: String, parent: String?)] = [("x2", "x1"), ("x1", "a"), ("c", "b"), ("b", "a"), ("a", nil)]
        let places = SidebarStackPlace.places(rows: rows, lines: [["x2"], ["c"], ["a"]])
        #expect(places[1].edge?.bends == true && places[1].edge?.isDotted == true)
        let nodes = Dictionary(uniqueKeysWithValues: places.enumerated().map { index, place in
            let y = CGFloat(index) * 20
            let icon = CGRect(x: CGFloat(place.lane - 1) * SidebarStackGraph.laneStep, y: y + 3, width: 8, height: 8)
            // The last line sits lower, so its trunk runs on past the join.
            return (index, SidebarStackGraph.Node(
                place: place, icon: index == 2 ? icon.offsetBy(dx: 0, dy: 10) : icon, block: CGRect(x: 0, y: y, width: 100, height: 20)
            ))
        })
        #expect(SidebarStackGraph.edges(from: 1, nodes: nodes).dotted.currentPoint == CGPoint(x: 4, y: 40))
    }

    @Test func anEdgeUpRunsBetweenTheIcons() {
        func node(_ place: SidebarStackPlace, y: CGFloat) -> SidebarStackGraph.Node {
            let icon = CGRect(x: CGFloat(place.lane - 1) * SidebarStackGraph.laneStep, y: y + 6, width: 8, height: 8)
            return SidebarStackGraph.Node(place: place, icon: icon, block: CGRect(x: 0, y: y, width: 100, height: 20))
        }
        let up = SidebarStackPlace(lane: 2, edge: .init(end: .line(-1), bends: true))
        let bounds = SidebarStackGraph.edges(from: 1, nodes: [0: node(SidebarStackPlace(), y: 0), 1: node(up, y: 20)]).solid.boundingRect
        #expect(bounds.minX == 4 && bounds.maxX == 4 + SidebarStackGraph.laneStep)
        #expect(bounds.minY == 14 + SidebarStackGraph.nodeGap)
        #expect(bounds.maxY == 26 - SidebarStackGraph.nodeGap)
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
