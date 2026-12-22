import CoreGraphics
import ImageIO

/// The size a file tab and an image diff draw an image at when nothing
/// scales it.
nonisolated enum ImageNaturalSize {
    /// A Retina screenshot's. A higher one is meant for print, and would open
    /// a 300 dpi plot at a quarter of its pixels.
    static let maximumDPI: Double = 144

    /// One, or less when the file records a resolution above 72 dpi.
    /// `properties` are ImageIO's.
    static func pointsPerPixel(_ properties: [CFString: Any]) -> CGFloat {
        let dpi = (properties[kCGImagePropertyDPIWidth] as? Double) ?? 72
        return 72 / min(max(dpi, 72), maximumDPI)
    }

    /// Whole points, since PNG records pixels per meter and 144 dpi comes
    /// back as 143.99.
    static func size(pixels: CGSize, pointsPerPixel: CGFloat) -> CGSize {
        CGSize(
            width: max((pixels.width * pointsPerPixel).rounded(), 1),
            height: max((pixels.height * pointsPerPixel).rounded(), 1)
        )
    }
}
