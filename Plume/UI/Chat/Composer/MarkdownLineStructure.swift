import Foundation

/// One line of composer markdown, split into the prefix the composer draws
/// over and the content after it.
///
/// Ranges are UTF-16 offsets into the whole text, matching `NSTextStorage`.
nonisolated struct MarkdownLine: Equatable {
    enum Kind: Equatable {
        case plain
        case blank
        case heading(level: Int)
        case bullet
        case ordered(number: Int)
        case task(isChecked: Bool)
        case rule
        /// An opening or closing fence line.
        case fence
        /// A line inside a fenced block.
        case code
    }

    /// The line's text, without its terminator.
    var range: NSRange
    var kind: Kind
    /// Each `>` with the space after it, outermost first.
    var quoteMarkers: [NSRange] = []
    /// The spaces and tabs after the quote markers.
    var indent: NSRange
    /// `- `, `12. `, `- [ ] `, `## `, or a rule's whole text. Nil for a line
    /// with no marker.
    var marker: NSRange?
    /// A task item's `[ ]` or `[x]`.
    var checkbox: NSRange?
    /// Nesting below the outermost list item at the same quote level.
    var depth = 0
    /// For a fence or code line indented under a list item, that item.
    var listContainer: ListContainer?

    /// The list item a fenced block is indented under.
    struct ListContainer: Equatable {
        /// The item's depth.
        var depth: Int
        /// This line's share of the opening fence's indent, which places it
        /// in the item rather than in the code.
        var indent: NSRange
        /// The opening fence's indent, in columns.
        var columns: Int
    }

    var contentStart: Int { marker.map(NSMaxRange) ?? NSMaxRange(indent) }

    /// The same line moved `delta` UTF-16 units along the text.
    func offset(by delta: Int) -> MarkdownLine {
        guard delta != 0 else { return self }
        func move(_ range: NSRange) -> NSRange { NSRange(location: range.location + delta, length: range.length) }
        var line = self
        line.range = move(range)
        line.quoteMarkers = quoteMarkers.map(move)
        line.indent = move(indent)
        line.marker = marker.map(move)
        line.checkbox = checkbox.map(move)
        line.listContainer?.indent = move(listContainer?.indent ?? indent)
        return line
    }

    var quoteLevel: Int { quoteMarkers.count }
    var prefixStart: Int { range.location }

    var isListItem: Bool {
        switch kind {
        case .bullet, .ordered, .task: true
        default: false
        }
    }

    /// Whether the marker is drawn over rather than shown: bullets, task
    /// boxes and rules. Quote markers are always hidden too.
    var hidesMarker: Bool {
        switch kind {
        case .bullet, .task, .rule: true
        default: false
        }
    }

    /// The characters the caret skips as one unit: quote markers, the
    /// indent, and a hidden marker. Shown markers and plain indents only
    /// count when a quote precedes them. Code in a list item skips its list
    /// container's indent, which the composer hides.
    var atomicPrefix: NSRange? {
        var end = hidesMarker ? contentStart : (quoteMarkers.last.map(NSMaxRange) ?? range.location)
        if let listContainer { end = max(end, NSMaxRange(listContainer.indent)) }
        guard end > range.location else { return nil }
        return NSRange(location: range.location, length: end - range.location)
    }
}

/// Splits composer text into `MarkdownLine`s.
///
/// Fences follow CommonMark: a run of three or more backticks or tildes
/// opens a block that only an equal or longer run of the same character
/// closes, and an unclosed block runs to the end of the text, the way the
/// chat's `MarkdownBlock` renders it.
nonisolated enum MarkdownLineStructure {
    private static let memo = TextMemo<[MarkdownLine]>()

    static func lines(in text: String) -> [MarkdownLine] {
        memo.value(for: text, compute: parse)
    }

    private static func parse(_ text: String) -> [MarkdownLine] {
        let ns = text as NSString
        var result: [MarkdownLine] = []
        var openFence: (character: unichar, length: Int, quoteLevel: Int, container: (depth: Int, columns: Int)?)?
        var listStack: [(quoteLevel: Int, indentColumns: Int)] = []

        for lineRange in lineRanges(in: ns) {
            var cursor = lineRange.location
            let end = NSMaxRange(lineRange)

            // Inside a fence, a `>` past the fence's own quote level is code.
            let quoteLimit = openFence?.quoteLevel ?? .max
            var quoteMarkers: [NSRange] = []
            while quoteMarkers.count < quoteLimit, let marker = quoteMarker(in: ns, at: cursor, end: end) {
                quoteMarkers.append(marker)
                cursor = NSMaxRange(marker)
            }

            let indentStart = cursor
            var indentColumns = 0
            while cursor < end, let width = whitespaceWidth(ns.character(at: cursor)) {
                indentColumns += width
                cursor += 1
            }
            var line = MarkdownLine(
                range: lineRange,
                kind: .plain,
                quoteMarkers: quoteMarkers,
                indent: NSRange(location: indentStart, length: cursor - indentStart)
            )
            let body = NSRange(location: cursor, length: end - cursor)

            // Leaving the quote a fence opened in closes the fence.
            if let fence = openFence, quoteMarkers.count < fence.quoteLevel {
                openFence = nil
            }
            if let fence = openFence {
                if let container = fence.container {
                    line.listContainer = .init(
                        depth: container.depth,
                        indent: leadingColumns(container.columns, of: line.indent, in: ns),
                        columns: container.columns
                    )
                }
                if let run = fenceRun(in: ns, body), run.character == fence.character, run.length >= fence.length,
                   run.trailingIsBlank {
                    line.kind = .fence
                    openFence = nil
                } else {
                    line.kind = .code
                }
                result.append(line)
                continue
            }

            if let run = fenceRun(in: ns, body) {
                line.kind = .fence
                // A fence indented past a list item's marker belongs to that
                // item, so the list continues after it.
                while indentColumns > 0, let top = listStack.last,
                      top.quoteLevel > line.quoteLevel || (top.quoteLevel == line.quoteLevel && top.indentColumns >= indentColumns) {
                    listStack.removeLast()
                }
                var container: (depth: Int, columns: Int)?
                if indentColumns > 0, let owner = listStack.last, owner.quoteLevel == line.quoteLevel {
                    let depth = listStack.count(where: { $0.quoteLevel == line.quoteLevel }) - 1
                    container = (depth, indentColumns)
                    line.listContainer = .init(depth: depth, indent: line.indent, columns: indentColumns)
                } else {
                    listStack.removeAll()
                }
                openFence = (run.character, run.length, quoteMarkers.count, container)
                result.append(line)
                continue
            }

            if body.length == 0 {
                line.kind = .blank
                result.append(line)
                continue
            }

            if let level = headingLevel(in: ns, body) {
                line.kind = .heading(level: level)
                let markerLength = min(level + 1, body.length)
                line.marker = NSRange(location: body.location, length: markerLength)
                listStack.removeAll()
            } else if isRule(in: ns, body) {
                line.kind = .rule
                line.marker = body
                listStack.removeAll()
            } else if let item = listItem(in: ns, body) {
                line.kind = item.kind
                line.marker = item.marker
                line.checkbox = item.checkbox
                while let top = listStack.last,
                      top.quoteLevel > line.quoteLevel || (top.quoteLevel == line.quoteLevel && top.indentColumns >= indentColumns) {
                    listStack.removeLast()
                }
                line.depth = listStack.count(where: { $0.quoteLevel == line.quoteLevel })
                listStack.append((line.quoteLevel, indentColumns))
            } else if indentColumns == 0 {
                listStack.removeAll { $0.quoteLevel >= line.quoteLevel }
            }
            result.append(line)
        }
        return result
    }

    /// The line containing `location`, or the last line when `location` is
    /// the end of the text.
    static func line(containing location: Int, in lines: [MarkdownLine]) -> MarkdownLine? {
        guard let first = lines.first, first.range.location <= location else { return nil }
        return lines[lineIndex(containing: location, in: lines)]
    }

    /// The index of the line containing `location`.
    static func lineIndex(containing location: Int, in lines: [MarkdownLine]) -> Int {
        var low = 0
        var high = lines.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lines[middle].range.location <= location { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// Whether a whitespace-trimmed line is a thematic break: three or more
    /// of one of `-`, `*`, `_`, optionally spaced out.
    static func isRule(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first } && trimmed.first == first
    }

    /// `isRule` over the text in place, which runs on every line of every
    /// parse; bridging each line out to a `String` dominated the parse.
    private static func isRule(in ns: NSString, _ body: NSRange) -> Bool {
        let first = ns.character(at: body.location)
        guard first == ascii("-") || first == ascii("*") || first == ascii("_") else { return false }
        var count = 0
        for location in body.location..<NSMaxRange(body) {
            let unit = ns.character(at: location)
            if unit == first {
                count += 1
            } else if whitespaceWidth(unit) == nil {
                return false
            }
        }
        return count >= 3
    }

    // MARK: - Lines

    /// Every line, including the empty one after a trailing newline, so the
    /// caret's line always exists.
    private static func lineRanges(in ns: NSString) -> [NSRange] {
        var ranges: [NSRange] = []
        var start = 0
        while start < ns.length {
            var lineEnd = 0
            var contentsEnd = 0
            ns.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            ranges.append(NSRange(location: start, length: contentsEnd - start))
            start = lineEnd
        }
        if ns.length == 0 || isNewline(ns.character(at: ns.length - 1)) {
            ranges.append(NSRange(location: ns.length, length: 0))
        }
        return ranges
    }

    /// The start of `indent` that spans at most `columns`.
    private static func leadingColumns(_ columns: Int, of indent: NSRange, in ns: NSString) -> NSRange {
        var total = 0
        var length = 0
        while length < indent.length, let width = whitespaceWidth(ns.character(at: indent.location + length)), total + width <= columns {
            total += width
            length += 1
        }
        return NSRange(location: indent.location, length: length)
    }

    private static func quoteMarker(in ns: NSString, at location: Int, end: Int) -> NSRange? {
        var cursor = location
        while cursor < end, cursor - location < 3, ns.character(at: cursor) == space {
            cursor += 1
        }
        guard cursor < end, ns.character(at: cursor) == ascii(">") else { return nil }
        let length = cursor + 1 < end && ns.character(at: cursor + 1) == space ? 2 : 1
        return NSRange(location: location, length: cursor - location + length)
    }

    private static func fenceRun(in ns: NSString, _ body: NSRange) -> (character: unichar, length: Int, trailingIsBlank: Bool)? {
        guard body.length >= 3 else { return nil }
        let first = ns.character(at: body.location)
        guard first == ascii("`") || first == ascii("~") else { return nil }
        var length = 0
        while length < body.length, ns.character(at: body.location + length) == first {
            length += 1
        }
        guard length >= 3 else { return nil }
        let rest = ns.substring(with: NSRange(location: body.location + length, length: body.length - length))
        return (first, length, rest.allSatisfy { $0 == " " || $0 == "\t" })
    }

    private static func headingLevel(in ns: NSString, _ body: NSRange) -> Int? {
        var level = 0
        while level < body.length, level < 7, ns.character(at: body.location + level) == ascii("#") {
            level += 1
        }
        guard (1...6).contains(level) else { return nil }
        if level == body.length { return level }
        return ns.character(at: body.location + level) == space ? level : nil
    }

    private static func listItem(in ns: NSString, _ body: NSRange) -> (kind: MarkdownLine.Kind, marker: NSRange, checkbox: NSRange?)? {
        let first = ns.character(at: body.location)
        if first == ascii("-") || first == ascii("*") || first == ascii("+") {
            guard body.length >= 2, ns.character(at: body.location + 1) == space else { return nil }
            let bullet = NSRange(location: body.location, length: 2)
            if let task = taskBox(in: ns, after: NSMaxRange(bullet), end: NSMaxRange(body)) {
                let marker = NSRange(location: body.location, length: task.markerEnd - body.location)
                return (.task(isChecked: task.isChecked), marker, task.box)
            }
            return (.bullet, bullet, nil)
        }

        var digits = 0
        while digits < body.length, digits < 9, isDigit(ns.character(at: body.location + digits)) {
            digits += 1
        }
        guard digits > 0, digits + 1 < body.length else { return nil }
        let delimiter = ns.character(at: body.location + digits)
        guard delimiter == ascii(".") || delimiter == ascii(")"),
              ns.character(at: body.location + digits + 1) == space,
              let number = Int(ns.substring(with: NSRange(location: body.location, length: digits)))
        else { return nil }
        return (.ordered(number: number), NSRange(location: body.location, length: digits + 2), nil)
    }

    private static func taskBox(in ns: NSString, after location: Int, end: Int) -> (box: NSRange, isChecked: Bool, markerEnd: Int)? {
        guard end - location >= 3,
              ns.character(at: location) == ascii("["),
              ns.character(at: location + 2) == ascii("]")
        else { return nil }
        let mark = ns.character(at: location + 1)
        let isChecked: Bool
        switch mark {
        case space: isChecked = false
        case ascii("x"), ascii("X"): isChecked = true
        default: return nil
        }
        let boxEnd = location + 3
        if boxEnd == end { return (NSRange(location: location, length: 3), isChecked, boxEnd) }
        guard ns.character(at: boxEnd) == space else { return nil }
        return (NSRange(location: location, length: 3), isChecked, boxEnd + 1)
    }

    // MARK: - Characters

    private static let space = unichar(0x20)

    private static func whitespaceWidth(_ unit: unichar) -> Int? {
        switch unit {
        case 0x20: 1
        case 0x09: 4
        default: nil
        }
    }

    private static func isNewline(_ unit: unichar) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029
    }

    private static func isDigit(_ unit: unichar) -> Bool {
        unit >= ascii("0") && unit <= ascii("9")
    }

    private static func ascii(_ scalar: Unicode.Scalar) -> unichar {
        unichar(scalar.value)
    }
}
