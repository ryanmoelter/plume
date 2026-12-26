import Foundation

/// Which files are markdown, by extension.
nonisolated enum MarkdownFileKind {
    static let extensions: Set<String> = ["md", "markdown", "mdown", "mkd"]

    static func isMarkdown(path: String) -> Bool {
        extensions.contains((path as NSString).pathExtension.lowercased())
    }
}
