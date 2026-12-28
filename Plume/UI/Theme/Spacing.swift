import Foundation

/// The steps a gap or inset in the interface comes from. Their base is fixed,
/// so chrome keeps its size when the chat's font grows; the chat list's
/// rhythm comes from `Dimensions`, which does scale.
///
/// Choose a step by what the gap does, so the same kind of gap is the same
/// size everywhere:
///
/// - `xxxs`: a title and its subtitle.
/// - `xxs`: a glyph and its label; chips in a row.
/// - `rowEdge`: above and below a row in a list, so two rows' text sits `s`
///   apart.
/// - `xs`: separate items in a row, stacked rows, an icon column and its
///   text, the ends of a chip, above and below a bar.
/// - `s`: the inside of a card, popover or bar, and its sections.
/// - `base`: the sections of a sheet or page.
/// - `l`: the inside of a sheet or page.
/// - `xl` and up: the parts of a page, and its top and bottom margins.
///
/// Hairlines, icon and control sizes, and offsets measured from text or AppKit
/// aren't spacing, and keep their own numbers. Corner radii come from
/// `CornerRadius`.
nonisolated enum Spacing {
    static let xxxs = scale.xxxs
    static let xxs = scale.xxs
    static let xs = scale.xs
    static let s = scale.s
    static let base = scale.base
    static let l = scale.l
    static let xl = scale.xl
    static let xxl = scale.xxl
    static let xxxl = scale.xxxl
    static let xxxxl = scale.xxxxl

    static let rowEdge = s / 2

    private static let scale = SpacingScale(base: 16)
}
