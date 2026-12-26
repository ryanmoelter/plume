import Foundation

/// Reduces terminal output to text, SGR styling and web or file hyperlinks,
/// so replaying it changes nothing live: no title, working directory,
/// clipboard, palette or mode, and no query the terminal would answer into
/// the shell's input.
///
/// It fails closed: anything that does not parse as a whole, allowed token
/// is dropped, including a sequence cut off at the end of the input.
nonisolated enum TerminalHistorySanitizer {
    static let reset = "\u{1B}[0m"
    static let hyperlinkClose = "\u{1B}]8;;\u{1B}\\"

    enum Token: Equatable {
        case text(Substring)
        /// A complete 7-bit `CSI … m`.
        case sgr(String)
        /// A complete OSC 8, opening a link or closing one.
        case hyperlink(String)

        var string: String {
            switch self {
            case .text(let text): String(text)
            case .sgr(let sequence), .hyperlink(let sequence): sequence
            }
        }
    }

    static func sanitize(_ input: String) -> String {
        tokens(in: input).map(\.string).joined()
    }

    /// Starts and ends on default style, and closes any link left open.
    static func bracket(_ text: String) -> String {
        reset + text + reset + (text.contains("\u{1B}]8;") ? hyperlinkClose : "")
    }

    /// The newest `maxBytes` of `text`, cut only between tokens or between
    /// characters of a text run.
    static func tail(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var kept: [Substring] = []
        var budget = maxBytes
        for token in tokens(in: text).reversed() {
            let string = token.string
            let size = string.utf8.count
            if size <= budget {
                kept.append(Substring(string))
                budget -= size
                continue
            }
            if case .text(let run) = token {
                var start = run.endIndex
                while start > run.startIndex {
                    let previous = run.index(before: start)
                    let size = run[previous..<start].utf8.count
                    guard size <= budget else { break }
                    budget -= size
                    start = previous
                }
                kept.append(run[start...])
            }
            break
        }
        return kept.reversed().joined()
    }

    static func tokens(in input: String) -> [Token] {
        var parser = Parser(input: input)
        return parser.run()
    }

    private struct Parser {
        let input: String
        let scalars: String.UnicodeScalarView
        var tokens: [Token] = []
        var textStart: String.Index?

        init(input: String) {
            self.input = input
            scalars = input.unicodeScalars
        }

        mutating func run() -> [Token] {
            var index = scalars.startIndex
            while index < scalars.endIndex {
                let value = scalars[index].value
                let next = scalars.index(after: index)
                switch value {
                case 0x09, 0x0A:
                    if textStart == nil { textStart = index }
                    index = next
                case 0x1B:
                    flushText(upTo: index)
                    index = escape(after: next)
                case 0x9B:
                    flushText(upTo: index)
                    index = controlSequence(from: next)
                case 0x9D:
                    flushText(upTo: index)
                    index = operatingSystemCommand(from: next)
                case 0x90, 0x98, 0x9E, 0x9F:
                    flushText(upTo: index)
                    index = stringSequence(from: next).next
                case 0x00..<0x20, 0x7F, 0x80...0x9F:
                    flushText(upTo: index)
                    index = next
                default:
                    if textStart == nil { textStart = index }
                    index = next
                }
            }
            flushText(upTo: scalars.endIndex)
            return tokens
        }

        private mutating func flushText(upTo end: String.Index) {
            if let start = textStart, start < end {
                tokens.append(.text(input[start..<end]))
            }
            textStart = nil
        }

        /// `index` is just past the ESC.
        private mutating func escape(after index: String.Index) -> String.Index {
            guard index < scalars.endIndex else { return index }
            let next = scalars.index(after: index)
            switch scalars[index] {
            case "[": return controlSequence(from: next)
            case "]": return operatingSystemCommand(from: next)
            case "P", "X", "^", "_": return stringSequence(from: next).next
            default:
                // An intermediate, such as the `(` that designates a
                // character set, is followed by one final byte.
                var index = index
                while index < scalars.endIndex, (0x20...0x2F).contains(scalars[index].value) {
                    index = scalars.index(after: index)
                }
                return index < scalars.endIndex ? scalars.index(after: index) : index
            }
        }

        private mutating func controlSequence(from start: String.Index) -> String.Index {
            var index = start
            var parameters = ""
            var hasIntermediates = false
            while index < scalars.endIndex {
                let scalar = scalars[index]
                switch scalar.value {
                case 0x30...0x3F where !hasIntermediates:
                    parameters.unicodeScalars.append(scalar)
                case 0x20...0x2F:
                    hasIntermediates = true
                case 0x40...0x7E:
                    if scalar == "m", !hasIntermediates, parameters.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ";" || $0 == ":") }) {
                        tokens.append(.sgr("\u{1B}[\(parameters)m"))
                    }
                    return scalars.index(after: index)
                default:
                    // Malformed: drop what was read and resume at this scalar.
                    return index
                }
                index = scalars.index(after: index)
            }
            return index
        }

        private mutating func operatingSystemCommand(from start: String.Index) -> String.Index {
            let (body, next) = stringSequence(from: start)
            if let body, let link = Self.hyperlink(body) {
                tokens.append(.hyperlink(link))
            }
            return next
        }

        /// The body of a string sequence and the index after its terminator.
        /// The body is nil when the sequence never terminates, or an ESC that
        /// is not ST interrupts it; the interrupting ESC is left unread.
        private func stringSequence(from start: String.Index) -> (body: String?, next: String.Index) {
            var index = start
            var body = ""
            while index < scalars.endIndex {
                let scalar = scalars[index]
                switch scalar.value {
                case 0x07, 0x9C:
                    return (body, scalars.index(after: index))
                case 0x1B:
                    let next = scalars.index(after: index)
                    if next < scalars.endIndex, scalars[next] == "\\" {
                        return (body, scalars.index(after: next))
                    }
                    return (nil, index)
                default:
                    body.unicodeScalars.append(scalar)
                }
                index = scalars.index(after: index)
            }
            return (nil, index)
        }

        private static let linkSchemes: Set<String> = ["http", "https", "file"]

        private static func hyperlink(_ body: String) -> String? {
            guard body.hasPrefix("8;") else { return nil }
            let rest = body.dropFirst(2)
            guard let separator = rest.firstIndex(of: ";") else { return nil }
            let parameters = rest[..<separator]
            let uri = rest[rest.index(after: separator)...]
            let isPrintable = { (text: Substring) in
                text.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F && !(0x80...0x9F).contains($0.value) }
            }
            guard parameters.isEmpty || isPrintable(parameters) else { return nil }
            if !uri.isEmpty {
                guard isPrintable(uri), let colon = uri.firstIndex(of: ":"),
                      linkSchemes.contains(uri[..<colon].lowercased())
                else { return nil }
            }
            return "\u{1B}]8;\(parameters);\(uri)\u{1B}\\"
        }
    }
}

/// Turns a screen read into the text a checkpoint stores.
nonisolated enum TerminalHistoryTrimmer {
    static let maxLines = 2000
    static let maxBytes = 256 * 1024

    /// `login`'s format, such as `Last login: Tue Dec  2 09:37:18 on ttys001`.
    private static var loginLine: Regex<Substring> {
        /Last login: [A-Z][a-z]{2} [A-Z][a-z]{2} [ 0-9][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} (?:on|from) \S+/
    }

    /// Nil when nothing visible is left. Otherwise bracketed and ending in a
    /// newline, without the line an earlier restore printed as `marker` or the
    /// lines `login` printed at the top, one per relaunch.
    static func prepare(
        _ screen: String,
        droppingMarker marker: String? = nil,
        maxLines: Int = maxLines,
        maxBytes: Int = maxBytes
    ) -> String? {
        let sanitized = TerminalHistorySanitizer.sanitize(String(newestLines(of: screen, count: maxLines)))
        var lines = sanitized.split(separator: "\n", omittingEmptySubsequences: false).map(trimmingTrailingSpaces)
        if let marker { lines.removeAll { $0 == marker } }
        lines = Array(lines.drop { $0.wholeMatch(of: loginLine) != nil })
        while let last = lines.last, !hasVisibleText(last) { lines.removeLast() }
        lines = Array(lines.suffix(maxLines))

        var size = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        while lines.count > 1, size > maxBytes {
            size -= lines.removeFirst().utf8.count + 1
        }
        var text = lines.joined(separator: "\n")
        if text.utf8.count > maxBytes {
            text = TerminalHistorySanitizer.tail(text, maxBytes: maxBytes)
        }
        guard hasVisibleText(Substring(text)) else { return nil }
        return TerminalHistorySanitizer.bracket(text) + "\n"
    }

    /// Bounds the sanitizer's work to roughly what can be kept. Trailing blank
    /// rows are skipped first, since a mostly empty screen ends in many.
    private static func newestLines(of screen: String, count: Int) -> Substring {
        var end = screen.endIndex
        while end > screen.startIndex {
            let previous = screen.index(before: end)
            guard screen[previous].isWhitespace else { break }
            end = previous
        }
        var start = end
        var newlines = 0
        while start > screen.startIndex {
            let previous = screen.index(before: start)
            if screen[previous].isNewline {
                newlines += 1
                if newlines == count { break }
            }
            start = previous
        }
        return screen[start..<end]
    }

    private static func trimmingTrailingSpaces(_ line: Substring) -> Substring {
        var end = line.endIndex
        while end > line.startIndex, line[line.index(before: end)] == " " {
            end = line.index(before: end)
        }
        return line[..<end]
    }

    private static func hasVisibleText(_ line: Substring) -> Bool {
        TerminalHistorySanitizer.tokens(in: String(line)).contains { token in
            if case .text(let run) = token { return run.contains { !$0.isWhitespace } }
            return false
        }
    }
}
