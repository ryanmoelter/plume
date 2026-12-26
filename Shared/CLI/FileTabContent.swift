import Foundation

/// How a file tab shows its file, picked from the extension, for the app and
/// `plume open` alike.
nonisolated enum FileTabContent: String, CaseIterable, Sendable {
    case markdown
    case image
    case video

    /// What ImageIO decodes, plus SVG, which AppKit draws.
    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "jpe", "jfif", "gif", "webp", "heic", "heif", "hif", "tiff", "tif", "bmp", "dib", "avif", "svg",
    ]
    /// What AVFoundation plays. It refuses an MPEG-4 file named `.mpg4`.
    static let videoExtensions: Set<String> = ["mp4", "mov", "qt", "m4v"]

    /// Nil for a file no tab opens.
    init?(path: String) {
        let fileExtension = (path as NSString).pathExtension.lowercased()
        guard let content = Self.allCases.first(where: { $0.extensions.contains(fileExtension) }) else { return nil }
        self = content
    }

    /// What a tab already holding `path` shows. The open panel accepts plain
    /// text of any extension, which the markdown editor edits.
    static func shown(for path: String?) -> FileTabContent {
        path.flatMap(FileTabContent.init(path:)) ?? .markdown
    }

    var extensions: Set<String> {
        switch self {
        case .markdown: MarkdownFileKind.extensions
        case .image: Self.imageExtensions
        case .video: Self.videoExtensions
        }
    }

    /// Why a path was refused, listing what is accepted.
    static func refusal(of path: String) -> String {
        func list(_ content: FileTabContent) -> String {
            content.extensions.sorted().map { ".\($0)" }.joined(separator: ", ")
        }
        return "can't open \(path) in a tab: expected markdown (\(list(.markdown))), "
            + "an image (\(list(.image))) or a video (\(list(.video)))"
    }

    static func isRegularFile(path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// Whether a link to `path` opens as a file tab. One to a missing file
    /// is revealed instead, rather than opening an empty tab.
    static func opensAsTab(path: String) -> Bool {
        FileTabContent(path: path) != nil && isRegularFile(path: path)
    }
}
