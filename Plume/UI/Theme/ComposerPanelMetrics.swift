import Foundation

/// The geometry of the floating composer panel: how a box inside it is
/// rounded.
///
/// One radius decides the rest, so the panel and the composer box inside it
/// stay a family however the panel's own radius moves.
enum ComposerPanelMetrics {
    /// The radius that keeps an even gap around the corner of a box inset by
    /// `inset` inside a container rounded to `outer`.
    static func concentricRadius(outer: CGFloat, inset: CGFloat) -> CGFloat {
        max(outer - inset, 0)
    }

    /// How far a suggestion panel's rows sit inside its box.
    static let suggestionRowInset: CGFloat = Spacing.s / 2

    /// A suggestion row's padding around its text. With `suggestionRowInset`
    /// it adds up to `Spacing.s`, which leaves a gap between the box and the
    /// glass, so all three corners nest.
    static let suggestionRowPadding: CGFloat = Spacing.s / 2

    /// What a suggestion row's text pays inside the box before it starts,
    /// which is also how far the box steps out past the composer's content.
    static func suggestionTextInset(rowPadding: CGFloat = suggestionRowPadding) -> CGFloat {
        suggestionRowInset + rowPadding
    }
}
