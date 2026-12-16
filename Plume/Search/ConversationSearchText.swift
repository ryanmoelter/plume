import Foundation

/// One message's searchable text, as the index stores it.
nonisolated struct ConversationSearchEntry: Equatable, Sendable {
    enum Role: Int, Sendable {
        case user = 0
        case assistant = 1
    }

    var messageID: String
    var role: Role
    var timestamp: Date?
    var text: String
}

/// The text find in the chat searches, taken straight from the transcript:
/// prose and code in prompts and replies. Tool calls, thinking, notices and
/// injected content stay out, as they do for ⌘F. Markdown syntax is dropped
/// so a hit is text the find bar will also match.
nonisolated enum ConversationSearchText {
    static func entries(of messages: [ChatMessage]) -> [ConversationSearchEntry] {
        messages.compactMap { message in
            let role: ConversationSearchEntry.Role
            switch message.role {
            case .user: role = .user
            case .assistant: role = .assistant
            case .notice: return nil
            }
            let text = message.blocks.compactMap { block -> String? in
                guard case .markdown(let markdown) = block else { return nil }
                return plainText(ofMarkdown: markdown)
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
            guard !text.isEmpty else { return nil }
            return ConversationSearchEntry(messageID: message.id, role: role, timestamp: message.timestamp, text: text)
        }
    }

    static func plainText(ofMarkdown markdown: String) -> String {
        MarkdownBlock.parse(markdown).compactMap(plainText(of:)).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func plainText(of block: MarkdownBlock) -> String? {
        switch block {
        case .heading(_, let text), .paragraph(let text):
            return inline(text)
        case .list(let items):
            return items.map { inline($0.text) }.joined(separator: "\n")
        case .codeBlock(_, let code):
            return code
        case .quote(let text, _):
            return plainText(ofMarkdown: text)
        case .table(let header, _, let rows):
            return ([header] + rows).map { $0.map(inline).joined(separator: " ") }.joined(separator: "\n")
        // A details body draws outside the chat's text, so find never matches it.
        case .details(let summary, _, _):
            return inline(summary)
        case .rule, .media:
            return nil
        }
    }

    private static func inline(_ text: String) -> String {
        guard let parsed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        ) else { return text }
        return String(parsed.characters)
    }
}
