import Foundation

/// Which files a markdown tab opens, for the app and `plume open` alike.
nonisolated enum MarkdownFileKind {
    static let extensions: Set<String> = ["md", "markdown", "mdown", "mkd"]

    static func isMarkdown(path: String) -> Bool {
        extensions.contains((path as NSString).pathExtension.lowercased())
    }

    static func isRegularFile(path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// Whether a link to `path` opens as a markdown tab. One to a missing
    /// file is revealed instead, rather than opening an empty tab.
    static func opensAsTab(path: String) -> Bool {
        isMarkdown(path: path) && isRegularFile(path: path)
    }
}
