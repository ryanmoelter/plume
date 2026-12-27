import CoreGraphics
import Foundation

/// Which paragraphs and decorations of the composer or a markdown tab an
/// edit moved or changed, worked out from where they were laid out before and after it.
/// Positions are in the text view's coordinates.
nonisolated enum ComposerLineMotion {
    /// What places a line's text beside its content: a change starts or ends
    /// a list item, a quote, a heading or a code block.
    struct Style: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case text, heading, listItem, rule, code }
        var kind = Kind.text
        var depth = 0
        var quoteLevel = 0
    }

    struct Paragraph: Equatable, Sendable {
        /// Its index among the text's lines.
        var line: Int
        /// Where it starts in the text.
        var start: Int
        /// The length of its marker and the whitespace before it.
        var markerLength = 0
        /// Its length, without its line break.
        var length = 0
        /// The left end of its text, past any marker.
        var contentX: CGFloat
        /// The left ends of its first few characters.
        var leadingXs: [CGFloat] = []
        /// The top of its first line of text.
        var top: CGFloat
        var style = Style()

        var isEmpty: Bool { length <= markerLength }
    }

    struct Layout: Equatable, Sendable {
        var lineCount: Int
        /// The paragraphs near the visible ones, top to bottom.
        var paragraphs: [Paragraph]
    }

    struct Shift: Equatable, Sendable {
        /// Where the paragraph starts in the new text.
        var start: Int
        /// From where it is now to where it was.
        var offset: CGSize
    }

    /// Maps each line of the new text to the line of the old text it was.
    /// Lines the edit added map to nothing.
    static func oldLines(from old: Layout, to new: Layout, editStart: Int) -> (_ newLine: Int) -> Int? {
        let delta = new.lineCount - old.lineCount
        guard delta != 0 else { return { $0 } }
        let (shorter, longer) = delta > 0 ? (old, new) : (new, old)
        let count = abs(delta)
        guard let edited = shorter.paragraphs.last(where: { $0.start <= editStart }) ?? shorter.paragraphs.first else {
            return { _ in nil }
        }
        func isEmptyLikeEdited(_ line: Int) -> Bool {
            longer.paragraphs.contains { $0.line == line && $0.isEmpty && $0.style == edited.style }
        }
        // Return at the start of a line's text pushes that text down. An
        // empty line has no text to follow, so its style tells where it went.
        let movesText = editStart <= edited.start + edited.markerLength
            && (!edited.isEmpty || isEmptyLikeEdited(edited.line + count) && !isEmptyLikeEdited(edited.line))
        func longerLine(_ line: Int) -> Int { line > edited.line || (line == edited.line && movesText) ? line + count : line }
        if delta < 0 { return longerLine }
        return { line in
            if line < edited.line || (line == edited.line && !movesText) { return line }
            let shorterLine = line - count
            return shorterLine > edited.line || (shorterLine == edited.line && movesText) ? shorterLine : nil
        }
    }

    /// Every paragraph the edit moved.
    static func shifts(from old: Layout, to new: Layout, oldLine: (Int) -> Int?) -> [Shift] {
        let before = Dictionary(old.paragraphs.map { ($0.line, $0) }, uniquingKeysWith: { first, _ in first })
        return new.paragraphs.compactMap { paragraph -> Shift? in
            guard let line = oldLine(paragraph.line), let old = before[line] else { return nil }
            let offset = CGSize(width: oldContentX(of: paragraph, in: old) - paragraph.contentX, height: old.top - paragraph.top)
            guard abs(offset.width) >= 0.5 || abs(offset.height) >= 0.5 else { return nil }
            return Shift(start: paragraph.start, offset: offset)
        }
    }

    /// Where the first character of `new`'s text was. When a marker appears
    /// or goes, that character isn't where the old line's text started, so
    /// it is found by its distance from the end of the line.
    private static func oldContentX(of new: Paragraph, in old: Paragraph) -> CGFloat {
        guard new.style != old.style, !new.isEmpty else { return old.contentX }
        let offset = old.length - (new.length - new.markerLength)
        return old.leadingXs.indices.contains(offset) ? old.leadingXs[offset] : old.contentX
    }

    // MARK: Decorations

    /// The bullet, checkbox or rule of a line.
    enum Mark: Equatable, Sendable {
        case bullet(String)
        case checkbox(isChecked: Bool)
        case rule

        /// Whether one can fade into the other in place.
        func isSameKind(as other: Mark) -> Bool {
            switch (self, other) {
            case (.bullet, .bullet), (.checkbox, .checkbox), (.rule, .rule): true
            default: false
            }
        }
    }

    enum MarkChange: Equatable, Sendable {
        case appears
        /// Fades from the old mark, at the new one's place.
        case replaces(Mark)
    }

    static func change(from old: Mark?, to new: Mark) -> MarkChange? {
        guard let old, old.isSameKind(as: new) else { return .appears }
        return old == new ? nil : .replaces(old)
    }

    /// A code box or quote bar, and the lines it spans.
    struct Block: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case codeBox, quoteBar }
        var kind: Kind
        var rect: CGRect
        var lines: ClosedRange<Int>
        /// Where its first line starts in the text.
        var start: Int
    }

    /// The old block each new one was: the same kind with the same first or
    /// last line, the leftmost first when quotes nest. Deleting an opening
    /// fence makes the closing one open a different block.
    static func oldBlocks(from old: [Block], to new: [Block], oldLine: (Int) -> Int?) -> [Int?] {
        var unused = Array(old.indices)
        return new.map { block in
            let (first, last) = (oldLine(block.lines.lowerBound), oldLine(block.lines.upperBound))
            guard let position = unused.firstIndex(where: {
                old[$0].kind == block.kind && (old[$0].lines.lowerBound == first || old[$0].lines.upperBound == last)
            }) else {
                return nil
            }
            return unused.remove(at: position)
        }
    }

    /// Whether typing or deleting at `location` could change what kind of
    /// line it is in, rather than only its text. A letter can end a rule or
    /// a fence, so only what is before `location` rules a change out.
    static func mayChangeStyle(at location: Int, replacing length: Int, with replacement: String, in text: NSString) -> Bool {
        if replacement.rangeOfCharacter(from: .newlines) != nil { return true }
        if length > 0, text.rangeOfCharacter(from: .newlines, range: NSRange(location: location, length: length)).location != NSNotFound {
            return true
        }
        let markers = Set(" \t>-*_+`~#[]xX.)0123456789".utf16)
        var position = location
        while position > 0, location - position <= longestMarker {
            let character = text.character(at: position - 1)
            if Unicode.Scalar(character).map(CharacterSet.newlines.contains) == true { return true }
            guard markers.contains(character) else { return false }
            position -= 1
        }
        return position == 0
    }

    static let longestMarker = 24
}

extension ComposerDecorations.Decorations {
    /// What moves with the lines in `band`. Code boxes and quote bars span
    /// lines, so they move on their own.
    func moving(in band: CGRect) -> Self {
        var result = self
        result.keep { band.contains(y: $0) }
        result.codeBoxes = []
        result.quoteBars = []
        return result
    }

    func still(outside bands: [CGRect]) -> Self {
        var result = self
        result.keep { y in !bands.contains { $0.contains(y: y) } }
        return result
    }

    func marks(in band: CGRect) -> Self {
        .init(
            rules: rules.filter { band.contains(y: $0.midY) },
            bullets: bullets.filter { band.contains(y: $0.baselineOrigin.y) },
            checkboxes: checkboxes.filter { band.contains(y: $0.rect.midY) }
        )
    }

    func withoutMarks(in bands: [CGRect]) -> Self {
        var result = self
        result.keepMarks { y in !bands.contains { $0.contains(y: y) } }
        return result
    }

    var mark: ComposerLineMotion.Mark? {
        if let checkbox = checkboxes.first { return .checkbox(isChecked: checkbox.isChecked) }
        if let bullet = bullets.first { return .bullet(bullet.glyph) }
        return rules.isEmpty ? nil : .rule
    }

    /// The same marks at the same places, drawn as `mark`.
    func redrawn(as mark: ComposerLineMotion.Mark) -> Self {
        var result = self
        switch mark {
        case let .bullet(glyph): for index in result.bullets.indices { result.bullets[index].glyph = glyph }
        case let .checkbox(isChecked): for index in result.checkboxes.indices { result.checkboxes[index].isChecked = isChecked }
        case .rule: break
        }
        return result
    }

    private mutating func keep(_ isIncluded: (_ y: CGFloat) -> Bool) {
        chips.removeAll { !isIncluded($0.midY) }
        referenceChips.removeAll { !isIncluded(($0.rects.first ?? $0.iconRect).midY) }
        keepMarks(isIncluded)
    }

    private mutating func keepMarks(_ isIncluded: (_ y: CGFloat) -> Bool) {
        rules.removeAll { !isIncluded($0.midY) }
        bullets.removeAll { !isIncluded($0.baselineOrigin.y) }
        checkboxes.removeAll { !isIncluded($0.rect.midY) }
    }
}

private extension CGRect {
    nonisolated func contains(y: CGFloat) -> Bool { minY <= y && y < maxY }
}
