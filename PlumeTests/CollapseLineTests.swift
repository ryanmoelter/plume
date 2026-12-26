import SwiftUI
import Testing
@testable import Plume

/// The lit part of a collapse line stays within each drawn length, its fade
/// stops stay ordered, a finished spread reaches both ends of the line, and a
/// bend is measured by the distance round it.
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
            let locations = lit.fade(along: CollapseLinePath(height: frame.height))?.stops.map(\.location) ?? []
            #expect(locations == locations.sorted())
            #expect(locations.allSatisfy { (-0.001...1.001).contains($0) })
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

    private var bent: CollapseLinePath {
        CollapseLinePath(height: 50, bend: StackGraphLayout.Bend(
            from: CGPoint(x: 0, y: 20), to: CGPoint(x: -20, y: 60), joinY: 50
        ))
    }

    @Test func aBendIsLongerThanItsHeight() {
        #expect(CollapseLinePath(height: 50).length == 50)
        // Longer than the bend's chord, shorter than its two legs.
        #expect(bent.length > 20 + hypot(20, 30))
        #expect(bent.length < 20 + 20 + 30)
    }

    @Test func distanceRunsDownRoundTheBend() {
        let path = bent
        let ys = stride(from: CGFloat(0), through: path.length, by: 1).map { path.y(atDistance: $0) }
        #expect(ys == ys.sorted())
        #expect(path.y(atDistance: 10) == 10)
        #expect(abs(path.y(atDistance: path.length) - 50) < 0.001)
        #expect(path.y(atDistance: 30) < 30)
    }

    @Test func theLitPathJoinsTheStraightRunToItsBend() {
        let path = bent
        let whole = path.path(from: 0, to: path.length, x: 100).boundingRect
        #expect(abs(whole.minX - 80) < 0.01 && abs(whole.maxX - 100) < 0.01)
        #expect(abs(whole.maxY - 50) < 0.01)
        let partway = path.path(from: 0, to: 30, x: 100).boundingRect
        #expect(partway.minX > 80 && partway.minX < 100)
        #expect(partway.maxY < 30)
    }

    /// The segments of a two-way fork on "base", each row 60 below the last.
    private func forkSegments(
        issueIDs: [String: String] = [:]
    ) throws -> (segments: [StackGraphLines.HighlightSegment], parent: CGRect) {
        let branches: StackBranches = [
            "base": StackEntry(parent: "main", base: "m"),
            "spine": StackEntry(parent: "base", base: "b"),
            "side": StackEntry(parent: "base", base: "b"),
        ]
        let facts = try #require(InfoPaneFacts.stack(
            snapshot: StackSnapshot(trunk: "main", current: "base", branches: branches),
            pullRequests: nil,
            forge: .github
        ))
        let rows = facts.layout(openedBranches: [], issueIDs: issueIDs, expandedIssues: Set(issueIDs.values))
        var nodes: [String: CGRect] = [:]
        for (index, row) in rows.enumerated() {
            nodes[row.id] = CGRect(x: CGFloat(row.lane) * 20, y: CGFloat(index) * 60, width: 12, height: 12)
        }
        let segments = StackGraphLines.highlightSegments(
            rows: rows,
            nodeRect: { nodes[$0] },
            blockRect: { nodes[$0].map { CGRect(x: 0, y: $0.minY, width: 200, height: 50) } }
        )
        return (segments, try #require(nodes["branch:base"]))
    }

    @Test func onlyAnExpandedIssuesOwnBendLights() throws {
        let (segments, parent) = try forkSegments(issueIDs: ["side": "P-1", "spine": "P-2"])
        let bent = segments.filter { $0.bend != nil && $0.key.hasPrefix("P-") }
        #expect(bent.map(\.key) == ["P-1"])
        let segment = try #require(bent.first)
        #expect(segment.x + (segment.bend?.end.x ?? 0) == parent.midX)
        #expect(segment.bottom == segment.top + (segment.bend?.end.y ?? 0))
    }

    @Test func aStraightIssueLineLightsToTheBottomOfItsLastBranchsRows() throws {
        let (segments, _) = try forkSegments(issueIDs: ["side": "P-1", "spine": "P-2"])
        let straight = try #require(segments.first { $0.key == "P-2" })
        #expect(straight.bend == nil)
        let spineRow = try #require(segments.first { $0.key == InfoPaneLinkedWork.stackExpansionKey("spine") })
        // The block of "branch:spine" is 50 tall from its node's top.
        #expect(straight.bottom == spineRow.top - StackGraphLayout.nodeGap - 12 + 50)
    }

    @Test func aFlippedForksLineFollowsItsBendFromItsNode() throws {
        let (segments, parent) = try forkSegments()
        let side = try #require(segments.first { $0.key == InfoPaneLinkedWork.stackExpansionKey("side") })
        let bend = try #require(side.bend)
        #expect(bend.start == .zero)
        #expect(side.x + bend.end.x == parent.midX)
        #expect(side.bottom == side.top + bend.end.y)
        let spine = try #require(segments.first { $0.key == InfoPaneLinkedWork.stackExpansionKey("spine") })
        #expect(spine.bend == nil)
    }

    @Test func theLastPieceLeavingDropsTheHoveredLine() async {
        let hover = CollapseLineHover()
        let piece = UUID()
        hover.enter("PLUME-1", piece: piece, at: 10, reduceMotion: true)
        #expect(hover.hoveredKey == "PLUME-1")
        hover.leave(piece: piece)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(hover.hoveredKey == nil)
    }

    @Test func aClickedLineHoldsBackItsRowsWashWhileTheyAnimate() {
        let hover = CollapseLineHover()
        hover.enter("PLUME-1", piece: UUID(), at: 10, reduceMotion: true)
        var heldDuringToggle: (clicked: Bool, other: Bool, hovered: String?)?
        hover.collapse("PLUME-1", animation: .default) {
            heldDuringToggle = (hover.suppressesWash(for: "PLUME-1"), hover.suppressesWash(for: "PLUME-2"), hover.hoveredKey)
        }
        #expect(heldDuringToggle?.clicked == true)
        #expect(heldDuringToggle?.other == false)
        #expect(heldDuringToggle?.hovered == nil)
    }
}
