import Foundation
import SwiftUI
import Testing
@testable import Plume

@MainActor
struct ComposerPanelMetricsTests {
    @Test func concentricRadiusLeavesAnEvenGapAroundTheCorner() {
        #expect(ComposerPanelMetrics.concentricRadius(outer: 18, inset: 8) == 10)
        #expect(ComposerPanelMetrics.concentricRadius(outer: 18, inset: 0) == 18)
    }

    /// A box inset further than the container's radius would want a negative
    /// one; square is the nearest thing that exists.
    @Test func concentricRadiusFloorsAtSquare() {
        #expect(ComposerPanelMetrics.concentricRadius(outer: 6, inset: 20) == 0)
    }

    @Test func composerFieldIsConcentricWithThePanel() {
        let dimensions = Dimensions(bodySize: 16)
        #expect(
            dimensions.composerFieldCornerRadius
                == ComposerPanelMetrics.concentricRadius(
                    outer: dimensions.panelCornerRadius,
                    inset: dimensions.composerFieldInset
                )
        )
        #expect(dimensions.composerFieldCornerRadius > 0)
    }

    @Test func suggestionPanelClearsTheGlass() {
        let dimensions = Dimensions(bodySize: 16)
        let reach = ComposerPanelMetrics.suggestionTextInset(contentInset: dimensions.panelContentInset)
        #expect(dimensions.composerFieldInset > reach)
    }

    @Test(arguments: [VerticalEdge.top, .bottom])
    func shortSuggestionPanelKeepsTheRadiusNextToTheGlass(edge: VerticalEdge) {
        let radius: CGFloat = 16
        let shortBounds = CGRect(x: 0, y: 0, width: 400, height: 24)
        let tallBounds = CGRect(x: 0, y: 0, width: 400, height: 60)
        let shape = ComposerSuggestionShape(radius: radius, outerEdge: edge)
        let shortPath = shape.path(in: shortBounds)
        let tallPath = shape.path(in: tallBounds)
        let normalPath = RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: tallBounds)

        // A point close to the left corner distinguishes the full radius from a clamped one.
        let topY: CGFloat = 0.1
        let shortY = edge == .top ? topY : shortBounds.maxY - topY
        let tallY = edge == .top ? topY : tallBounds.maxY - topY
        #expect(!shortPath.contains(CGPoint(x: radius, y: shortY)))
        #expect(!tallPath.contains(CGPoint(x: radius, y: tallY)))
        #expect(shortPath.contains(CGPoint(x: radius, y: shortBounds.maxY - shortY)))
        #expect(tallPath == normalPath)
    }
}
