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

    var displayPadding: EdgeInsets { chips?.displayPadding ?? EdgeInsets() }

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        // A match the streaming reveal has not reached would highlight blank space.
        let isShown: (Int) -> Bool = { index in reveal?.hasReached(index) ?? true }
        for match in findMatches where match != currentFindMatch {
            fill(match, with: ChatFindHighlight.match, cornerRadius: 3, layout: layout, shownOnly: isShown, in: &ctx)
        }
        if let currentFindMatch {
            fill(
                currentFindMatch, with: ChatFindHighlight.current, stroke: ChatFindHighlight.currentStroke,
                cornerRadius: 3, layout: layout, shownOnly: isShown, in: &ctx
            )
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
            let path = Path(roundedRect: rect, cornerRadius: cornerRadius)
            ctx.fill(path, with: .color(color))
            if let stroke { ctx.stroke(path, with: .color(stroke), lineWidth: 1) }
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

/// Drawn under the selection, so a selected match still reads as selected.
enum ChatFindHighlight {
    static let match = Color(nsColor: .findHighlightColor).opacity(0.25)
    /// Not opaque: the text draws in its own color over it, and white text
    /// on solid yellow is unreadable in dark mode. The stroke carries the
    /// difference from the other matches instead.
    static let current = Color(nsColor: .findHighlightColor).opacity(0.55)
    static let currentStroke = Color(nsColor: .findHighlightColor)
}

extension PieceSelection {
    func highlight(accent: Color) -> Color {
        isActive ? accent.opacity(0.3) : Color(nsColor: .unemphasizedSelectedTextBackgroundColor)
    }
}
