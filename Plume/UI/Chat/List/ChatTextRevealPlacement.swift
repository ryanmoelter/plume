import CoreGraphics

/// Where revealing a line of text scrolls the list. The readable band runs
/// from `top` below the viewport's top edge to `bottom` above its foot. A
/// line already in the band's middle third stays put; any other line moves
/// the shortest way into it, so one below lands on the third's lower edge and
/// one above on its upper edge.
struct ChatTextRevealPlacement {
    var viewportHeight: CGFloat
    var top: CGFloat
    var bottom: CGFloat

    /// The offset that places a line spanning `lineMinY...lineMaxY` in
    /// document coordinates, or nil to leave the viewport at `offset`.
    func offset(placing lineMinY: CGFloat, _ lineMaxY: CGFloat, from offset: CGFloat) -> CGFloat? {
        let third = max(viewportHeight - top - bottom, 0) / 3
        let upper = offset + top + third
        let lower = upper + third
        if lineMinY < upper { return lineMinY - top - third }
        if lineMaxY > lower { return lineMaxY - top - 2 * third }
        return nil
    }
}
