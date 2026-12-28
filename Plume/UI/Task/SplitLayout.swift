import CoreGraphics
import Foundation

/// Where each pane sits across the detail width, and where the divider
/// between two panes sits. Panes are numbered from the left, as
/// `WorkTask.panes` numbers them.
struct SplitLayout: Equatable {
    struct Pane: Equatable {
        let x: CGFloat
        let width: CGFloat
    }

    static let dividerWidth: CGFloat = 1

    let panes: [Pane]
    let width: CGFloat
    let minimumPaneWidth: CGFloat

    init(paneCount: Int, fraction: Double, width: CGFloat, minimumPaneWidth: CGFloat) {
        self.init(
            paneCount: paneCount,
            leadingWidth: Self.leadingWidth(fraction: fraction, width: width, minimumPaneWidth: minimumPaneWidth),
            width: width,
            minimumPaneWidth: minimumPaneWidth
        )
    }

    private init(panes: [Pane], width: CGFloat, minimumPaneWidth: CGFloat) {
        self.panes = panes
        self.width = width
        self.minimumPaneWidth = minimumPaneWidth
    }

    private init(paneCount: Int, leadingWidth leading: CGFloat, width: CGFloat, minimumPaneWidth: CGFloat) {
        self.width = width
        self.minimumPaneWidth = minimumPaneWidth
        guard paneCount == 2 else {
            panes = [Pane(x: 0, width: width)]
            return
        }
        let trailingX = leading + Self.dividerWidth
        panes = [
            Pane(x: 0, width: leading),
            Pane(x: trailingX, width: max(0, width - trailingX)),
        ]
    }

    private(set) var maximizedPane: Int?

    var visiblePanes: [Int] {
        maximizedPane.map { [$0] } ?? Array(panes.indices)
    }

    /// Keep both indices so tab switch snapshots still address the original pane.
    func maximizing(_ index: Int?) -> SplitLayout {
        guard let index, isSplit, panes.indices.contains(index) else { return self }
        var frames = panes
        frames[index] = Pane(x: 0, width: width)
        var result = SplitLayout(panes: frames, width: width, minimumPaneWidth: minimumPaneWidth)
        result.maximizedPane = index
        return result
    }

    var isSplit: Bool { panes.count > 1 && maximizedPane == nil }

    var dividerX: CGFloat? {
        isSplit ? panes[0].x + panes[0].width : nil
    }

    func pane(_ index: Int) -> Pane? {
        panes.indices.contains(index) ? panes[index] : nil
    }

    var availableWidth: CGFloat { max(0, width - Self.dividerWidth) }

    /// The fraction that puts the divider at `x`, held to each pane's floor.
    func fraction(forDividerAt x: CGFloat) -> Double {
        guard availableWidth > 0 else { return 0.5 }
        return Double(clampedDividerX(x) / availableWidth)
    }

    func clampedDividerX(_ x: CGFloat) -> CGFloat {
        Self.clampedLeadingWidth(x, available: availableWidth, minimumPaneWidth: minimumPaneWidth)
    }

    /// This layout with the divider moved `offset` points, to whole points
    /// and held to each pane's floor.
    func movingDivider(by offset: CGFloat) -> SplitLayout {
        guard let dividerX, offset != 0 else { return self }
        return SplitLayout(
            paneCount: 2, leadingWidth: clampedDividerX((dividerX + offset).rounded()),
            width: width, minimumPaneWidth: minimumPaneWidth
        )
    }

    /// A frame of this split opening. `narrowingPane` starts at the full
    /// width; the other keeps its final width and starts past the edge.
    func opening(narrowingPane: Int, progress: CGFloat) -> SplitLayout {
        guard isSplit, progress < 1 else { return self }
        let final = panes[0].width
        let start = narrowingPane == 0 ? width : -Self.dividerWidth
        let divider = (start + (final - start) * max(0, progress)).rounded()
        let trailingX = divider + Self.dividerWidth
        let frames = narrowingPane == 0
            ? [Pane(x: 0, width: divider), Pane(x: trailingX, width: panes[1].width)]
            : [Pane(x: divider - final, width: final), Pane(x: trailingX, width: width - trailingX)]
        return SplitLayout(panes: frames, width: width, minimumPaneWidth: minimumPaneWidth)
    }

    var dropBoundary: CGFloat { dividerX ?? (width / 2).rounded() }

    func side(forX x: CGFloat) -> TaskStore.SplitSide {
        x < dropBoundary ? .left : .right
    }

    private static func leadingWidth(fraction: Double, width: CGFloat, minimumPaneWidth: CGFloat) -> CGFloat {
        let available = max(0, width - dividerWidth)
        return clampedLeadingWidth(
            (available * CGFloat(fraction)).rounded(), available: available, minimumPaneWidth: minimumPaneWidth
        )
    }

    /// Too narrow for both floors means an even split rather than one pane
    /// squeezed to nothing.
    private static func clampedLeadingWidth(_ leading: CGFloat, available: CGFloat, minimumPaneWidth: CGFloat) -> CGFloat {
        guard available >= minimumPaneWidth * 2 else { return (available / 2).rounded() }
        return min(max(leading, minimumPaneWidth), available - minimumPaneWidth)
    }
}
