import Foundation

/// UTF-16 text with the lookups `MarkdownHTML` scans with, each answered in
/// constant time from a table built once, so a scan over hostile text stays
/// linear in its length.
///
/// A tag here is `<`, a name, and everything to the next `>` outside a
/// quoted attribute value, at most `maxTagLength` long and holding no other
/// `<`, quoted or not. That last rule keeps tags from overlapping, so no text
/// is ever read as part of two tags.
nonisolated final class MarkdownTextScanner {
    static let maxTagLength = 4096
    static let maxDestinationLength = 2048
    /// CommonMark's own limit on parentheses nested in a link destination.
    static let maxDestinationNesting = 32

    let units: [UInt16]
    var count: Int { units.count }

    init(_ text: String) {
        units = Array(text.utf16)
    }

    func string(_ range: Range<Int>) -> String {
        String(decoding: units[range], as: UTF16.self)
    }

    subscript(_ index: Int) -> UInt16? {
        index >= 0 && index < units.count ? units[index] : nil
    }

    // MARK: - Lookup tables

    private var nextTables: [UInt16: [Int]] = [:]
    private var previousTables: [UInt16: [Int]] = [:]
    private var nonWhitespaceTable: [Int]?
    private var tagCloseTable: [Int]?

    /// The first index at or after `index` holding `unit`, or nil.
    func next(_ unit: UInt16, from index: Int) -> Int? {
        guard index < units.count else { return nil }
        let table: [Int]
        if let built = nextTables[unit] {
            table = built
        } else {
            var built = [Int](repeating: units.count, count: units.count + 1)
            for position in stride(from: units.count - 1, through: 0, by: -1) {
                built[position] = units[position] == unit ? position : built[position + 1]
            }
            nextTables[unit] = built
            table = built
        }
        let found = table[max(index, 0)]
        return found < units.count ? found : nil
    }

    /// The last index before `index` holding `unit`, or nil.
    func previous(_ unit: UInt16, before index: Int) -> Int? {
        guard index > 0 else { return nil }
        let table: [Int]
        if let built = previousTables[unit] {
            table = built
        } else {
            // `built[i]` is the last match before `i`, or -1.
            var built = [Int](repeating: -1, count: units.count + 1)
            for position in units.indices {
                built[position + 1] = units[position] == unit ? position : built[position]
            }
            previousTables[unit] = built
            table = built
        }
        let found = table[min(index, units.count)]
        return found >= 0 ? found : nil
    }

    /// The first index at or after `index` that isn't whitespace, or `count`.
    func skipWhitespace(from index: Int) -> Int {
        guard index < units.count else { return units.count }
        if nonWhitespaceTable == nil {
            var built = [Int](repeating: units.count, count: units.count + 1)
            for position in stride(from: units.count - 1, through: 0, by: -1) {
                built[position] = Self.isWhitespace(units[position]) ? built[position + 1] : position
            }
            nonWhitespaceTable = built
        }
        return nonWhitespaceTable![max(index, 0)]
    }

    /// The first `>` at or after `index` outside a quoted attribute value,
    /// or nil. A quote opens a value only straight after `=` and any
    /// whitespace, so an apostrophe in prose or an unquoted value opens
    /// nothing, and a value whose quote never closes has no `>` after it.
    func tagClose(from index: Int) -> Int? {
        guard index < units.count else { return nil }
        if tagCloseTable == nil {
            var opensValue = [Bool](repeating: false, count: units.count)
            var lastNonWhitespace: UInt16?
            for position in units.indices {
                let unit = units[position]
                opensValue[position] = (unit == .doubleQuote || unit == .singleQuote) && lastNonWhitespace == .equals
                if !Self.isWhitespace(unit) { lastNonWhitespace = unit }
            }
            var built = [Int](repeating: units.count, count: units.count + 1)
            for position in stride(from: units.count - 1, through: 0, by: -1) {
                let unit = units[position]
                if unit == .greaterThan {
                    built[position] = position
                } else if opensValue[position] {
                    built[position] = next(unit, from: position + 1).map { built[$0 + 1] } ?? units.count
                } else {
                    built[position] = built[position + 1]
                }
            }
            tagCloseTable = built
        }
        let found = tagCloseTable![max(index, 0)]
        return found < units.count ? found : nil
    }

    // MARK: - Matching

    /// Whether `lowercased`, ASCII only, appears at `index`, ignoring case.
    func matches(_ lowercased: String, at index: Int) -> Bool {
        var position = index
        for expected in lowercased.utf16 {
            guard let unit = self[position], Self.lowercased(unit) == expected else { return false }
            position += 1
        }
        return true
    }

    /// Whether `index` is past the end or holds no word character, as a
    /// regex `\b` after a name requires.
    func endsWord(at index: Int) -> Bool {
        guard let unit = self[index] else { return true }
        return !Self.isWordCharacter(unit)
    }

    /// The end, one past `>`, of a tag whose `<` is at `start` and whose name
    /// ends at `nameEnd`, or nil when it has no `>` within the tag bounds.
    func tagEnd(start: Int, nameEnd: Int) -> Int? {
        guard let close = tagClose(from: nameEnd), close - start < Self.maxTagLength else { return nil }
        if let nested = next(.lessThan, from: start + 1), nested < close { return nil }
        return close + 1
    }

    /// The end of a tag named one of `names` at `start`: `<name …>`, or
    /// `</name …>` when `closing` allows it.
    func tag(at start: Int, named names: [String], closing: ClosingTag = .no) -> (end: Int, isClosing: Bool, name: String)? {
        guard self[start] == .lessThan else { return nil }
        var nameStart = start + 1
        var isClosing = false
        if self[nameStart] == .slash {
            guard closing != .no else { return nil }
            isClosing = true
            nameStart += 1
        } else if closing == .only {
            return nil
        }
        for name in names where matches(name, at: nameStart) && endsWord(at: nameStart + name.utf16.count) {
            guard let end = tagEnd(start: start, nameEnd: nameStart + name.utf16.count) else { return nil }
            return (end, isClosing, name)
        }
        return nil
    }

    enum ClosingTag {
        case no, allowed, only
    }

    // MARK: - Code spans

    /// Each inline code span, in order: a backtick run closed by the next run
    /// of the same length.
    func codeSpans() -> [Range<Int>] {
        var runs: [(start: Int, length: Int)] = []
        var index = 0
        while index < units.count {
            guard units[index] == .backtick else {
                index += 1
                continue
            }
            let start = index
            while index < units.count, units[index] == .backtick { index += 1 }
            runs.append((start, index - start))
        }
        guard runs.count > 1 else { return [] }
        var closer = [Int](repeating: -1, count: runs.count)
        var latest: [Int: Int] = [:]
        for run in runs.indices.reversed() {
            closer[run] = latest[runs[run].length] ?? -1
            latest[runs[run].length] = run
        }
        var spans: [Range<Int>] = []
        var run = 0
        while run < runs.count {
            let close = closer[run]
            if close < 0 {
                run += 1
                continue
            }
            spans.append(runs[run].start ..< runs[close].start + runs[close].length)
            run = close + 1
        }
        return spans
    }

    // MARK: - Link destinations

    private var destinations: [Int: (source: String, end: Int)?] = [:]

    /// A CommonMark link destination and optional title starting just after
    /// `(`, through the closing `)`: the destination with its backslash
    /// escapes and character references decoded, and the index past `)`.
    ///
    /// The destination is `<…>`, which may hold spaces, or a bare run with
    /// balanced parentheses. Remembered by position, since several images can
    /// share one destination.
    func linkTail(at start: Int) -> (source: String, end: Int)? {
        if let known = destinations[start] { return known }
        let found = scanLinkTail(at: start)
        destinations[start] = found
        return found
    }

    private func scanLinkTail(at start: Int) -> (source: String, end: Int)? {
        var index = skipWhitespace(from: start)
        guard let first = self[index] else { return nil }
        let limit = index + Self.maxDestinationLength
        let destination: Range<Int>
        if first == .lessThan {
            index += 1
            let destinationStart = index
            while true {
                guard index < limit, let unit = self[index] else { return nil }
                if unit == .greaterThan { break }
                if unit == .lessThan || unit == .newline || unit == .carriageReturn { return nil }
                index += isEscape(at: index) ? 2 : 1
            }
            destination = destinationStart ..< index
            index += 1
        } else {
            let destinationStart = index
            var depth = 0
            while let unit = self[index], !Self.isWhitespace(unit), unit >= 0x20, unit != 0x7F {
                guard index < limit else { return nil }
                if isEscape(at: index) {
                    index += 2
                    continue
                }
                if unit == .openParen {
                    depth += 1
                    guard depth <= Self.maxDestinationNesting else { return nil }
                } else if unit == .closeParen {
                    if depth == 0 { break }
                    depth -= 1
                }
                index += 1
            }
            guard depth == 0 else { return nil }
            destination = destinationStart ..< index
        }
        let source = MarkdownTextDecoder.decode(units, destination, backslashEscapes: true)
        guard !source.isEmpty else { return nil }

        let titleStart = skipWhitespace(from: index)
        if titleStart > index, let opener = self[titleStart], let closer = Self.titleCloser(opener) {
            var cursor = titleStart + 1
            while true {
                guard cursor - titleStart < Self.maxTagLength, let unit = self[cursor] else { return nil }
                if unit == closer { break }
                if opener == .openParen, unit == .openParen { return nil }
                cursor += unit == .backslash ? 2 : 1
            }
            index = cursor + 1
        }
        index = skipWhitespace(from: index)
        guard self[index] == .closeParen else { return nil }
        return (source, index + 1)
    }

    private func isEscape(at index: Int) -> Bool {
        self[index] == .backslash && self[index + 1].map(Self.isASCIIPunctuation) == true
    }

    private static func titleCloser(_ opener: UInt16) -> UInt16? {
        switch opener {
        case .doubleQuote: .doubleQuote
        case .singleQuote: .singleQuote
        case .openParen: .closeParen
        default: nil
        }
    }

    // MARK: - Character classes

    /// What a regex `\s` matches.
    static func isWhitespace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: true
        default: false
        }
    }

    static func isWordCharacter(_ unit: UInt16) -> Bool {
        isASCIILetter(unit) || (0x30...0x39).contains(unit) || unit == 0x5F
    }

    static func isASCIILetter(_ unit: UInt16) -> Bool {
        (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
    }

    static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
        (0x21...0x2F).contains(unit) || (0x3A...0x40).contains(unit) || (0x5B...0x60).contains(unit) || (0x7B...0x7E).contains(unit)
    }

    static func lowercased(_ unit: UInt16) -> UInt16 {
        (0x41...0x5A).contains(unit) ? unit + 0x20 : unit
    }
}

nonisolated extension UInt16 {
    static let tab: UInt16 = 0x09
    static let newline: UInt16 = 0x0A
    static let carriageReturn: UInt16 = 0x0D
    static let space: UInt16 = 0x20
    static let exclamation: UInt16 = 0x21
    static let doubleQuote: UInt16 = 0x22
    static let hash: UInt16 = 0x23
    static let ampersand: UInt16 = 0x26
    static let singleQuote: UInt16 = 0x27
    static let openParen: UInt16 = 0x28
    static let closeParen: UInt16 = 0x29
    static let slash: UInt16 = 0x2F
    static let semicolon: UInt16 = 0x3B
    static let lessThan: UInt16 = 0x3C
    static let equals: UInt16 = 0x3D
    static let greaterThan: UInt16 = 0x3E
    static let openBracket: UInt16 = 0x5B
    static let backslash: UInt16 = 0x5C
    static let closeBracket: UInt16 = 0x5D
    static let backtick: UInt16 = 0x60
}
