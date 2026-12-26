import AppKit
import Foundation

/// The composer's ⌘B, ⌘I, ⌘E and ⌘K, as pure text transforms. The text stays
/// plain markdown: each key adds or removes characters and never styles.
///
/// | Selection | Result |
/// | --- | --- |
/// | text | wrapped; text already wrapped, or including its markers, is unwrapped |
/// | caret inside or touching a span of the same style | the span's markers are removed |
/// | caret inside or at the end of a word | the word is wrapped |
/// | caret elsewhere, or at a word's leading edge | an empty pair, caret between |
/// | caret inside an empty pair | the pair is removed |
///
/// Bold, italic and link leave code and fence lines alone (nil).
nonisolated enum ComposerInlineFormatting {
    enum Style: Equatable {
        case bold, italic, code, link

        var marker: String {
            switch self {
            case .bold: "**"
            case .italic: "*"
            case .code: "`"
            case .link: ""
            }
        }

        /// The style whose chord in `bindings` is this key event.
        init?(characters: String?, flags: NSEvent.ModifierFlags, bindings: ShortcutBindings) {
            guard let style = ShortcutAction.composerFormattingActions.first(where: {
                bindings[$0]?.matches(characters: characters, flags: flags) == true
            })?.composerStyle else { return nil }
            self = style
        }
    }

    static func apply(_ style: Style, in text: String, selection: NSRange) -> ComposerMarkdownEditing.Result? {
        let ns = text as NSString
        guard NSMaxRange(selection) <= ns.length else { return nil }
        if style != .code, touchesCode(selection, in: text) { return nil }
        if style == .bold || style == .italic, selection.length == 0, caretIsInsideInlineCode(selection.location, in: ns) { return nil }
        return style == .link ? link(in: ns, selection: selection) : toggle(style.marker, in: ns, selection: selection)
    }

    // MARK: - Emphasis and code

    private static func toggle(_ marker: String, in ns: NSString, selection: NSRange) -> ComposerMarkdownEditing.Result {
        let width = (marker as NSString).length
        if selection.length == 0 {
            if let removed = unwrapEmptyPair(marker, in: ns, caret: selection.location) { return removed }
            if let span = span(marker, touching: selection.location, in: ns) {
                return unwrapped(span, caret: selection.location, in: ns)
            }
            guard let word = wordRange(containing: selection.location, in: ns) else {
                let text = ns.replacingCharacters(in: selection, with: marker + marker)
                return .init(text: text, selection: NSRange(location: selection.location + width, length: 0))
            }
            let text = wrapped(marker, around: word, in: ns)
            return .init(text: text, selection: NSRange(location: NSMaxRange(word) + 2 * width, length: 0))
        }
        if let inner = wrappedInner(marker, around: selection, in: ns) {
            let outer = NSRange(location: inner.location - width, length: inner.length + 2 * width)
            let text = ns.replacingCharacters(in: outer, with: ns.substring(with: inner))
            return .init(text: text, selection: NSRange(location: outer.location, length: inner.length))
        }
        return .init(
            text: wrapped(marker, around: selection, in: ns),
            selection: NSRange(location: selection.location + width, length: selection.length)
        )
    }

    private struct Span {
        let outer: NSRange
        let inner: NSRange
    }

    private static func unwrapped(_ span: Span, caret: Int, in ns: NSString) -> ComposerMarkdownEditing.Result {
        let text = ns.replacingCharacters(in: span.outer, with: ns.substring(with: span.inner))
        let location = min(max(caret - span.inner.location, 0), span.inner.length)
        return .init(text: text, selection: NSRange(location: span.outer.location + location, length: 0))
    }

    private static let codePattern = try! NSRegularExpression(pattern: "`[^`\\n]+`")
    private static let boldPattern = try! NSRegularExpression(pattern: "(?<!\\*)\\*\\*(?!\\*)(.+?)(?<!\\*)\\*\\*(?!\\*)")
    private static let italicPattern = try! NSRegularExpression(pattern: "(?<!\\*)\\*(?!\\*)([^*\\n]+?)(?<!\\*)\\*(?!\\*)")
    private static let linkPattern = try! NSRegularExpression(pattern: "\\[([^\\]\\n]*)\\]\\(([^)\\n]*)\\)")

    /// The caret's line with inline code spans blanked, so their contents never
    /// read as emphasis or links, and the line's start in `ns`.
    private static func maskedLine(at caret: Int, in ns: NSString) -> (line: NSString, start: Int, codeSpans: [NSRange]) {
        let range = ns.lineRange(for: NSRange(location: caret, length: 0))
        var line = ns.substring(with: range) as NSString
        if line.hasSuffix("\n") { line = line.substring(to: line.length - 1) as NSString }
        let spans = codePattern.matches(in: line as String, range: NSRange(location: 0, length: line.length)).map(\.range)
        var masked = line as String
        for span in spans {
            masked = (masked as NSString).replacingCharacters(in: span, with: String(repeating: "_", count: span.length))
        }
        return (masked as NSString, range.location, spans)
    }

    private static func caretIsInsideInlineCode(_ caret: Int, in ns: NSString) -> Bool {
        let (_, start, spans) = maskedLine(at: caret, in: ns)
        return spans.contains { $0.location + start < caret && caret < NSMaxRange($0) + start }
    }

    private static func span(_ marker: String, touching caret: Int, in ns: NSString) -> Span? {
        let (line, start, _) = maskedLine(at: caret, in: ns)
        let pattern: NSRegularExpression
        switch marker {
        case "`": pattern = codePattern
        case "**": pattern = boldPattern
        default: pattern = italicPattern
        }
        let width = (marker as NSString).length
        let source = marker == "`" ? ns.substring(with: NSRange(location: start, length: line.length)) as NSString : line
        for match in pattern.matches(in: source as String, range: NSRange(location: 0, length: source.length)) {
            let outer = NSRange(location: match.range.location + start, length: match.range.length)
            guard caret >= outer.location, caret <= NSMaxRange(outer) else { continue }
            return Span(outer: outer, inner: NSRange(location: outer.location + width, length: outer.length - 2 * width))
        }
        return nil
    }

    private static func wrapped(_ marker: String, around range: NSRange, in ns: NSString) -> String {
        ns.replacingCharacters(in: range, with: marker + ns.substring(with: range) + marker)
    }

    private static func unwrapEmptyPair(_ marker: String, in ns: NSString, caret: Int) -> ComposerMarkdownEditing.Result? {
        let width = (marker as NSString).length
        let pair = NSRange(location: caret - width, length: 2 * width)
        guard pair.location >= 0, NSMaxRange(pair) <= ns.length,
              ns.substring(with: pair) == marker + marker,
              !extendsMarkerRun(marker, around: pair, in: ns)
        else { return nil }
        return .init(text: ns.replacingCharacters(in: pair, with: ""), selection: NSRange(location: pair.location, length: 0))
    }

    /// The range between a pair of `marker`s that sit just outside `range`,
    /// or are its first and last characters.
    private static func wrappedInner(_ marker: String, around range: NSRange, in ns: NSString) -> NSRange? {
        let width = (marker as NSString).length
        func isMarker(at location: Int) -> Bool {
            location >= 0 && location + width <= ns.length
                && ns.substring(with: NSRange(location: location, length: width)) == marker
        }
        if range.length >= 2 * width, isMarker(at: range.location), isMarker(at: NSMaxRange(range) - width),
           !extendsMarkerRun(marker, around: range, in: ns) {
            return NSRange(location: range.location + width, length: range.length - 2 * width)
        }
        let outer = NSRange(location: range.location - width, length: range.length + 2 * width)
        guard isMarker(at: range.location - width), isMarker(at: NSMaxRange(range)),
              !extendsMarkerRun(marker, around: outer, in: ns)
        else { return nil }
        return range
    }

    /// Whether another `*` touches `outer`, so a single `*` pair would be
    /// half of a bold pair rather than italic.
    private static func extendsMarkerRun(_ marker: String, around outer: NSRange, in ns: NSString) -> Bool {
        guard marker == "*" else { return false }
        let star = unichar(UInt8(ascii: "*"))
        let before = outer.location > 0 ? ns.character(at: outer.location - 1) : 0
        let after = NSMaxRange(outer) < ns.length ? ns.character(at: NSMaxRange(outer)) : 0
        return before == star || after == star
    }

    // MARK: - Link

    /// A URL selection becomes the link's target with the caret in the label;
    /// anything else becomes the label with the caret in the target.
    private static func link(in ns: NSString, selection: NSRange) -> ComposerMarkdownEditing.Result {
        if selection.length == 0, let unlinked = unlink(caret: selection.location, in: ns) { return unlinked }
        let target = selection.length > 0 ? selection : (wordRange(containing: selection.location, in: ns) ?? selection)
        guard target.length > 0 else {
            return .init(
                text: ns.replacingCharacters(in: selection, with: "[]()"),
                selection: NSRange(location: selection.location + 1, length: 0)
            )
        }
        let label = ns.substring(with: target)
        if label.hasPrefix("http://") || label.hasPrefix("https://") {
            return .init(
                text: ns.replacingCharacters(in: target, with: "[](\(label))"),
                selection: NSRange(location: target.location + 1, length: 0)
            )
        }
        return .init(
            text: ns.replacingCharacters(in: target, with: "[\(label)]()"),
            selection: NSRange(location: target.location + (label as NSString).length + 3, length: 0)
        )
    }

    /// Pasting a URL over selected text links the text to it, with the caret
    /// after the link. Nil when the paste is not a lone URL, the selection
    /// spans lines or is itself a URL, or it touches code.
    ///
    /// Unless `nestsInLinks`, a selection of a link's whole label gives that
    /// link the new target, and any other selection that touches a link's
    /// text is nil. A whole image can still be linked, since a link may hold
    /// one.
    static func pasteLink(
        _ pasted: String,
        in text: String,
        selection: NSRange,
        nestsInLinks: Bool = true
    ) -> ComposerMarkdownEditing.Result? {
        let ns = text as NSString
        guard selection.length > 0, NSMaxRange(selection) <= ns.length else { return nil }
        let url = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = ns.substring(with: selection)
        guard isLinkTarget(url), !isLinkTarget(label), !label.contains(where: \.isNewline),
              !touchesCode(selection, in: text)
        else { return nil }
        if !nestsInLinks {
            let line = ns.lineRange(for: selection)
            let lineText = ns.substring(with: line)
            let selected = NSRange(location: selection.location - line.location, length: selection.length)
            let links = pasteTargets(in: lineText as NSString)
            if let link = links.first(where: { $0.label == selected && !$0.isImage }) {
                let destination = NSRange(location: link.destination.location + line.location, length: link.destination.length)
                return .init(
                    text: ns.replacingCharacters(in: destination, with: url),
                    selection: NSRange(location: line.location + NSMaxRange(link.whole) + (url as NSString).length - destination.length, length: 0)
                )
            }
            let touchesLink = links.contains { link in
                link.isImage
                    ? ComposerReferenceChip.isBeingEdited(link.whole, selection: selected)
                    : NSIntersectionRange(link.whole, selected).length > 0
            }
            let touchesBareLink = MarkdownHighlighter.bareLinkRanges(in: lineText)
                .contains { NSIntersectionRange($0.range, selected).length > 0 }
            if touchesLink || touchesBareLink { return nil }
        }
        let link = "[\(label)](\(url))"
        return .init(
            text: ns.replacingCharacters(in: selection, with: link),
            selection: NSRange(location: selection.location + (link as NSString).length, length: 0)
        )
    }

    /// Wider than what the composer styles as a link: the label may hold code
    /// or one level of brackets, the destination balanced parentheses, and a
    /// quoted title may follow it.
    private static let pasteTargetPattern = try! NSRegularExpression(
        pattern: #"(!?)\[((?:[^\[\]\\\n]|\\.|\[(?:[^\[\]\\\n]|\\.)*\])+)\]"#
            + #"\((<(?:[^<>\\\n]|\\.)*>|(?:[^()\s]|\((?:[^()\s]|\([^()\s]*\))*\))+)(?:[ \t]+(?:"[^"\n]*"|'[^'\n]*'))?\)"#
    )

    /// The links and images in `line`, outside its code spans.
    private static func pasteTargets(in line: NSString) -> [MarkdownHighlighter.LinkRange] {
        let full = NSRange(location: 0, length: line.length)
        let codeSpans = codePattern.matches(in: line as String, range: full).map(\.range)
        return pasteTargetPattern.matches(in: line as String, range: full).compactMap { match in
            let label = match.range(at: 2)
            let isCode = codeSpans.contains { code in
                NSIntersectionRange(code, match.range).length > 0 && NSUnionRange(code, label) != label
            }
            guard !isCode else { return nil }
            return .init(whole: match.range, label: label, destination: match.range(at: 3), isImage: match.range(at: 1).length > 0)
        }
    }

    private static func isLinkTarget(_ candidate: String) -> Bool {
        guard !candidate.isEmpty, !candidate.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" }),
              let url = URL(string: candidate), let scheme = url.scheme?.lowercased()
        else { return false }
        if scheme == "mailto" { return candidate.count > "mailto:".count }
        return candidate.lowercased().hasPrefix(scheme + "://") && url.host?.isEmpty == false
    }

    /// Unwrapping keeps the label and drops the target.
    private static func unlink(caret: Int, in ns: NSString) -> ComposerMarkdownEditing.Result? {
        let (line, start, _) = maskedLine(at: caret, in: ns)
        for match in linkPattern.matches(in: line as String, range: NSRange(location: 0, length: line.length)) {
            let outer = NSRange(location: match.range.location + start, length: match.range.length)
            guard caret >= outer.location, caret <= NSMaxRange(outer) else { continue }
            let label = NSRange(location: match.range(at: 1).location + start, length: match.range(at: 1).length)
            let text = ns.replacingCharacters(in: outer, with: ns.substring(with: label))
            let offset = min(max(caret - label.location, 0), label.length)
            return .init(text: text, selection: NSRange(location: outer.location + offset, length: 0))
        }
        return nil
    }

    // MARK: - Words and code

    /// The word the caret is inside or at the end of; nil at a leading edge or
    /// between non-word characters.
    static func wordRange(containing caret: Int, in ns: NSString) -> NSRange? {
        guard caret > 0, caret <= ns.length, isWordCharacter(ns.character(at: caret - 1)) else { return nil }
        var start = caret - 1
        while start > 0, isWordCharacter(ns.character(at: start - 1)) { start -= 1 }
        var end = caret
        while end < ns.length, isWordCharacter(ns.character(at: end)) { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    private static func isWordCharacter(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return true }
        return CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
    }

    private static func touchesCode(_ selection: NSRange, in text: String) -> Bool {
        MarkdownLineStructure.lines(in: text).contains { line in
            guard line.kind == .code || line.kind == .fence else { return false }
            let reach = NSRange(location: line.range.location, length: line.range.length + 1)
            return NSLocationInRange(selection.location, reach) || NSLocationInRange(NSMaxRange(selection), reach)
        }
    }
}
