import CoreGraphics
import Foundation

/// What a composer chip change animates, worked out from the chips and the
/// layout before and after it. Geometry is in the text view's coordinates.
///
/// A change that leaves every visible line break where it was slides: the
/// changed chips crossfade while their width opens or closes, and the rest of
/// each line follows. Anything else crossfades the region the change reflows.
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
    }

    static func changedSpans(old: [Chip], new: [Chip], edit: Edit?) -> [ChangedSpan] {
        var remainingNew = new
        var items: [(old: NSRange?, new: NSRange?, touches: Bool)] = []
        for chip in old {
            let mapped = edit.map { $0.mapping(chip.range) } ?? chip.range
            if let mapped, let index = remainingNew.firstIndex(where: { $0.range == mapped }) {
                var moved = chip
                moved.range = mapped
                if remainingNew[index] == moved {
                    remainingNew.remove(at: index)
                    continue
                }
                items.append((chip.range, remainingNew[index].range, false))
                remainingNew.remove(at: index)
                continue
            }
            items.append((chip.range, mapped, mapped == nil))
        }
        for chip in remainingNew {
            let unmapped = edit.map { $0.unmapping(chip.range) } ?? chip.range
            items.append((unmapped, chip.range, unmapped == nil))
        }
        guard !items.isEmpty else { return [] }

        var spans: [ChangedSpan] = items.map { item in
            let old = item.old ?? edit?.range ?? NSRange(location: item.new?.location ?? 0, length: 0)
            let new = item.new ?? edit?.newRange ?? NSRange(location: item.old?.location ?? 0, length: 0)
            var touches = item.touches
            if let edit {
                touches = touches || intersects(edit.range, old) || intersects(edit.newRange, new)
            }
            return ChangedSpan(old: old, new: new, touchesEdit: touches)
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
    }

    struct SpanGeometry: Equatable, Sendable {
        /// The line holding the span's first character, by index into the
        /// geometry's lines, or nil when it isn't among them.
        var startLine: Int?
        var endLine: Int?
        /// Just left of the chip's wash, where the text before it ends.
        var left: CGFloat
        /// Where the text after the span starts.
        var end: CGFloat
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

    enum Plan: Equatable, Sendable {
        case slide([LineSlide])
        case crossfade(region: CGRect)

        var holes: [CGRect] {
            switch self {
            case .slide(let lines): lines.map(\.hole)
            case .crossfade(let region): [region]
            }
        }
    }

    /// Nil when no changed span is on screen before or after.
    static func plan(
        old: Geometry,
        new: Geometry,
        spans: [ChangedSpan],
        edit: Edit?,
        allowsMotion: Bool,
        visibleRect: CGRect,
        columnEnd: CGFloat
    ) -> Plan? {
        let isVisible = zip(old.spans, new.spans).contains { o, n in
            o.startLine != nil || o.endLine != nil || n.startLine != nil || n.endLine != nil
        }
        guard isVisible, old.spans.count == spans.count, new.spans.count == spans.count else { return nil }
        if allowsMotion, !spans.contains(where: \.touchesEdit), sameLineBreaks(old, new, edit: edit),
           let slides = lineSlides(old: old, new: new, columnEnd: columnEnd, visibleRect: visibleRect) {
            return .slide(slides)
        }
        return .crossfade(region: crossfadeRegion(old: old, new: new, edit: edit, visibleRect: visibleRect))
    }

    private static func sameLine(_ old: LineGeometry, _ new: LineGeometry, edit: Edit?) -> Bool {
        let start = edit.map { $0.mappingLineStart(old.range.location) } ?? old.range.location
        return start == new.range.location
            && abs(old.rect.minY - new.rect.minY) < 0.5
            && abs(old.rect.height - new.rect.height) < 0.5
    }

    private static func sameLineBreaks(_ old: Geometry, _ new: Geometry, edit: Edit?) -> Bool {
        old.lines.count == new.lines.count && zip(old.lines, new.lines).allSatisfy { sameLine($0, $1, edit: edit) }
    }

    private static func lineSlides(old: Geometry, new: Geometry, columnEnd: CGFloat, visibleRect: CGRect) -> [LineSlide]? {
        var byLine: [Int: [(old: SpanGeometry, new: SpanGeometry)]] = [:]
        for (o, n) in zip(old.spans, new.spans) {
            guard let line = n.startLine, o.startLine == line, o.endLine == line, n.endLine == line else { return nil }
            byLine[line, default: []].append((o, n))
        }
        var slides: [LineSlide] = []
        for line in byLine.keys.sorted() {
            let rect = new.lines[line].rect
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
                    new: CGRect(x: newLeft, y: rect.minY, width: item.new.end - newLeft, height: rect.height)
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

    private static func crossfadeRegion(old: Geometry, new: Geometry, edit: Edit?, visibleRect: CGRect) -> CGRect {
        let common = min(old.lines.count, new.lines.count)
        var firstChanged = common
        for index in 0..<common where !sameLine(old.lines[index], new.lines[index], edit: edit) {
            firstChanged = index
            break
        }
        let spanLines = (old.spans + new.spans).compactMap(\.startLine)
        let firstLine = min(firstChanged, spanLines.min() ?? firstChanged)
        let tops = [old, new].compactMap { geometry in
            geometry.lines.indices.contains(firstLine) ? geometry.lines[firstLine].rect.minY : geometry.lines.last?.rect.maxY
        }
        let top = max(visibleRect.minY, tops.min() ?? visibleRect.minY)

        func paragraphBottom(_ geometry: Geometry) -> CGFloat? {
            guard let last = geometry.spans.compactMap({ $0.endLine ?? $0.startLine }).max() else { return nil }
            let paragraph = geometry.lines[last].paragraph
            let lines = geometry.lines.indices.filter { geometry.lines[$0].paragraph == paragraph }
            // A paragraph running past what was captured may reach further.
            guard let lastLine = lines.last, lastLine < geometry.lines.count - 1 else { return nil }
            return geometry.lines[lastLine].rect.maxY
        }
        var bottom = visibleRect.maxY
        if let oldBottom = paragraphBottom(old), let newBottom = paragraphBottom(new), abs(oldBottom - newBottom) < 0.5 {
            bottom = min(visibleRect.maxY, max(oldBottom, newBottom))
        }
        return CGRect(x: visibleRect.minX, y: top, width: visibleRect.width, height: max(0, bottom - top))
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
