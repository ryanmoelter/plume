import Foundation

/// Renders a parsed block back into markdown, for the pieces whose own source
/// the splitter could not keep.
///
/// A block the splitter left whole carries the exact lines it was parsed from,
/// so copying yields the agent's own text. A block it split does not: a
/// paragraph's segment and a list's single item are slices the parse never
/// named, so their markdown is written back from the structure instead. That
/// round trip normalizes whitespace and list markers, which is why it is the
/// fallback rather than the rule.
enum MarkdownSource {
    /// Nil for a piece that is not markdown — a tool call, a notice, an image.
    static func markdown(of content: ChatPiece.Content) -> String? {
        switch content {
        case let .markdown(block, _): markdown(of: block)
        case let .codeSegment(segment): markdown(of: segment)
        case let .listSegment(segment): markdown(of: segment)
        case .thinking, .toolCall, .injected, .slashCommandPrompt, .notice, .image, .imageGroup, .working,
             .waitingOnSubagents, .agentPeer, .agentMessageToggle, .userMessageToggle:
            nil
        case .turnToggle, .turnGroup, .turnSummary:
            nil
        }
    }

    static func markdown(of block: MarkdownBlock) -> String {
        switch block {
        case let .heading(level, text):
            String(repeating: "#", count: level) + " " + text
        case let .paragraph(text):
            text
        case let .list(items):
            markdown(of: ListSegment(items: items))
        case let .codeBlock(language, code):
            markdown(of: CodeSegment(language: language, code: code))
        case let .quote(text, _):
            text.components(separatedBy: "\n")
                .map { $0.isEmpty ? ">" : "> " + $0 }
                .joined(separator: "\n")
        case let .table(header, alignments, rows):
            table(header: header, alignments: alignments, rows: rows)
        case .rule:
            "---"
        case let .media(items):
            items.map(markdown(of:)).joined(separator: "\n")
        case let .details(summary, blocks, isOpen):
            ([isOpen ? "<details open>" : "<details>", "<summary>\(escapeHTML(summary))</summary>", ""]
                + [blocks.map(markdown(of:)).joined(separator: "\n\n"), "</details>"])
                .joined(separator: "\n")
        }
    }

    /// An image with a size, which markdown can't say, goes back to `<img>`.
    /// A video goes back to its bare URL where that re-parses as a video,
    /// and to `<video>` where it wouldn't.
    static func markdown(of media: MarkdownMedia) -> String {
        switch media.kind {
        case .unknown:
            return media.source
        case .video:
            if size(of: media.width) == nil, size(of: media.height) == nil, media.link == nil, rereadsAsVideo(media.source) {
                return media.source
            }
            let tag = "<video\(attributes([("src", media.source), ("title", media.alt.isEmpty ? nil : media.alt)], size: media))></video>"
            return linked(tag, to: media.link, html: true)
        case .image:
            guard size(of: media.width) != nil || size(of: media.height) != nil else {
                return linked("![\(media.alt)](\(media.source))", to: media.link, html: false)
            }
            let tag = "<img\(attributes([("alt", media.alt), ("src", media.source)], size: media)) />"
            return linked(tag, to: media.link, html: true)
        }
    }

    private static func rereadsAsVideo(_ source: String) -> Bool {
        MarkdownMedia.hasVideoExtension(source) || URL(string: source).map(MarkdownMedia.isGitHubAttachment) == true
    }

    private static func attributes(_ pairs: [(String, String?)], size media: MarkdownMedia) -> String {
        let all = pairs + [("width", size(of: media.width)), ("height", size(of: media.height))]
        return all.compactMap { name, value in value.map { " \(name)=\"\(escapeAttribute($0))\"" } }.joined()
    }

    /// Total over any value, since a `MarkdownMedia` can be built with one
    /// the parser would have refused.
    private static func size(of dimension: CGFloat?) -> String? {
        dimension.flatMap(MarkdownHTML.validDimension).map { String(Int($0.rounded())) }
    }

    private static func linked(_ media: String, to link: String?, html: Bool) -> String {
        guard let link else { return media }
        return html ? "<a href=\"\(escapeAttribute(link))\">\(media)</a>" : "[\(media)](\(link))"
    }

    static func escapeAttribute(_ value: String) -> String {
        escapeHTML(value).replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func markdown(of segment: CodeSegment) -> String {
        let fence = fence(for: segment.code)
        return "\(fence)\(segment.language ?? "")\n\(segment.code)\n\(fence)"
    }

    static func markdown(of segment: ListSegment) -> String {
        segment.items.map { item in
            let indent = String(repeating: "  ", count: item.depth)
            let marker = item.number.map { "\($0). " } ?? "- "
            return indent + marker + item.text
        }
        .joined(separator: "\n")
    }

    /// A fence long enough to survive code that contains a fence of its own.
    static func fence(for code: String) -> String {
        let longest = code.components(separatedBy: "\n")
            .filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            .map { $0.trimmingCharacters(in: .whitespaces).prefix { $0 == "`" }.count }
            .max() ?? 0
        return String(repeating: "`", count: max(3, longest + 1))
    }

    private static func table(
        header: [String],
        alignments: [MarkdownBlock.ColumnAlignment],
        rows: [[String]]
    ) -> String {
        let columnCount = max(header.count, alignments.count, rows.map(\.count).max() ?? 0)
        func line(_ cells: [String]) -> String {
            let padded = (0..<columnCount).map { cells.indices.contains($0) ? escape(cells[$0]) : "" }
            return "| " + padded.joined(separator: " | ") + " |"
        }
        let delimiters = (0..<columnCount).map { column -> String in
            switch alignments.indices.contains(column) ? alignments[column] : .leading {
            case .leading: "---"
            case .center: ":-:"
            case .trailing: "--:"
            }
        }
        return ([line(header), line(delimiters)] + rows.map(line)).joined(separator: "\n")
    }

    /// A cell's own pipe has to stay a cell's content, not a column break.
    private static func escape(_ cell: String) -> String {
        cell.replacingOccurrences(of: "|", with: "\\|")
    }
}
