import Foundation

/// A finished download from a web tab. `file` is nil when it failed.
nonisolated struct WebDownload: Equatable, Sendable {
    let id = UUID()
    let name: String
    let file: URL?
}

nonisolated enum WebDownloads {
    static var folder: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads")
    }

    /// Where a download named `suggested` goes in `folder`: the name a page
    /// suggested, reduced to one visible file name, numbered `name 2.ext`
    /// when a file already has it or a download still running is writing to
    /// it (`reserved`).
    static func destination(
        suggested: String, in folder: URL, reserved: Set<URL> = [], exists: (URL) -> Bool
    ) -> URL {
        var name = suggested
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "Download" }
        let base = (name as NSString).deletingPathExtension
        let pathExtension = (name as NSString).pathExtension
        var candidate = folder.appending(path: name)
        var number = 2
        while reserved.contains(candidate.standardizedFileURL) || exists(candidate) {
            let numbered = "\(base) \(number)"
            candidate = folder.appending(path: pathExtension.isEmpty ? numbered : "\(numbered).\(pathExtension)")
            number += 1
        }
        return candidate
    }
}
