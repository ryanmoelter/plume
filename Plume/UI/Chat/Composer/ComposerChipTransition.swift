import CoreGraphics
import Foundation

/// What a composer chip change animates, worked out from the chips and the
/// layout before and after it. Geometry is in the text view's coordinates.
///
/// A change that leaves every visible line break where it was slides: the
/// changed chips crossfade while their width opens or closes, and the rest of
/// each line follows. A change that moves line breaks or the text's height
/// crossfades the text that changed, in place.
nonisolated enum ComposerChipTransition {
    struct Edit: Equatable, Sendable {
        /// What the edit replaces, in the old text.
        var range: NSRange
        var replacementLength: Int

        var delta: Int { replacementLength - range.length }
        var newRange: NSRange { NSRange(location: range.location, length: replacementLength) }

        /// `old` in the new text, or nil when the edit changes its characters.
        func mapping(_ old: NSRange) -> NSRange? {
            if NSMaxRange(old) <= range.location { return old }
            if old.location >= NSMaxRange(range) { return NSRange(location: old.location + delta, length: old.length) }
            return nil
        }

        /// `new` in the old text, or nil when the edit wrote its characters.
        func unmapping(_ new: NSRange) -> NSRange? {
            if NSMaxRange(new) <= range.location { return new }
            if new.location >= NSMaxRange(newRange) { return NSRange(location: new.location - delta, length: new.length) }
            return nil
        }

        func mappingLineStart(_ location: Int) -> Int {
            location <= range.location ? location : max(range.location, location + delta)
        }
    }

    /// What of a chip changes its layout. Tint and icon only redraw.
    struct Chip: Equatable, Sendable {
        var range: NSRange
        var title: String?
        var titleWidthLimit: CGFloat?
        var brand: ReferenceChipBrand?
    }

    /// One place where the text changes between token and chip, or where a
    /// chip changes size. A span pairs every old and new chip that overlap.
    struct ChangedSpan: Equatable, Sendable {
        var old: NSRange
        var new: NSRange
        /// The edit writes inside the span, so its text changes too.
        var touchesEdit: Bool
        /// One chip before and after, so its wash stays through the change.
        var keepsChip = false
    }

    static func changedSpans(old: [Chip], new: [Chip], edit: Edit?) -> [ChangedSpan] {
        var remainingNew = new
        var items: [(old: NSRange?, new: NSRange?, touches: Bool, keepsChip: Bool)] = []
        for chip in old {
            let mapped = edit.map { $0.mapping(chip.range) } ?? chip.range
            if let mapped, let index = remainingNew.firstIndex(where: { $0.range == mapped }) {
                var moved = chip
                moved.range = mapped
                if remainingNew[index] == moved {
                    remainingNew.remove(at: index)
                    continue
                }
                items.append((chip.range, remainingNew[index].range, false, true))
                remainingNew.remove(at: index)
                continue
            }
            items.append((chip.range, mapped, mapped == nil, false))
        }
        for chip in remainingNew {
            let unmapped = edit.map { $0.unmapping(chip.range) } ?? chip.range
            items.append((unmapped, chip.range, unmapped == nil, false))
        }
        guard !items.isEmpty else { return [] }

        var spans: [ChangedSpan] = items.map { item in
            let old = item.old ?? edit?.range ?? NSRange(location: item.new?.location ?? 0, length: 0)
            let new = item.new ?? edit?.newRange ?? NSRange(location: item.old?.location ?? 0, length: 0)
            var touches = item.touches
            if let edit {
                touches = touches || intersects(edit.range, old) || intersects(edit.newRange, new)
            }
            return ChangedSpan(old: old, new: new, touchesEdit: touches, keepsChip: item.keepsChip)
        }
        spans.sort { $0.new.location < $1.new.location }
        var merged: [ChangedSpan] = []
        for span in spans {
            if let last = merged.last, overlaps(last.new, span.new) || overlaps(last.old, span.old) {
                merged[merged.count - 1] = ChangedSpan(
                    old: NSUnionRange(last.old, span.old),
                    new: NSUnionRange(last.new, span.new),
                    touchesEdit: last.touchesEdit || span.touchesEdit
                )
            } else {
                merged.append(span)
            }
        }
        return merged
    }

    /// Whether an edit inside `range` changes characters of `span`: a
    /// replacement that overlaps it, or an insertion strictly inside it.
    private static func intersects(_ edit: NSRange, _ span: NSRange) -> Bool {
        if edit.length == 0 { return edit.location > span.location && edit.location < NSMaxRange(span) }
        return NSIntersectionRange(edit, span).length > 0
    }

    private static func overlaps(_ a: NSRange, _ b: NSRange) -> Bool {
        NSIntersectionRange(a, b).length > 0 || (a.length == 0 && NSLocationInRange(a.location, b))
            || (b.length == 0 && NSLocationInRange(b.location, a))
    }

    /// A cheap check, run on every keystroke, for whether an edit could
    /// change any chip: it lands within a character of one, or what it
    /// types, or the token it ends, could be a reference.
    static func mayChangeChips(text: NSString, edit: Edit, replacement: String, chips: [NSRange]) -> Bool {
        let editEnd = NSMaxRange(edit.range)
        if chips.contains(where: { $0.location <= editEnd + 1 && NSMaxRange($0) + 1 >= edit.range.location }) {
            return true
        }
        if looksLikeReference(replacement) { return true }
        var start = min(edit.range.location, text.length)
        let limit = max(0, start - 200)
        while start > limit, !isSpace(text.character(at: start - 1)) { start -= 1 }
        return looksLikeReference(text.substring(with: NSRange(location: start, length: min(edit.range.location, text.length) - start)))
    }

    private static func isSpace(_ character: unichar) -> Bool {
        character == 0x20 || character == 0x09 || character == 0x0A || character == 0x0D
    }

    private static func looksLikeReference(_ token: String) -> Bool {
        if token.contains(where: { $0 == "@" || $0 == "#" || $0 == "!" }) || token.contains("://") || token.contains("](") {
            return true
        }
        let characters = Array(token)
        for index in characters.indices where characters[index] == "-" {
            if index > 0, index + 1 < characters.count,
               characters[index - 1].isLetter || characters[index - 1].isNumber,
               characters[index + 1].isNumber {
                return true
            }
        }
        return false
    }

    // MARK: - Geometry

    struct LineGeometry: Equatable, Sendable {
        var range: NSRange
        var rect: CGRect
        /// Where the line's paragraph starts in the text.
        var paragraph: Int
        /// A chip's wash fills the line's top pixel row.
        var hasChip = false
    }

    struct SpanGeometry: Equatable, Sendable {
        /// The line holding the span's first character, by index into the
        /// geometry's lines, or nil when it isn't among them.
        var startLine: Int?
        var endLine: Int?
        /// `washInset` left of the chip's wash, where the text before it ends.
        var left: CGFloat
        /// Where the text after the span starts.
        var end: CGFloat

        static let washInset: CGFloat = 1
    }

    struct Geometry: Equatable, Sendable {
        /// Top to bottom.
        var lines: [LineGeometry]
        /// One per changed span, in the same order.
        var spans: [SpanGeometry]
    }

    struct ChipSlide: Equatable, Sendable {
        /// The chip's region in the old image.
        var old: CGRect
        /// The chip's region in the new image.
        var new: CGRect
        /// Set when a chip shows on both sides.
        var wash: WashSlide?
    }

    /// A chip's wash, resized from its old rect to its new one.
    struct WashSlide: Equatable, Sendable {
        var old: CGRect
        var new: CGRect
    }

    /// Text that moves unchanged: drawn from the new image at `source`,
    /// sliding in from `fromX`.
    struct RunSlide: Equatable, Sendable {
        var source: CGRect
        var fromX: CGFloat
        var dx: CGFloat { source.minX - fromX }
    }

    struct LineSlide: Equatable, Sendable {
        /// What the pieces replace, out to the column's end.
        var hole: CGRect
        var chips: [ChipSlide]
        var runs: [RunSlide]
    }

    /// Nil when the change can't slide, or no changed span is on screen
    /// before or after. `overhang` is how far descenders draw below a line's
    /// rect. The pieces take it along unless the next line has a chip, whose
    /// wash would move with them.
    static func slides(
        old: Geometry,
        new: Geometry,
        spans: [ChangedSpan],
        edit: Edit?,
        visibleRect: CGRect,
        columnEnd: CGFloat,
        overhang: CGFloat = 0
    ) -> [LineSlide]? {
        let isVisible = zip(old.spans, new.spans).contains { o, n in
            o.startLine != nil || o.endLine != nil || n.startLine != nil || n.endLine != nil
        }
        guard isVisible, old.spans.count == spans.count, new.spans.count == spans.count else { return nil }
        guard !spans.contains(where: \.touchesEdit), sameLineBreaks(old, new, edit: edit) else { return nil }
        return lineSlides(old: old, new: new, spans: spans, columnEnd: columnEnd, visibleRect: visibleRect, overhang: overhang)
    }

    private static func sameLine(_ old: LineGeometry, _ new: LineGeometry, edit: Edit?) -> Bool {
        let start = edit.map { $0.mappingLineStart(old.range.location) } ?? old.range.location
        return start == new.range.location
            && abs(old.rect.minY - new.rect.minY) < 0.5
            && abs(old.rect.height - new.rect.height) < 0.5
    }

    /// Whether every line starts at the same text and place. Both sides must
    /// cover the same rect.
    static func sameLineBreaks(_ old: Geometry, _ new: Geometry, edit: Edit?) -> Bool {
        old.lines.count == new.lines.count && zip(old.lines, new.lines).allSatisfy { sameLine($0, $1, edit: edit) }
    }

    private static func lineSlides(
        old: Geometry,
        new: Geometry,
        spans: [ChangedSpan],
        columnEnd: CGFloat,
        visibleRect: CGRect,
        overhang: CGFloat
    ) -> [LineSlide]? {
        var byLine: [Int: [(old: SpanGeometry, new: SpanGeometry, keepsChip: Bool)]] = [:]
        for ((o, n), span) in zip(zip(old.spans, new.spans), spans) {
            guard let line = n.startLine, o.startLine == line, o.endLine == line, n.endLine == line else { return nil }
            byLine[line, default: []].append((o, n, span.keepsChip))
        }
        var slides: [LineSlide] = []
        for line in byLine.keys.sorted() {
            let lineRect = new.lines[line].rect
            let next = line + 1
            let washBelow = byLine[next] != nil
                || [old, new].contains { $0.lines.indices.contains(next) && $0.lines[next].hasChip }
            var rect = lineRect
            if !washBelow { rect.size.height += overhang }
            func wash(_ span: SpanGeometry) -> CGRect {
                let left = span.left + SpanGeometry.washInset
                return CGRect(x: left, y: lineRect.minY, width: max(0, min(span.end, columnEnd) - left), height: lineRect.height)
            }
            let items = byLine[line]!.sorted { $0.new.left < $1.new.left }
            let first = min(items[0].old.left, items[0].new.left)
            var chips: [ChipSlide] = []
            var runs: [RunSlide] = []
            var right = columnEnd
            for (index, item) in items.enumerated() {
                let oldLeft = index == 0 ? first : item.old.left
                let newLeft = index == 0 ? first : item.new.left
                guard item.old.end >= oldLeft, item.new.end >= newLeft else { return nil }
                chips.append(ChipSlide(
                    old: CGRect(x: oldLeft, y: rect.minY, width: item.old.end - oldLeft, height: rect.height),
                    new: CGRect(x: newLeft, y: rect.minY, width: item.new.end - newLeft, height: rect.height),
                    wash: item.keepsChip ? WashSlide(old: wash(item.old), new: wash(item.new)) : nil
                ))
                right = max(right, item.old.end, item.new.end)
                let runEnd = index + 1 < items.count ? items[index + 1].new.left : columnEnd
                if index + 1 < items.count, runEnd < item.new.end - 0.5 { return nil }
                if runEnd > item.new.end {
                    runs.append(RunSlide(
                        source: CGRect(x: item.new.end, y: rect.minY, width: runEnd - item.new.end, height: rect.height),
                        fromX: item.old.end
                    ))
                }
            }
            right = max(right, visibleRect.maxX)
            slides.append(LineSlide(
                hole: CGRect(x: first, y: rect.minY, width: right - first, height: rect.height),
                chips: chips,
                runs: runs
            ))
        }
        return slides
    }

    // MARK: - Reflow

    /// A change that moves line breaks: the old text fades out where it was
    /// while the new text fades in where it is.
    struct Reflow: Equatable, Sendable {
        /// Regions of the old image that fade out.
        var fadingOut: [CGRect] = []
        /// Regions of the new layout that fade in. Text in neither list is
        /// the same in both layouts.
        var fadingIn: [CGRect] = []
        var tail: Tail?
    }

    /// The last lines, unchanged but moved up or down by the lines above.
    struct Tail: Equatable, Sendable {
        /// Their region in the old image.
        var old: CGRect
        /// Where they start in the new layout.
        var newTop: CGFloat
    }

    /// Nil when every line break and the height stay where they were.
    /// `heightChanged` covers lines past the end of both geometries.
    /// `overhang` is as in `slides`. `movesTail` keeps the unchanged last
    /// lines out of the crossfade.
    static func reflow(
        old: Geometry,
        new: Geometry,
        edit: Edit?,
        visibleRect: CGRect,
        overhang: CGFloat = 0,
        heightChanged: Bool = false,
        movesTail: Bool
    ) -> Reflow? {
        guard heightChanged || !sameLineBreaks(old, new, edit: edit) else { return nil }

        func isChanged(_ line: Int, in geometry: Geometry) -> Bool {
            geometry.spans.contains { span in
                guard let start = span.startLine ?? span.endLine, let end = span.endLine ?? span.startLine else { return false }
                return start <= line && line <= end
            }
        }
        func sameText(_ oldLine: Int, _ newLine: Int) -> Bool {
            guard !isChanged(oldLine, in: old), !isChanged(newLine, in: new) else { return false }
            let (o, n) = (old.lines[oldLine], new.lines[newLine])
            return edit.map { $0.mapping(o.range) } ?? o.range == n.range && abs(o.rect.height - n.rect.height) < 0.5
        }

        var tailCount = 0
        if movesTail {
            while tailCount < min(old.lines.count, new.lines.count),
                  sameText(old.lines.count - 1 - tailCount, new.lines.count - 1 - tailCount) {
                tailCount += 1
            }
        }
        let common = min(old.lines.count, new.lines.count)
        let still = Set((0..<common).filter {
            sameText($0, $0) && abs(old.lines[$0].rect.minY - new.lines[$0].rect.minY) < 0.5
        })

        /// Where the first difference on a line both layouts start alike is.
        func left(of line: Int) -> CGFloat {
            guard line < common, sameLine(old.lines[line], new.lines[line], edit: edit),
                  abs(old.lines[line].rect.minX - new.lines[line].rect.minX) < 0.5
            else { return visibleRect.minX }
            let spans = (old.spans + new.spans).filter { $0.startLine == line }.map(\.left)
            return max(visibleRect.minX, min(old.lines[line].rect.maxX, new.lines[line].rect.maxX, spans.min() ?? .infinity))
        }
        /// Descenders draw below their line, so each region starts and ends
        /// that much lower, unless a chip's wash fills the row.
        func top(of line: Int, in geometry: Geometry) -> CGFloat {
            guard geometry.lines.indices.contains(line) else { return (geometry.lines.last?.rect.maxY ?? 0) + overhang }
            return geometry.lines[line].rect.minY + (line == 0 || geometry.lines[line].hasChip ? 0 : overhang)
        }
        func regions(_ geometry: Geometry) -> [CGRect] {
            (0..<geometry.lines.count - tailCount).filter { !still.contains($0) }.map { line in
                let x = left(of: line)
                let y = top(of: line, in: geometry)
                return CGRect(x: x, y: y, width: visibleRect.maxX - x, height: top(of: line + 1, in: geometry) - y)
            }
        }

        var reflow = Reflow(fadingOut: regions(old), fadingIn: regions(new))
        if tailCount > 0 {
            let oldTop = top(of: old.lines.count - tailCount, in: old)
            let newTop = top(of: new.lines.count - tailCount, in: new)
            let bottom = top(of: old.lines.count, in: old)
            if abs(oldTop - newTop) >= 0.5 {
                reflow.tail = Tail(
                    old: CGRect(x: visibleRect.minX, y: oldTop, width: visibleRect.width, height: bottom - oldTop),
                    newTop: newTop
                )
            }
        }
        return reflow
    }

    /// `rect` less `holes`, as rects. Each hole runs from its left edge to
    /// the right of `rect`, and no two holes share a row.
    static func baseRects(in rect: CGRect, excluding holes: [CGRect]) -> [CGRect] {
        var result: [CGRect] = []
        var y = rect.minY
        for hole in holes.sorted(by: { $0.minY < $1.minY }) {
            let top = max(hole.minY, rect.minY)
            let bottom = min(hole.maxY, rect.maxY)
            guard bottom > top else { continue }
            if top > y { result.append(CGRect(x: rect.minX, y: y, width: rect.width, height: top - y)) }
            if hole.minX > rect.minX {
                result.append(CGRect(x: rect.minX, y: top, width: min(hole.minX, rect.maxX) - rect.minX, height: bottom - top))
            }
            y = max(y, bottom)
        }
        if rect.maxY > y { result.append(CGRect(x: rect.minX, y: y, width: rect.width, height: rect.maxY - y)) }
        return result
    }
}
