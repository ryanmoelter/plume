import Foundation

/// An image or video a markdown document references: an `<img>` or
/// `<video>` tag, a `![alt](url)`, or a bare attachment URL on a line of its
/// own, which is how GitHub embeds an uploaded video.
nonisolated struct MarkdownMedia: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case image
        case video
        /// A bare GitHub attachment URL, which names images and videos alike.
        /// The response's content type decides.
        case unknown
    }

    /// The URL or path as written.
    var source: String
    var alt: String = ""
    /// Points, from the tag's attributes. A percentage is ignored.
    var width: CGFloat?
    var height: CGFloat?
    var kind: Kind
    /// Where a linked image points, from `[![alt](src)](link)` or an `<a>`
    /// around an `<img>`. Clicking the image follows it.
    var link: String?

    /// How a driver tells one media view from another: the alt text, or the
    /// URL's last path component when there is none.
    var label: String {
        if !alt.isEmpty { return alt }
        let trimmed = source.split(separator: "?").first.map(String.init) ?? source
        return trimmed.split(separator: "/").last.map(String.init) ?? source
    }

    /// The tallest an image without its own size draws, so a phone
    /// screenshot doesn't take over the column.
    static let defaultMaxHeight: CGFloat = 360
    /// Before anything has loaded and with no size attributes to go on.
    static let placeholderSize = CGSize(width: 320, height: 180)

    /// The size to draw at, before the column caps its width.
    ///
    /// Size attributes win, as they do on GitHub. One attribute alone takes
    /// the other from the loaded media's aspect ratio. With neither, the
    /// media draws at its natural size, capped at `defaultMaxHeight`.
    func displaySize(natural: CGSize?, maxHeight: CGFloat = defaultMaxHeight) -> CGSize {
        let aspect = natural.flatMap { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : nil }
        switch (width, height) {
        case let (width?, height?):
            return CGSize(width: width, height: height)
        case let (width?, nil):
            return CGSize(width: width, height: aspect.map { width / $0 } ?? width * 0.75)
        case let (nil, height?):
            return CGSize(width: aspect.map { height * $0 } ?? height * 4 / 3, height: height)
        case (nil, nil):
            guard let natural, let aspect else { return Self.placeholderSize }
            guard natural.height > maxHeight else { return natural }
            return CGSize(width: maxHeight * aspect, height: maxHeight)
        }
    }

    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm"]
    /// AVFoundation plays none of these, so they never load inline.
    static let unplayableVideoExtensions: Set<String> = ["webm"]

    var hasVideoExtension: Bool {
        Self.hasVideoExtension(source)
    }

    static func hasVideoExtension(_ source: String) -> Bool {
        let path = source.split(separator: "?").first.map(String.init) ?? source
        return videoExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// A path the server can't resolve anywhere other than where it reads:
    /// no `.` or `..` segment, and no encoded slash, dot or backslash that a
    /// server might decode into one.
    static func hasPlainPath(_ url: URL) -> Bool {
        guard let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath else { return false }
        let lowered = encoded.lowercased()
        if lowered.contains("%2f") || lowered.contains("%2e") || lowered.contains("%5c") || encoded.contains("\\") { return false }
        if encoded.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }) {
            return false
        }
        return url.standardized.path == url.path
    }

    static func fileExtension(of source: String) -> String {
        let path = source.split(separator: "?").first.map(String.init) ?? source
        return (path as NSString).pathExtension.lowercased()
    }

    /// Whether `url` is an image or video GitHub stores for an issue or pull
    /// request: `/user-attachments/assets/…`, or the legacy
    /// `/<owner>/<repo>/assets/…`. `/user-attachments/files/…` is a file
    /// download, not media.
    static func isGitHubAttachment(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com",
              url.port == nil || url.port == 443,
              url.user == nil, url.password == nil,
              hasPlainPath(url)
        else { return false }
        let components = url.path.split(separator: "/", omittingEmptySubsequences: false)
        // A leading slash makes the first component empty.
        if components.count >= 4, components[1] == "user-attachments" {
            return components[2] == "assets" && !components[3].isEmpty
        }
        return components.count >= 5 && components[3] == "assets" && !components[1].isEmpty && !components[2].isEmpty
    }
}

/// The little HTML GitHub's markdown carries in practice: media tags, the
/// filler around them, and `<details>`. Not a general HTML parser.
///
/// Every scan here runs on the main actor as the chat parses, so each is
/// written by hand over `MarkdownTextScanner` to stay linear in its input:
/// a backtracking regex over hostile text can take seconds.
nonisolated enum MarkdownHTML {
    enum Segment: Equatable {
        case text(String)
        /// `source` is the run's text as written, from its first media to
        /// its last.
        case media([MarkdownMedia], source: String)
    }

    /// Longer text, in UTF-16 units, is never scanned for media or details
    /// tags and renders as plain text.
    static let maxScannedLength = 32 * 1024

    /// A paragraph cut into prose and runs of media, in source order, or nil
    /// when it references no media.
    ///
    /// Media separated only by whitespace, `<br>` or wrapper tags form one
    /// run, so a row of screenshots stays one row.
    static func segments(ofParagraph text: String) -> [Segment]? {
        guard mightHoldMedia(text), text.utf16.count <= maxScannedLength else { return nil }
        let matches = mediaMatches(in: text)
        guard !matches.isEmpty else { return nil }
        let ns = text as NSString
        var segments: [Segment] = []
        var run: [MarkdownMedia] = []
        var runStart = 0
        var cursor = 0

        func flushRun() {
            if !run.isEmpty {
                let source = ns.substring(with: NSRange(location: runStart, length: cursor - runStart))
                segments.append(.media(run, source: source))
            }
            run = []
        }

        for (position, match) in matches.enumerated() {
            let gap = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let prose = proseText(gap, follows: position > 0, precedesMedia: true)
            if !prose.isEmpty {
                flushRun()
                segments.append(.text(prose))
            }
            if run.isEmpty { runStart = match.range.location }
            run.append(match.media)
            cursor = NSMaxRange(match.range)
        }
        let tail = proseText(ns.substring(from: cursor), follows: true, precedesMedia: false)
        flushRun()
        if !tail.isEmpty { segments.append(.text(tail)) }
        return segments
    }

    /// The media in a table cell that holds nothing else, or nil.
    ///
    /// Memoized, because the chat's reveal asks it of every table cell in
    /// the transcript on every rebuild.
    static func mediaOnly(_ text: String) -> [MarkdownMedia]? {
        guard mightHoldMedia(text) else { return nil }
        if let cached = mediaOnlyCache.object(forKey: text as NSString) { return cached.items }
        var items: [MarkdownMedia]?
        if let segments = segments(ofParagraph: text), segments.count == 1, case let .media(found, _) = segments[0] {
            items = found
        }
        mediaOnlyCache.setObject(MediaOnly(items: items), forKey: text as NSString)
        return items
    }

    private final class MediaOnly: Sendable {
        let items: [MarkdownMedia]?
        init(items: [MarkdownMedia]?) { self.items = items }
    }

    /// NSCache is thread-safe.
    nonisolated(unsafe) private static let mediaOnlyCache: NSCache<NSString, MediaOnly> = {
        let cache = NSCache<NSString, MediaOnly>()
        cache.countLimit = 2048
        return cache
    }()

    /// Cheap enough to run on every table cell before a scan does.
    private static func mightHoldMedia(_ text: String) -> Bool {
        text.contains("<") || text.contains("![") || text.contains("://")
    }

    // MARK: - Details

    /// The opening `<details>` tag at the start of `trimmed`: whether it
    /// carries `open`, and the text after it.
    static func detailsOpening(_ trimmed: String) -> (isOpen: Bool, rest: String)? {
        guard trimmed.utf16.first == .lessThan else { return nil }
        let scan = MarkdownTextScanner(trimmed)
        guard scan.matches("<details", at: 0), let end = openingTagEnd(in: scan, at: 0, nameEnd: 8) else { return nil }
        let attributes = scan.string(8 ..< end - 1)
        let isOpen = attributes.range(of: #"(^|\s)open(\s|=|$)"#, options: [.regularExpression, .caseInsensitive]) != nil
        return (isOpen, scan.string(end ..< scan.count))
    }

    /// A line holding only a closing tag no block owns, which GitHub hides.
    static func isStrayClosingTag(_ trimmed: String) -> Bool {
        trimmed.range(of: #"^</(details|summary)>$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Each `<details>` and `</details>` tag in `line`, in order, less any
    /// inside inline code.
    static func detailsTags(in line: String) -> [(range: NSRange, isOpening: Bool)] {
        guard line.utf16.count <= maxScannedLength, line.utf16.contains(.lessThan) else { return [] }
        let scan = MarkdownTextScanner(line)
        let code = CodeSpans(scan.codeSpans())
        var tags: [(range: NSRange, isOpening: Bool)] = []
        var index = scan.next(.lessThan, from: 0)
        while let start = index {
            let isClosing = scan[start + 1] == .slash
            let nameStart = start + (isClosing ? 2 : 1)
            guard scan.matches("details", at: nameStart),
                  let end = openingTagEnd(in: scan, at: start, nameEnd: nameStart + 7)
            else {
                index = scan.next(.lessThan, from: start + 1)
                continue
            }
            if !code.touches(start ..< end) {
                tags.append((NSRange(location: start, length: end - start), !isClosing))
            }
            index = scan.next(.lessThan, from: end)
        }
        return tags
    }

    /// The text after a `<summary>` tag opening `text`, or nil when `text`
    /// doesn't open with one.
    static func summaryOpening(_ text: String) -> String? {
        guard text.contains("<") else { return nil }
        let scan = MarkdownTextScanner(text)
        let start = scan.skipWhitespace(from: 0)
        guard scan.matches("<summary", at: start),
              let end = openingTagEnd(in: scan, at: start, nameEnd: start + 8)
        else { return nil }
        return scan.string(end ..< scan.count)
    }

    /// The first `</summary>` tag in `line`.
    static func summaryClose(in line: String) -> NSRange? {
        guard line.utf16.count <= maxScannedLength, line.contains("<") else { return nil }
        let scan = MarkdownTextScanner(line)
        var index = scan.next(.lessThan, from: 0)
        while let start = index {
            if scan.matches("</summary", at: start) {
                let close = scan.skipWhitespace(from: start + 9)
                if scan[close] == .greaterThan { return NSRange(location: start, length: close + 1 - start) }
            }
            index = scan.next(.lessThan, from: start + 1)
        }
        return nil
    }

    /// A summary's label: its tags stripped, entities decoded, and its lines
    /// joined. Inline markdown stays. Empty for a summary too long to scan.
    static func summaryLabel(_ html: String) -> String {
        guard html.utf16.count <= maxScannedLength else { return "" }
        let scan = MarkdownTextScanner(html)
        var stripped: [UInt16] = []
        stripped.reserveCapacity(scan.count)
        var index = 0
        while index < scan.count {
            if scan.units[index] == .lessThan, scan[index + 1] != .greaterThan,
               let end = scan.tagEnd(start: index, nameEnd: index + 1) {
                stripped.append(.space)
                index = end
            } else {
                stripped.append(scan.units[index])
                index += 1
            }
        }
        return decodeEntities(String(decoding: stripped, as: UTF16.self))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// The end of `<name>` or `<name …>`, whose name ends at `nameEnd`.
    /// Unlike `MarkdownTextScanner.tagEnd`, the attributes may hold `<`, as
    /// a `<details>` or `<summary>` tag's always could.
    private static func openingTagEnd(in scan: MarkdownTextScanner, at start: Int, nameEnd: Int) -> Int? {
        guard let unit = scan[nameEnd] else { return nil }
        if unit == .greaterThan { return nameEnd + 1 }
        guard MarkdownTextScanner.isWhitespace(unit),
              let close = scan.next(.greaterThan, from: nameEnd),
              close - start < MarkdownTextScanner.maxTagLength
        else { return nil }
        return close + 1
    }

    // MARK: - Media matching

    nonisolated private struct Match {
        let range: NSRange
        let media: MarkdownMedia
    }

    private typealias Candidate = (end: Int, media: MarkdownMedia)

    /// Code spans in order, asked about ranges that only move forward.
    nonisolated private struct CodeSpans {
        let spans: [Range<Int>]
        private var cursor = 0

        init(_ spans: [Range<Int>]) {
            self.spans = spans
        }

        /// The span holding `index`, or else where the next one starts.
        mutating func locate(_ index: Int) -> (inside: Range<Int>?, nextStart: Int) {
            while cursor < spans.count, spans[cursor].upperBound <= index { cursor += 1 }
            guard cursor < spans.count else { return (nil, .max) }
            let span = spans[cursor]
            return span.contains(index) ? (span, span.lowerBound) : (nil, span.lowerBound)
        }

        /// For ranges in any order; a binary search.
        func touches(_ range: Range<Int>) -> Bool {
            var low = 0, high = spans.count
            while low < high {
                let middle = (low + high) / 2
                if spans[middle].upperBound <= range.lowerBound { low = middle + 1 } else { high = middle }
            }
            return low < spans.count && spans[low].lowerBound < range.upperBound
        }
    }

    /// Left to right, taking at each position the longest media that starts
    /// there and touches no code span, then jumping past it. A linked image
    /// beats the image inside it, and no text is read as two media.
    private static func mediaMatches(in text: String) -> [Match] {
        let scan = MediaScan(MarkdownTextScanner(text))
        var code = CodeSpans(scan.text.codeSpans())
        var accepted: [Match] = []
        var index = 0
        while index < scan.text.count {
            let (inside, nextCode) = code.locate(index)
            if let inside {
                index = inside.upperBound
                continue
            }
            if let best = scan.candidates(at: index, limit: nextCode).max(by: { $0.end < $1.end }) {
                accepted.append(Match(range: NSRange(location: index, length: best.end - index), media: best.media))
                index = best.end
            } else {
                index += 1
            }
        }
        return accepted
    }

    nonisolated private final class MediaScan {
        let text: MarkdownTextScanner
        private lazy var bareURLs: [Int: Int] = bareURLLines()
        private lazy var videoClosers: [Int] = positions { self.text.matches("</video>", at: $0) }
        private lazy var sourceTags: [Int] = positions { self.text.matches("<source", at: $0) && self.text.endsWord(at: $0 + 7) }

        init(_ text: MarkdownTextScanner) {
            self.text = text
        }

        /// Every media that starts at `index` and ends by `limit`.
        func candidates(at index: Int, limit: Int) -> [Candidate] {
            var found: [Candidate] = []
            switch text.units[index] {
            case .exclamation where !isEscaped(index):
                found.append(contentsOf: [markdownImage(at: index, limit: limit)].compactMap { $0 })
            case .openBracket where !isEscaped(index):
                found.append(contentsOf: [linkedImage(at: index, limit: limit), bracketedImgTag(at: index, limit: limit)].compactMap { $0 })
            case .lessThan where !isEscaped(index):
                found.append(contentsOf: [linkedImgTag(at: index), imgTag(at: index), video(at: index)].compactMap { $0 })
            default:
                break
            }
            if let end = bareURLs[index], let kind = MarkdownHTML.bareURLKind(text.string(index ..< end)) {
                found.append((end, MarkdownMedia(source: text.string(index ..< end), kind: kind)))
            }
            return found.filter { $0.end <= limit }
        }

        /// Whether an odd run of backslashes ends just before `index`. Asked
        /// only at an opener, which no run reaches past, so it stays linear.
        private func isEscaped(_ index: Int) -> Bool {
            var position = index - 1
            while text[position] == .backslash { position -= 1 }
            return (index - 1 - position) % 2 == 1
        }

        /// `![alt](destination "title")`.
        private func markdownImage(at index: Int, limit: Int) -> Candidate? {
            guard text[index] == .exclamation, text[index + 1] == .openBracket,
                  let altEnd = text.next(.closeBracket, from: index + 2),
                  altEnd - index < MarkdownTextScanner.maxTagLength,
                  text[altEnd + 1] == .openParen,
                  let tail = text.linkTail(at: altEnd + 2), tail.end <= limit
            else { return nil }
            return (tail.end, MarkdownMedia(
                source: tail.source,
                alt: text.string(index + 2 ..< altEnd),
                kind: MarkdownMedia.hasVideoExtension(tail.source) ? .video : .image
            ))
        }

        /// `[![alt](src)](link)`.
        private func linkedImage(at index: Int, limit: Int) -> Candidate? {
            guard let image = markdownImage(at: text.skipWhitespace(from: index + 1), limit: limit) else { return nil }
            return linked(image, limit: limit)
        }

        /// `[<img …>](link)`.
        private func bracketedImgTag(at index: Int, limit: Int) -> Candidate? {
            guard let image = imgTag(at: text.skipWhitespace(from: index + 1)), image.end <= limit else { return nil }
            return linked(image, limit: limit)
        }

        /// `image` followed by `](link)`.
        private func linked(_ image: Candidate, limit: Int) -> Candidate? {
            let close = text.skipWhitespace(from: image.end)
            guard text[close] == .closeBracket, text[close + 1] == .openParen,
                  let link = text.linkTail(at: close + 2), link.end <= limit
            else { return nil }
            var media = image.media
            media.link = link.source
            return (link.end, media)
        }

        /// `<a …><img …></a>`.
        private func linkedImgTag(at index: Int) -> Candidate? {
            guard let anchor = text.tag(at: index, named: ["a"]),
                  let image = imgTag(at: text.skipWhitespace(from: anchor.end))
            else { return nil }
            let close = text.skipWhitespace(from: image.end)
            guard text.matches("</a", at: close) else { return nil }
            let end = text.skipWhitespace(from: close + 3)
            guard text[end] == .greaterThan else { return nil }
            var media = image.media
            media.link = MarkdownHTML.attributes(in: text.string(index ..< anchor.end))["href"]
            return (end + 1, media)
        }

        private func imgTag(at index: Int) -> Candidate? {
            guard let tag = text.tag(at: index, named: ["img"]),
                  let media = MarkdownHTML.imgTagMedia(text.string(index ..< tag.end))
            else { return nil }
            return (tag.end, media)
        }

        /// `<video …/>`, `<video …>…</video>`, or an opening tag alone. The
        /// source is the tag's `src`, or else the first `<source>` inside.
        private func video(at index: Int) -> Candidate? {
            guard let opening = text.tag(at: index, named: ["video"]) else { return nil }
            let attributes = MarkdownHTML.attributes(in: text.string(index ..< opening.end))
            var end = opening.end
            var source = attributes["src"]
            if text[opening.end - 2] != .slash, let closer = Self.first(in: videoClosers, atOrAfter: opening.end) {
                end = closer + 8
                if source == nil, let tag = Self.first(in: sourceTags, atOrAfter: opening.end), tag < closer {
                    source = sourceTagSource(at: tag)
                }
            }
            guard let source, !source.isEmpty else { return nil }
            return (end, MarkdownMedia(
                source: source,
                alt: attributes["title"] ?? attributes["alt"] ?? "",
                width: MarkdownHTML.dimension(attributes["width"]),
                height: MarkdownHTML.dimension(attributes["height"]),
                kind: .video
            ))
        }

        /// Remembered, since every video before one `<source>` asks for it.
        private var sourceTagSources: [Int: String?] = [:]

        private func sourceTagSource(at index: Int) -> String? {
            if let known = sourceTagSources[index] { return known }
            let source = text.tag(at: index, named: ["source"]).flatMap {
                MarkdownHTML.attributes(in: text.string(index ..< $0.end))["src"]
            }
            sourceTagSources[index] = source
            return source
        }

        /// Each `<` position passing `test`, in order.
        private func positions(where test: (Int) -> Bool) -> [Int] {
            var found: [Int] = []
            var index = text.next(.lessThan, from: 0)
            while let position = index {
                if test(position) { found.append(position) }
                index = text.next(.lessThan, from: position + 1)
            }
            return found
        }

        private static func first(in sorted: [Int], atOrAfter index: Int) -> Int? {
            var low = 0, high = sorted.count
            while low < high {
                let middle = (low + high) / 2
                if sorted[middle] < index { low = middle + 1 } else { high = middle }
            }
            return low < sorted.count ? sorted[low] : nil
        }

        /// The `http(s)` URL on each line that holds nothing else but spaces
        /// and tabs, by where it starts.
        private func bareURLLines() -> [Int: Int] {
            var found: [Int: Int] = [:]
            var lineStart = 0
            while lineStart < text.count {
                var index = lineStart
                while text[index] == .space || text[index] == .tab { index += 1 }
                let start = index
                let schemeEnd = text.matches("https://", at: start) ? start + 8 : text.matches("http://", at: start) ? start + 7 : nil
                var end = start
                if let schemeEnd {
                    end = schemeEnd
                    while let unit = text[end], !MarkdownTextScanner.isWhitespace(unit) { end += 1 }
                }
                index = end
                while text[index] == .space || text[index] == .tab { index += 1 }
                let lineEnds = text[index].map(Self.isLineBreak) ?? true
                if let schemeEnd, end > schemeEnd, lineEnds { found[start] = end }
                while let unit = text[index], !Self.isLineBreak(unit) { index += 1 }
                lineStart = index + 1
            }
            return found
        }

        private static func isLineBreak(_ unit: UInt16) -> Bool {
            unit == .newline || unit == .carriageReturn || unit == 0x85 || unit == 0x2028 || unit == 0x2029
        }
    }

    /// Only an attachment or an obvious video file: any other bare URL is a
    /// link, as GitHub renders it.
    private static func bareURLKind(_ source: String) -> MarkdownMedia.Kind? {
        guard let url = URL(string: source) else { return nil }
        if MarkdownMedia.hasVideoExtension(source) { return .video }
        return MarkdownMedia.isGitHubAttachment(url) ? .unknown : nil
    }

    private static func imgTagMedia(_ tag: String) -> MarkdownMedia? {
        let attributes = attributes(in: tag)
        guard let source = attributes["src"], !source.isEmpty else { return nil }
        return MarkdownMedia(
            source: source,
            alt: attributes["alt"] ?? "",
            width: dimension(attributes["width"]),
            height: dimension(attributes["height"]),
            kind: MarkdownMedia.hasVideoExtension(source) ? .video : .image
        )
    }

    /// A tag's `name=value` attributes, names lowercased, values
    /// entity-decoded. The first of a repeated name wins.
    static func attributes(in tag: String) -> [String: String] {
        let units = Array(tag.utf16)
        var result: [String: String] = [:]
        var index = 0
        if units.first == .lessThan {
            index = 1
            while index < units.count, !MarkdownTextScanner.isWhitespace(units[index]),
                  units[index] != .greaterThan, units[index] != .slash {
                index += 1
            }
        }
        func skipWhitespace(_ from: Int) -> Int {
            var position = from
            while position < units.count, MarkdownTextScanner.isWhitespace(units[position]) { position += 1 }
            return position
        }
        while index < units.count {
            let unit = units[index]
            if unit == .doubleQuote || unit == .singleQuote {
                index = (units[(index + 1)...].firstIndex(of: unit) ?? units.count) + 1
                continue
            }
            guard MarkdownTextScanner.isASCIILetter(unit) else {
                index += 1
                continue
            }
            let nameStart = index
            while index < units.count,
                  MarkdownTextScanner.isASCIILetter(units[index]) || (0x30...0x39).contains(units[index]) || units[index] == 0x2D {
                index += 1
            }
            let name = String(decoding: units[nameStart ..< index], as: UTF16.self).lowercased()
            var position = skipWhitespace(index)
            guard position < units.count, units[position] == .equals else {
                index = position
                continue
            }
            position = skipWhitespace(position + 1)
            guard position < units.count else { break }
            let valueRange: Range<Int>
            if units[position] == .doubleQuote || units[position] == .singleQuote {
                guard let close = units[(position + 1)...].firstIndex(of: units[position]) else {
                    index = position + 1
                    continue
                }
                valueRange = position + 1 ..< close
                index = close + 1
            } else {
                var end = position
                while end < units.count, !MarkdownTextScanner.isWhitespace(units[end]),
                      ![.doubleQuote, .singleQuote, .greaterThan].contains(units[end]) {
                    end += 1
                }
                guard end > position else {
                    index = position
                    continue
                }
                valueRange = position ..< end
                index = end
            }
            if result[name] == nil {
                result[name] = decodeEntities(String(decoding: units[valueRange], as: UTF16.self))
            }
        }
        return result
    }

    static func dimension(_ value: String?) -> CGFloat? {
        guard var value = value?.trimmingCharacters(in: .whitespaces), !value.hasSuffix("%") else { return nil }
        if value.lowercased().hasSuffix("px") { value = String(value.dropLast(2)) }
        return Double(value).flatMap { validDimension(CGFloat($0)) }
    }

    /// The largest size attribute Plume honors. Anything larger, and any
    /// value that isn't a finite positive number, reads as absent.
    static let maxDimension: CGFloat = 8192

    static func validDimension(_ value: CGFloat) -> CGFloat? {
        value.isFinite && (1...maxDimension).contains(value) ? value : nil
    }

    // MARK: - Prose between media

    /// Wrappers and breaks that only arrange media: GitHub's own `<picture>`,
    /// a link or a centered `<p>` around an image, a `<br>` between two.
    private static let fillerNames = ["br", "p", "div", "center", "span", "sub", "sup", "a", "picture", "source"]
    private static let blockWrapperNames = ["p", "div", "center"]

    /// The text between two media, or at either end of the paragraph, as
    /// prose: empty when it is only the wrappers and breaks that arranged
    /// the media, and otherwise the text less those wrappers at its edges.
    ///
    /// Only tags that face the media are wrappers: an opening tag or `<br>`
    /// just before one, a closing tag or `<br>` just after one, and a block
    /// wrapper at the paragraph's own ends. Prose keeps its own `<a>`,
    /// `<sub>` and the rest, as a paragraph without media does.
    private static func proseText(_ gap: String, follows: Bool, precedesMedia: Bool) -> String {
        let scan = MarkdownTextScanner(gap)
        if isOnlyFiller(scan) { return "" }

        var lower = 0, upper = scan.count
        func trim() {
            while lower < upper, MarkdownTextScanner.isWhitespace(scan.units[lower]) { lower += 1 }
            while upper > lower, MarkdownTextScanner.isWhitespace(scan.units[upper - 1]) { upper -= 1 }
        }
        trim()
        while true {
            let before = (lower, upper)
            if follows {
                lower = edgeAfterMedia(in: scan, at: lower, upper: upper) ?? lower
            } else if let tag = scan.tag(at: lower, named: blockWrapperNames), tag.end <= upper {
                lower = tag.end
            }
            trim()
            if precedesMedia {
                upper = edgeBeforeMedia(in: scan, lower: lower, upper: upper) ?? upper
            } else {
                upper = trailingBlockWrapper(in: scan, lower: lower, upper: upper) ?? upper
            }
            trim()
            if (lower, upper) == before { break }
        }
        return scan.string(lower ..< upper).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether `scan` is only whitespace and filler tags outside code.
    private static func isOnlyFiller(_ scan: MarkdownTextScanner) -> Bool {
        let code = CodeSpans(scan.codeSpans())
        var index = 0
        while index < scan.count {
            let unit = scan.units[index]
            if unit == .lessThan, let tag = scan.tag(at: index, named: fillerNames, closing: .allowed) {
                if code.touches(index ..< tag.end) { return false }
                index = tag.end
                continue
            }
            if !MarkdownTextScanner.isWhitespace(unit) { return false }
            index += 1
        }
        return true
    }

    /// Past a `<br>` or a closing filler tag at `lower`.
    private static func edgeAfterMedia(in scan: MarkdownTextScanner, at lower: Int, upper: Int) -> Int? {
        if let tag = scan.tag(at: lower, named: ["br"]), tag.end <= upper { return tag.end }
        guard let end = closingTagEnd(in: scan, at: lower, names: fillerNames), end <= upper else { return nil }
        return end
    }

    /// Where an opening filler tag ending at `upper` starts.
    private static func edgeBeforeMedia(in scan: MarkdownTextScanner, lower: Int, upper: Int) -> Int? {
        guard let start = lastTagStart(in: scan, lower: lower, upper: upper),
              scan.tag(at: start, named: fillerNames)?.end == upper
        else { return nil }
        return start
    }

    /// Where a closing block wrapper ending at `upper` starts.
    private static func trailingBlockWrapper(in scan: MarkdownTextScanner, lower: Int, upper: Int) -> Int? {
        guard let start = lastTagStart(in: scan, lower: lower, upper: upper),
              closingTagEnd(in: scan, at: start, names: blockWrapperNames) == upper
        else { return nil }
        return start
    }

    /// The `<` of a tag whose `>` is the last unit before `upper`.
    private static func lastTagStart(in scan: MarkdownTextScanner, lower: Int, upper: Int) -> Int? {
        guard upper > lower, scan.units[upper - 1] == .greaterThan,
              let start = scan.previous(.lessThan, before: upper - 1), start >= lower
        else { return nil }
        if let close = scan.previous(.greaterThan, before: upper - 1), close > start { return nil }
        return start
    }

    /// The end of `</name>` at `start`, with whitespace allowed before `>`.
    private static func closingTagEnd(in scan: MarkdownTextScanner, at start: Int, names: [String]) -> Int? {
        guard scan[start] == .lessThan, scan[start + 1] == .slash else { return nil }
        for name in names where scan.matches(name, at: start + 2) {
            let close = scan.skipWhitespace(from: start + 2 + name.utf16.count)
            if scan[close] == .greaterThan { return close + 1 }
        }
        return nil
    }

    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
