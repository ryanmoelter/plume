import CoreServices
import Foundation
import os

/// A download from a web tab, running or ended.
nonisolated struct WebDownload: Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// `fraction` is nil while the size is unknown.
        case running(fraction: Double?)
        case finished(URL)
        case failed
    }

    let id: UUID
    let name: String
    var state: State

    init(id: UUID = UUID(), name: String, state: State) {
        self.id = id
        self.name = name
        self.state = state
    }

    var file: URL? {
        if case .finished(let file) = state { file } else { nil }
    }

    var isRunning: Bool {
        if case .running = state { true } else { false }
    }

    /// How long the notice of an ended download stays up while it is on
    /// screen and not hovered.
    static let noticeDuration: Duration = .seconds(5)

    /// Progress rounded to a hundredth, so the notice redraws at most a
    /// hundred times however often WebKit reports.
    static func fraction(completed: Int64, total: Int64) -> Double? {
        guard total > 0 else { return nil }
        return (min(1, max(0, Double(completed) / Double(total))) * 100).rounded() / 100
    }

    /// The download the notice shows once `update` arrives. The notice
    /// follows the latest download to start, so another download's news
    /// shows only once that one has ended. An ended download stays ended,
    /// whatever progress report arrives after it.
    static func shown(current: WebDownload?, update: WebDownload) -> WebDownload {
        guard let current else { return update }
        if current.id == update.id { return current.isRunning ? update : current }
        return current.isRunning ? current : update
    }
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
        var name = withoutInvisibles(suggested)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "Download" }
        var base = (name as NSString).deletingPathExtension
        var pathExtension = (name as NSString).pathExtension
        if base.isEmpty || fileSystemBytes(pathExtension) > maxNameBytes / 2 {
            base = name
            pathExtension = ""
        }
        var candidate = folder.appending(path: fileName(base: base, extension: pathExtension, suffix: ""))
        var number = 2
        while reserved.contains(candidate.standardizedFileURL) || exists(candidate) {
            candidate = folder.appending(path: fileName(base: base, extension: pathExtension, suffix: " \(number)"))
            number += 1
        }
        return candidate
    }

    /// `name` without format characters (Unicode's Cf, the bidi overrides
    /// among them) or control characters, either of which can disguise a
    /// file's real extension.
    static func withoutInvisibles(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: name.unicodeScalars.filter {
            ![.format, .control].contains($0.properties.generalCategory)
        })
        return String(scalars)
    }

    /// The file system's limit on a file name, in UTF-8 bytes.
    static let maxNameBytes = 255

    /// `base`, cut on a character boundary so the name with `suffix` and
    /// `pathExtension` fits `maxNameBytes`. Bytes are counted decomposed,
    /// the form a file URL hands the file system.
    private static func fileName(base: String, extension pathExtension: String, suffix: String) -> String {
        let tail = suffix + (pathExtension.isEmpty ? "" : ".\(pathExtension)")
        let budget = maxNameBytes - fileSystemBytes(tail)
        var bytes = 0
        let kept = base.prefix { character in
            bytes += fileSystemBytes(String(character))
            return bytes <= budget
        }
        return kept + tail
    }

    private static func fileSystemBytes(_ text: String) -> Int {
        text.decomposedStringWithCanonicalMapping.utf8.count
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
