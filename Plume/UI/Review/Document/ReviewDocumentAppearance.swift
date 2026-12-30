import AppKit
import SwiftUI

/// The colors and font the document draws with, resolved from the theme
/// once per change rather than per row.
struct ReviewDocumentAppearance: Equatable {
    var font: NSFont
    var background: NSColor
    var foreground: NSColor
    var subtle: NSColor
    var attention: NSColor
    var warning: NSColor
    var success: NSColor
    var danger: NSColor
    var addedTint: NSColor
    var removedTint: NSColor
    var addedEmphasis: NSColor
    var removedEmphasis: NSColor
    var hunkTint: NSColor
    var selectingTint: NSColor
    var draftedTint: NSColor
    var headerTint: NSColor
    var emptySideTint: NSColor
    var divider: NSColor
    var keyword: NSColor
    var string: NSColor
    var comment: NSColor
    var number: NSColor
    var type: NSColor

    var imageBackdrop: ImageBackdrop { ImageBackdrop(background: background, check: emptySideTint, edge: divider) }

    @MainActor
    init(palette colors: Palette, font: NSFont) {
        self.font = font
        background = colors.background.map { NSColor($0) } ?? .textBackgroundColor
        foreground = NSColor(colors.foreground)
        subtle = NSColor(colors.foreground.emphasized(.subtle, in: colors))
        attention = NSColor(colors.attention)
        warning = NSColor(colors.warning)
        success = NSColor(colors.success)
        danger = NSColor(colors.danger)
        addedTint = NSColor(colors.success.emphasized(.backgroundTint, in: colors))
        removedTint = NSColor(colors.danger.emphasized(.backgroundTint, in: colors))
        addedEmphasis = NSColor(colors.success.opacity(0.3))
        removedEmphasis = NSColor(colors.danger.opacity(0.3))
        hunkTint = NSColor(colors.attention.opacity(0.08))
        selectingTint = NSColor(colors.selection.opacity(0.28))
        draftedTint = NSColor(colors.selection.opacity(0.12))
        headerTint = NSColor(colors.surfaceTint)
        emptySideTint = NSColor(colors.foreground.opacity(0.07))
        divider = NSColor(colors.divider)
        let syntax = CodeSyntaxPalette(palette: colors)
        keyword = NSColor(syntax.keyword)
        string = NSColor(syntax.string)
        comment = NSColor(syntax.comment)
        number = NSColor(syntax.number)
        type = NSColor(syntax.type)
    }

    func color(for token: CodeSyntax.Token) -> NSColor {
        switch token {
        case .plain: foreground
        case .keyword: keyword
        case .string: string
        case .comment: comment
        case .number: number
        case .type: type
        }
    }

    func color(for kind: DiffChangeKind) -> NSColor {
        switch kind {
        case .added: success
        case .modified: warning
        case .deleted: danger
        case .renamed: attention
        }
    }

    func tint(for highlight: ReviewLineHighlight) -> NSColor {
        switch highlight {
        case .selecting: selectingTint
        case .drafted: draftedTint
        }
    }

    func tint(for kind: FileDiff.LineKind) -> NSColor? {
        switch kind {
        case .context: nil
        case .added: addedTint
        case .removed: removedTint
        }
    }

    func emphasisTint(for kind: FileDiff.LineKind) -> NSColor {
        kind == .removed ? removedEmphasis : addedEmphasis
    }
}

/// Sizes that follow from the font, plus the fixed gutter.
struct ReviewDocumentMetrics: Equatable {
    static let numberWidth: CGFloat = 44
    static let markerWidth: CGFloat = 16
    static let gutterWidth = (numberWidth + 4) * 2 + markerWidth
    static let splitGutterWidth = numberWidth + 4 + markerWidth
    static let textInset: CGFloat = Spacing.xs
    static let headerHeight: CGFloat = 34
    static let messageHeight: CGFloat = 44
    static let defaultCommentHeight: CGFloat = 90

    let lineHeight: CGFloat
    let characterWidth: CGFloat
    let ascent: CGFloat

    init(font: NSFont) {
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let leading = CTFontGetLeading(font)
        self.ascent = ascent
        lineHeight = ceil(ascent + descent + leading) + 2
        characterWidth = max(("0" as NSString).size(withAttributes: [.font: font]).width, 1)
    }

    /// The baseline of a single line drawn at the top of a row.
    var baseline: CGFloat { 1 + ascent }

    func codeWidth(columns: Int) -> CGFloat {
        Self.gutterWidth + Self.textInset + CGFloat(columns) * characterWidth + 24
    }
}

/// Builds the attributed text a row draws, with the syntax colors applied.
@MainActor
enum ReviewDocumentText {
    /// Wrapped text passes `breaks`, and draws its token breaks.
    static func attributed(
        _ text: String,
        spans: [CodeSyntax.Span],
        appearance: ReviewDocumentAppearance,
        metrics: ReviewDocumentMetrics,
        color: NSColor? = nil,
        breaks: ReviewTokenBreaks? = nil
    ) -> NSAttributedString {
        let string = NSMutableAttributedString(string: breaks?.text ?? text, attributes: [
            .font: appearance.font,
            .foregroundColor: color ?? appearance.foreground,
            .paragraphStyle: paragraphStyle(metrics),
        ])
        let length = (text as NSString).length
        for span in spans where span.range.upperBound <= length {
            let range = breaks?.range(span.range) ?? span.range
            string.addAttribute(
                .foregroundColor,
                value: appearance.color(for: span.token),
                range: NSRange(location: range.lowerBound, length: range.count)
            )
        }
        return string
    }

    /// `line` cut to `width` with an ellipsis, or `line` itself when it fits.
    static func fitted(_ line: CTLine, width: CGFloat, truncation: CTLineTruncationType, appearance: ReviewDocumentAppearance) -> CTLine {
        guard CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) > width else { return line }
        let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
            .font: appearance.font, .foregroundColor: appearance.subtle,
        ]))
        return CTLineCreateTruncatedLine(line, Double(max(width, 1)), truncation, token) ?? line
    }

    static func paragraphStyle(_ metrics: ReviewDocumentMetrics) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.defaultTabInterval = metrics.characterWidth * CGFloat(ReviewDocument.tabWidth)
        style.tabStops = []
        style.lineBreakMode = .byWordWrapping
        return style
    }

    /// Draws one line with its baseline at `baseline`, in a flipped view.
    static func draw(_ line: CTLine, at point: CGPoint, baseline: CGFloat, in context: CGContext) {
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: point.x, y: point.y + baseline)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// Draws wrapped text into `rect`, in a flipped view, with `emphasis`'s
    /// UTF-16 range filled behind it.
    static func draw(
        _ frameSetter: CTFramesetter,
        in rect: CGRect,
        context: CGContext,
        emphasis: (range: Range<Int>, color: NSColor)? = nil
    ) {
        context.saveGState()
        context.translateBy(x: 0, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        let path = CGPath(rect: CGRect(x: rect.minX, y: 0, width: rect.width, height: rect.height), transform: nil)
        let frame = CTFramesetterCreateFrame(frameSetter, CFRange(location: 0, length: 0), path, nil)
        if let emphasis, !emphasis.range.isEmpty {
            fill(emphasis.range, color: emphasis.color, in: frame, x: rect.minX, context: context)
        }
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    private static func fill(_ range: Range<Int>, color: NSColor, in frame: CTFrame, x: CGFloat, context: CGContext) {
        guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        context.setFillColor(color.cgColor)
        for (line, origin) in zip(lines, origins) {
            let lineRange = CTLineGetStringRange(line)
            let start = max(range.lowerBound, lineRange.location)
            let end = min(range.upperBound, lineRange.location + lineRange.length)
            guard start < end else { continue }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let left = CTLineGetOffsetForStringIndex(line, start, nil)
            let right = CTLineGetOffsetForStringIndex(line, end, nil)
            context.fill(CGRect(x: x + origin.x + left, y: origin.y - descent, width: right - left, height: ascent + descent))
        }
    }
}

/// Wrapped heights, measured off the main actor.
nonisolated enum ReviewWrapMeasure {
    static func heights(
        of texts: [String],
        fontName: String,
        fontSize: CGFloat,
        tabInterval: CGFloat,
        width: CGFloat,
        lineHeight: CGFloat
    ) -> [String: CGFloat] {
        let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
        let style = NSMutableParagraphStyle()
        style.defaultTabInterval = tabInterval
        style.tabStops = []
        style.lineBreakMode = .byWordWrapping
        var heights: [String: CGFloat] = [:]
        for text in texts where heights[text] == nil {
            let string = NSAttributedString(string: ReviewTokenBreaks(text).text, attributes: [.font: font, .paragraphStyle: style])
            let setter = CTFramesetterCreateWithAttributedString(string)
            let size = CTFramesetterSuggestFrameSizeWithConstraints(
                setter, CFRange(location: 0, length: 0), nil,
                CGSize(width: max(width, 1), height: .greatestFiniteMagnitude), nil
            )
            heights[text] = max(lineHeight, ceil(size.height) + 2)
        }
        return heights
    }
}

/// Wrapped code breaks at spaces, and also after punctuation inside a long
/// token, so `greet(name).uppercased()` wraps at `(` or `.` rather than
/// mid-word. Each break is a zero-width space in the drawn text only, and
/// `range(_:)` maps the line's own UTF-16 offsets into that text.
nonisolated struct ReviewTokenBreaks: Equatable {
    let text: String
    /// Offsets in the original text that a break sits before, ascending.
    private let positions: [Int]

    private static let breaksAfter = Set(".,;:([{".utf16)
    private static let whitespace = Set(" \t".utf16)
    private static let zeroWidthSpace: UInt16 = 0x200B

    init(_ original: String) {
        let units = Array(original.utf16)
        var output: [UInt16] = []
        var positions: [Int] = []
        for (index, unit) in units.enumerated() {
            output.append(unit)
            let next = index + 1
            if Self.breaksAfter.contains(unit), next < units.count, !Self.whitespace.contains(units[next]) {
                output.append(Self.zeroWidthSpace)
                positions.append(next)
            }
        }
        self.positions = positions
        text = positions.isEmpty ? original : String(decoding: output, as: UTF16.self)
    }

    func offset(_ original: Int) -> Int {
        original + positions.prefix { $0 <= original }.count
    }

    func range(_ original: Range<Int>) -> Range<Int> {
        offset(original.lowerBound)..<offset(original.upperBound)
    }
}
