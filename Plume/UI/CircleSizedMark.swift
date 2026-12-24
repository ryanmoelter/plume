import SwiftUI

/// A brand mark drawn the size of a `circle` SF Symbol at the surrounding
/// font and image scale, tinted by the surrounding foreground style. A
/// circular mark so matches the status glyphs beside it.
struct CircleSizedMark: View {
    let imageName: String

    var body: some View {
        Image(systemName: "circle")
            .fontWeight(.regular)
            .hidden()
            .overlay {
                Image(imageName)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    // A symbol's image is wider than its ring; the asset has no margin.
                    .scaleEffect(LinearProgressGlyphMetrics.ringShareOfBox)
            }
            .accessibilityHidden(true)
    }
}
