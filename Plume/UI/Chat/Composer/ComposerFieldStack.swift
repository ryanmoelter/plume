import SwiftUI

/// The composer's panel content: the rows above the field, the field, and the
/// controls below it. A change in height eases.
///
/// The field is anchored by its top whichever edge the panel is pinned by, so
/// the first line keeps its place while the height catches up with the text.
struct ComposerFieldStack<Rows: View, Field: View, Controls: View>: View {
    /// Nil changes the height at once.
    let animation: Animation?
    /// Whether the panel is pinned by its bottom edge.
    let growsUp: Bool
    @ViewBuilder let rows: Rows
    @ViewBuilder let field: Field
    @ViewBuilder let controls: Controls

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) { rows }
                .animatedHeight(animation, alignment: growsUp ? .bottom : .top)
            field
                .animatedHeight(animation, alignment: .top)
                #if DEBUG
                .composerResizeProbe(.field)
                #endif
            controls
        }
    }
}

enum ComposerHeightMotion {
    static func animation(
        reducesMotion: Bool,
        animatesChatMotion: Bool,
        slowFactor: Double = SwitchTransitionStyle.slowFactor
    ) -> Animation? {
        guard animatesChatMotion, !reducesMotion else { return nil }
        return .snappy(duration: 0.2 * slowFactor)
    }
}
