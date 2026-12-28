import Foundation

/// The steps a corner radius in the interface comes from. A box nested in
/// another takes the radius `ComposerPanelMetrics.concentricRadius` gives it
/// instead, so the gap between the two corners stays even.
///
/// Marks smaller than a line of text, such as checkboxes and meters, keep
/// their own numbers.
nonisolated enum CornerRadius {
    /// Chips, tags and small hover washes.
    static let small: CGFloat = 4
    /// Controls, list rows, code blocks and thumbnails.
    static let medium: CGFloat = 8
    /// Cards and banners.
    static let large: CGFloat = 12
    /// Overlays and dialogs that cover a tab's content.
    static let overlay: CGFloat = 16
    /// The composer and the glass panels that float like it.
    static let panel: CGFloat = 20
}
