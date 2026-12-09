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
nonisolated enum MarkdownHTML {
    enum Segment: Equatable {
        case text(String)
        /// `source` is the run's text as written, from its first media to
        /// its last.
        case media([MarkdownMedia], source: String)
    }

    /// A paragraph cut into prose and runs of media, in source order, or nil
    /// when it references no media.
    ///
    /// Media separated only by whitespace, `<br>` or wrapper tags form one
    /// run, so a row of screenshots stays one row.
    static func segments(ofParagraph text: String) -> [Segment]? {
        guard mightHoldMedia(text) else { return nil }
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

    /// Cheap enough to run on every table cell before the regexes do.
    private static func mightHoldMedia(_ text: String) -> Bool {
        text.contains("<") || text.contains("![") || text.contains("://")
    }

    // MARK: - Details

    /// The opening `<details>` tag at the start of `trimmed`: whether it
    /// carries `open`, and the text after it.
    static func detailsOpening(_ trimmed: String) -> (isOpen: Bool, rest: String)? {
        let ns = trimmed as NSString
        guard let match = detailsOpenTag.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let attributes = ns.substring(with: match.range(at: 1))
        let isOpen = attributes.range(of: #"(^|\s)open(\s|=|$)"#, options: [.regularExpression, .caseInsensitive]) != nil
        return (isOpen, ns.substring(from: NSMaxRange(match.range)))
    }

    /// A line holding only a closing tag no block owns, which GitHub hides.
    static func isStrayClosingTag(_ trimmed: String) -> Bool {
        trimmed.range(of: #"^</(details|summary)>$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Each `<details>` and `</details>` tag in `line`, in order, less any
    /// inside inline code.
    static func detailsTags(in line: String) -> [(range: NSRange, isOpening: Bool)] {
        let ns = line as NSString
        return outsideCode(detailsAnyTag, in: line).map {
            ($0, ns.substring(with: $0).hasPrefix("</") == false)
        }
    }

    /// The ranges `pattern` matches in `text` that don't touch a code span.
    private static func outsideCode(_ pattern: NSRegularExpression, in text: String) -> [NSRange] {
        let whole = NSRange(location: 0, length: (text as NSString).length)
        let matches = pattern.matches(in: text, range: whole).map(\.range)
        guard !matches.isEmpty, text.contains("`") else { return matches }
        let code = codeSpans.matches(in: text, range: whole).map(\.range)
        return matches.filter { match in !code.contains { NSIntersectionRange($0, match).length > 0 } }
    }

    /// The text after a `<summary>` tag opening `text`, or nil when `text`
    /// doesn't open with one.
    static func summaryOpening(_ text: String) -> String? {
        let ns = text as NSString
        guard let open = summaryOpenTag.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return ns.substring(from: NSMaxRange(open.range))
    }

    /// The first `</summary>` tag in `line`.
    static func summaryClose(in line: String) -> NSRange? {
        summaryCloseTag.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))?.range
    }

    /// A summary's label: its tags stripped, entities decoded, and its lines
    /// joined. Inline markdown stays.
    static func summaryLabel(_ html: String) -> String {
        let stripped = html.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        return decodeEntities(stripped)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - Media matching

    private struct Match {
        let range: NSRange
        let media: MarkdownMedia
    }

    private static func mediaMatches(in text: String) -> [Match] {
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let code = codeSpans.matches(in: text, range: whole).map(\.range)
        var found: [Match] = []

        for match in linkedImage.matches(in: text, range: whole) {
            if var media = markdownImage(ns.substring(with: match.range(at: 1))) {
                media.link = ns.substring(with: match.range(at: 2))
                found.append(Match(range: match.range, media: media))
            }
        }
        for match in bracketedImgTag.matches(in: text, range: whole) {
            if var media = imgTagMedia(ns.substring(with: match.range(at: 1))) {
                media.link = ns.substring(with: match.range(at: 2))
                found.append(Match(range: match.range, media: media))
            }
        }
        for match in linkedImgTag.matches(in: text, range: whole) {
            if var media = imgTagMedia(ns.substring(with: match.range(at: 2))) {
                media.link = attributes(in: ns.substring(with: match.range(at: 1)))["href"]
                found.append(Match(range: match.range, media: media))
            }
        }
        for match in markdownImagePattern.matches(in: text, range: whole) {
            if let media = markdownImage(ns.substring(with: match.range)) {
                found.append(Match(range: match.range, media: media))
            }
        }
        for match in imgTag.matches(in: text, range: whole) {
            if let media = imgTagMedia(ns.substring(with: match.range)) {
                found.append(Match(range: match.range, media: media))
            }
        }
        for match in videoTag.matches(in: text, range: whole) {
            let tag = ns.substring(with: match.range)
            let attributes = attributes(in: tag)
            let source = attributes["src"] ?? sourceTagSource(in: tag)
            guard let source, !source.isEmpty else { continue }
            found.append(Match(range: match.range, media: MarkdownMedia(
                source: source,
                alt: attributes["title"] ?? attributes["alt"] ?? "",
                width: dimension(attributes["width"]),
                height: dimension(attributes["height"]),
                kind: .video
            )))
        }
        for match in bareURLLine.matches(in: text, range: whole) {
            let source = ns.substring(with: match.range(at: 1))
            guard let kind = bareURLKind(source) else { continue }
            found.append(Match(range: match.range(at: 1), media: MarkdownMedia(source: source, kind: kind)))
        }

        // Earliest first, and the longer of two that start together, so a
        // linked image beats the image inside it.
        let ordered = found
            .filter { candidate in !code.contains { NSIntersectionRange($0, candidate.range).length > 0 } }
            .sorted { ($0.range.location, -$0.range.length) < ($1.range.location, -$1.range.length) }
        var accepted: [Match] = []
        for match in ordered {
            if let last = accepted.last, match.range.location < NSMaxRange(last.range) { continue }
            accepted.append(match)
        }
        return accepted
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

    private static func markdownImage(_ text: String) -> MarkdownMedia? {
        let ns = text as NSString
        guard let match = markdownImagePattern.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        // A `<…>` destination may hold spaces; a bare one may not.
        let destination = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
        let source = ns.substring(with: destination)
        return MarkdownMedia(
            source: source,
            alt: ns.substring(with: match.range(at: 1)),
            kind: MarkdownMedia.hasVideoExtension(source) ? .video : .image
        )
    }

    private static func sourceTagSource(in videoTag: String) -> String? {
        let ns = videoTag as NSString
        guard let match = sourceTag.firstMatch(in: videoTag, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return attributes(in: ns.substring(with: match.range))["src"]
    }

    /// A tag's attributes, names lowercased, values entity-decoded.
    static func attributes(in tag: String) -> [String: String] {
        let ns = tag as NSString
        var result: [String: String] = [:]
        for match in attribute.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1)).lowercased()
            let value = (2...4).lazy
                .map { match.range(at: $0) }
                .first { $0.location != NSNotFound }
                .map { ns.substring(with: $0) } ?? ""
            if result[name] == nil { result[name] = decodeEntities(value) }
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

    /// The text between two media, or at either end of the paragraph, as
    /// prose: empty when it is only the wrappers and breaks that arranged
    /// the media, and otherwise the text less those wrappers at its edges.
    ///
    /// Only tags that face the media are wrappers: an opening tag or `<br>`
    /// just before one, a closing tag or `<br>` just after one, and a block
    /// wrapper at the paragraph's own ends. Prose keeps its own `<a>`,
    /// `<sub>` and the rest, as a paragraph without media does.
    private static func proseText(_ gap: String, follows: Bool, precedesMedia: Bool) -> String {
        let stripped = NSMutableString(string: gap)
        for range in outsideCode(filler, in: gap).reversed() {
            stripped.replaceCharacters(in: range, with: "")
        }
        if (stripped as String).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }

        var text = gap.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            let before = text
            if follows {
                text = strip(edgeAfterMedia, from: text)
            } else {
                text = strip(leadingBlockWrapper, from: text)
            }
            if precedesMedia {
                text = strip(edgeBeforeMedia, from: text)
            } else {
                text = strip(trailingBlockWrapper, from: text)
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text == before { return text }
        }
    }

    private static func strip(_ pattern: NSRegularExpression, from text: String) -> String {
        pattern.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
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

    // MARK: - Patterns

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = [.caseInsensitive]) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let codeSpans = regex(#"(`+)[\s\S]*?(?<!`)\1(?!`)"#, [])
    private static let imgTag = regex(#"<img\b[^>]*>"#)
    private static let videoTag = regex(#"<video\b[^>]*?/>|<video\b[^>]*>[\s\S]*?</video>|<video\b[^>]*>"#)
    private static let sourceTag = regex(#"<source\b[^>]*>"#)
    private static let markdownImagePattern = regex(#"!\[([^\]]*)\]\(\s*(?:<([^<>\n]+)>|([^\s)>]+))(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)"#, [])
    private static let linkedImage = regex(#"\[\s*(!\[[^\]]*\]\([^)]*\))\s*\]\(\s*<?([^\s)>]+)>?[^)]*\)"#, [])
    private static let bracketedImgTag = regex(#"\[\s*(<img\b[^>]*>)\s*\]\(\s*<?([^\s)>]+)>?[^)]*\)"#)
    private static let linkedImgTag = regex(#"(<a\b[^>]*>)\s*(<img\b[^>]*>)\s*</a\s*>"#)
    private static let bareURLLine = regex(#"^[ \t]*(https?://\S+)[ \t]*$"#, [.caseInsensitive, .anchorsMatchLines])
    private static let attribute = regex(#"([a-zA-Z][a-zA-Z0-9-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, [])
    /// Wrappers and breaks that only arrange media: GitHub's own `<picture>`,
    /// a link or a centered `<p>` around an image, a `<br>` between two.
    private static let filler = regex(#"</?(?:br|p|div|center|span|sub|sup|a|picture|source)\b[^>]*>"#)
    private static let fillerNames = "br|p|div|center|span|sub|sup|a|picture|source"
    private static let edgeAfterMedia = regex(#"^\s*(?:<br\b[^>]*>|</(?:"# + fillerNames + #")\s*>)"#)
    private static let edgeBeforeMedia = regex(#"(?:<br\b[^>]*>|<(?:"# + fillerNames + #")\b[^>]*>)\s*$"#)
    private static let leadingBlockWrapper = regex(#"^\s*<(?:p|div|center)\b[^>]*>"#)
    private static let trailingBlockWrapper = regex(#"</(?:p|div|center)\s*>\s*$"#)
    private static let detailsOpenTag = regex(#"^<details((?:\s[^>]*)?)>"#)
    private static let detailsAnyTag = regex(#"</?details(?:\s[^>]*)?>"#)
    private static let summaryOpenTag = regex(#"^\s*<summary(?:\s[^>]*)?>"#)
    private static let summaryCloseTag = regex(#"</summary\s*>"#)
}
