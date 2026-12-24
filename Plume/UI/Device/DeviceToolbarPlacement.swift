import CoreGraphics

/// Where a device tab puts its toolbar: the side that leaves the fitted device frame the most area.
nonisolated enum DeviceToolbarPlacement: Equatable {
    case top
    case leading

    static let topThickness: CGFloat = 36
    static let leadingThickness: CGFloat = 40

    /// `deviceAspect` is width over height, and stays the same when the device turns, so a turn never
    /// moves a button from under the pointer. It is the upright shape, or for a physical device the shape
    /// it connected in. Nil or non-positive means unknown, which keeps the toolbar on top. A tie also
    /// stays on top.
    static func choose(tabSize: CGSize, deviceAspect: CGFloat?) -> DeviceToolbarPlacement {
        guard let aspect = deviceAspect, aspect > 0, tabSize.width > 0, tabSize.height > 0 else { return .top }
        let top = fittedArea(aspect: aspect, in: CGSize(width: tabSize.width, height: tabSize.height - topThickness))
        let leading = fittedArea(aspect: aspect, in: CGSize(width: tabSize.width - leadingThickness, height: tabSize.height))
        return leading > top ? .leading : .top
    }

    /// The aspect to choose from once a device reports `size`. A physical device swaps its width and
    /// height when it turns, which keeps `current`; a display of another shape replaces it.
    static func aspect(of size: CGSize?, keeping current: CGFloat?) -> CGFloat? {
        guard let size, size.width > 0, size.height > 0 else { return current }
        let aspect = size.width / size.height
        if let current, abs(aspect * current - 1) < 0.02 { return current }
        return aspect
    }

    private static func fittedArea(aspect: CGFloat, in size: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 0 }
        let width = min(size.width, size.height * aspect)
        return width * (width / aspect)
    }
}
