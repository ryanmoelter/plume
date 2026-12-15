import Foundation

/// Which files a markdown tab opens, for the app and `plume open` alike.
nonisolated enum MarkdownFileKind {
    static let extensions: Set<String> = ["md", "markdown", "mdown", "mkd"]

    static func isMarkdown(path: String) -> Bool {
        extensions.contains((path as NSString).pathExtension.lowercased())
    }
}
