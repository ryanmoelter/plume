import CoreServices
import Foundation
import os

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

    /// Marks a finished download as from the internet, so Gatekeeper checks it
    /// before it runs, unless WebKit already did.
    static func quarantine(_ file: URL, source: URL?, origin: URL?) {
        var file = file
        if (try? file.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties != nil { return }
        var values = URLResourceValues()
        values.quarantineProperties = quarantineProperties(source: source, origin: origin)
        do {
            try file.setResourceValues(values)
        } catch {
            Log.app.error("Couldn't quarantine \(file.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// `source` is the file's own URL and `origin` the page that offered it;
    /// only web URLs are recorded, since a `blob:` or `data:` URL names nothing.
    static func quarantineProperties(source: URL?, origin: URL?) -> [String: Any] {
        var properties: [String: Any] = [
            kLSQuarantineAgentNameKey as String: "Plume",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
        ]
        if let source, isWeb(source) { properties[kLSQuarantineDataURLKey as String] = source }
        if let origin, isWeb(origin) { properties[kLSQuarantineOriginURLKey as String] = origin }
        return properties
    }

    private static func isWeb(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }
}
