import AppKit
import SwiftUI

/// Draws a file tab's image in the space the tab gives it. How the image is
/// scaled and placed is decided here and nowhere else.
struct FileImageCanvas: View {
    let image: NSImage
    let isAnimated: Bool

    var body: some View {
        Group {
            if isAnimated {
                AnimatedImageView(image: image)
            } else {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            }
        }
        .fittedInTab(image.size)
    }
}

extension View {
    /// Centers media in its tab, scaled down to fit and never above
    /// `naturalSize`.
    func fittedInTab(_ naturalSize: CGSize) -> some View {
        aspectRatio(naturalSize, contentMode: .fit)
            .frame(maxWidth: naturalSize.width, maxHeight: naturalSize.height)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
    }
}
