import CoreGraphics

/// Which way a find step moved through the matches.
enum ChatTextRevealDirection {
    case forward
    case backward
}

/// Where revealing a line of text scrolls the list. The readable band runs
/// from `top` below the viewport's top edge to `bottom` above its foot. A
/// line already in the band's middle third stays put; any other line moves
/// the shortest way into it, so one below lands on the third's lower edge and
/// one above on its upper edge.
struct ChatTextRevealPlacement {
    var viewportHeight: CGFloat
    var top: CGFloat
    var bottom: CGFloat

    private var third: CGFloat { max(viewportHeight - top - bottom, 0) / 3 }

    /// The offset that places a line spanning `lineMinY...lineMaxY` in
    /// document coordinates, or nil to leave the viewport at `offset`.
    func offset(placing lineMinY: CGFloat, _ lineMaxY: CGFloat, from offset: CGFloat) -> CGFloat? {
        let upper = offset + top + third
        let lower = upper + third
        if lineMinY < upper { return upperEdgeOffset(lineMinY) }
        if lineMaxY > lower { return lowerEdgeOffset(lineMaxY) }
        return nil
    }

    /// For a line whose place before the reveal is unknown, so the shortest
    /// way cannot be told: a step forward lands it as a line below would,
    /// and a step back as a line above would.
    func offset(placing lineMinY: CGFloat, _ lineMaxY: CGFloat, stepping direction: ChatTextRevealDirection) -> CGFloat {
        switch direction {
        case .forward: lowerEdgeOffset(lineMaxY)
        case .backward: upperEdgeOffset(lineMinY)
        }
    }

    private func upperEdgeOffset(_ lineMinY: CGFloat) -> CGFloat { lineMinY - top - third }
    private func lowerEdgeOffset(_ lineMaxY: CGFloat) -> CGFloat { lineMaxY - top - 2 * third }
}
