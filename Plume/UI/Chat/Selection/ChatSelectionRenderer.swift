import AppKit
import SwiftUI

/// Draws a chat `Text` with its share of the transcript's selection behind
/// it, its code chips over that, and the word reveal over both when the
/// reveal has not passed it.
///
/// SwiftUI's own selection draws without consulting a `TextRenderer`, which
/// is why the transcript does its own.
struct ChatSelectionRenderer: TextRenderer {
    var reveal: WordReveal?
    /// This `Text`'s own offsets.
    var selected: Range<Int>?
    var highlight: Color
    var text: String
    var chips: InlineChips?
    /// Find-in-chat matches, in this `Text`'s own offsets.
    var findMatches: [Range<Int>] = []
    var currentFindMatch: Range<Int>?
    /// Nil while there is no match to draw.
    var findStyle: ChatFindHighlightStyle?

    var displayPadding: EdgeInsets {
        var padding = chips?.displayPadding ?? EdgeInsets()
        if findStyle != nil {
            padding.leading = max(padding.leading, ChatFindHighlightStyle.outset)
            padding.trailing = max(padding.trailing, ChatFindHighlightStyle.outset)
        }
        return padding
    }

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        // A match the streaming reveal has not reached would highlight blank space.
        let isShown: (Int) -> Bool = { index in reveal?.hasReached(index) ?? true }
        if let findStyle {
            let tint = findStyle.color.opacity(findStyle.tintOpacity)
            for match in findMatches {
                fill(
                    match, with: tint, stroke: match == currentFindMatch ? findStyle.color : nil,
                    outset: ChatFindHighlightStyle.outset, cornerRadius: 3, layout: layout, shownOnly: isShown, in: &ctx
                )
            }
        }
        if let selected, !selected.isEmpty { fill(selected, with: highlight, layout: layout, in: &ctx) }
        chips?.draw(layout: layout, reveal: reveal, in: &ctx)
        if let reveal {
            reveal.draw(layout: layout, in: &ctx)
        } else {
            layout.forEach { ctx.draw($0) }
        }
    }

    /// One band per line, from the first glyph in `selected` to the last,
    /// the line's full height.
    private func fill(
        _ selected: Range<Int>,
        with color: Color,
        stroke: Color? = nil,
        outset: CGFloat = 0,
        cornerRadius: CGFloat = 0,
        layout: Text.Layout,
        shownOnly isShown: (Int) -> Bool = { _ in true },
        in ctx: inout GraphicsContext
    ) {
        guard let origin = ChatTextGeometry.origin(of: layout) else { return }
        let lineStarts = WordReveal.lineStarts(
            of: layout, from: origin, paragraphStarts: WordReveal.paragraphStarts(in: text)
        )
        for (line, lineStart) in zip(layout, lineStarts) {
            var band: CGRect?
            for run in line {
                for slice in run {
                    guard let index = slice.characterIndices.first else { continue }
                    let offset = lineStart + origin.distance(to: index)
                    guard selected.contains(offset), isShown(offset) else { continue }
                    let rect = slice.typographicBounds.rect
                    band = band.map { $0.union(rect) } ?? rect
                }
            }
            guard let band else { continue }
            let lineRect = line.typographicBounds.rect
            let rect = CGRect(x: band.minX, y: lineRect.minY, width: band.width, height: lineRect.height)
                .insetBy(dx: -outset, dy: 0)
            ctx.fill(Path(roundedRect: rect, cornerRadius: cornerRadius), with: .color(color))
            if let stroke {
                // Inset by half the width, so the border stays inside the
                // line's band and never touches the next line's.
                let width = ChatFindHighlightStyle.borderWidth
                let border = Path(roundedRect: rect.insetBy(dx: width / 2, dy: width / 2), cornerRadius: cornerRadius)
                ctx.stroke(border, with: .color(stroke), lineWidth: width)
            }
        }
    }
}

/// Records a selectable `Text`'s layout and frame for hit-testing. Both
/// arrive in callbacks rather than during `body` or a draw.
struct ChatSelectionRecorder: ViewModifier {
    let span: ChatSelectionSpan
    let text: String
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        let registry = span.store.layouts
        let pieceID = span.pieceID
        let offset = span.offset
        let text = text
        let owner = owner
        content
            .onPreferenceChange(Text.LayoutKey.self) { layouts in
                let layout = layouts.first?.layout
                MainActor.assumeIsolated {
                    registry.setLayout(layout, text: text, pieceID: pieceID, offset: offset, owner: owner)
                }
            }
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named(ChatSelectionGeometry.rowSpace))
            } action: { frame in
                registry.setFrame(frame, text: text, pieceID: pieceID, offset: offset, owner: owner)
            }
            .onDisappear { registry.remove(pieceID, offset: offset, owner: owner) }
    }
}

/// How find in the chat marks a match: a light tint of `color` behind every
/// match, and a border at full strength around the current one. Drawn under
/// the selection, so a selected match still reads as selected. The text keeps
/// its own color, so the tint stays light enough to read it through.
struct ChatFindHighlightStyle: Equatable {
    var color: Color
    var tintOpacity: Double

    static let borderWidth: CGFloat = 1.5
    /// Room past the first and last glyph, so the border clears them.
    static let outset: CGFloat = 2

    /// Lum's regular lemon for the appearance, rather than its bright one,
    /// which reads differently against dark and light backgrounds.
    static func lemonTarget(dark: Bool) -> HexRGB {
        ExtendedHue.lemon.lumTextRGB(dark: dark)
    }

    /// The theme's 12 hues in their regular variants.
    static func candidates(
        slot: (Int) -> HexRGB?,
        extended: (ExtendedHue) -> HexRGB?
    ) -> [PaletteHue: HexRGB] {
        var candidates: [PaletteHue: HexRGB] = [:]
        for index in LinearStateColor.slots {
            candidates[.slot(index)] = slot(index) ?? LinearStateColor.fallbackSlots[index]
        }
        for hue in ExtendedHue.allCases {
            candidates[.extended(hue)] = extended(hue)
        }
        return candidates
    }

    /// The candidate nearest Lum's lemon, by hue first, so a theme whose
    /// yellow is dim still marks matches in yellow rather than a brighter
    /// green.
    static func automatic(among candidates: [PaletteHue: HexRGB], dark: Bool) -> HexRGB {
        let target = lemonTarget(dark: dark)
        return LinearStateColor.nearest(to: target, among: candidates) { $0.hueDistance(to: $1) }
            .flatMap { candidates[$0] } ?? target
    }
}

extension PieceSelection {
    func highlight(accent: Color) -> Color {
        isActive ? accent.opacity(0.3) : Color(nsColor: .unemphasizedSelectedTextBackgroundColor)
    }
}
