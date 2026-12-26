import AppKit
import GhosttyTerminal
import os

/// Decides what a ⌘-clicked link in a terminal does.
///
/// Terminal output is untrusted: any program or file can print a link. So web
/// and mail links go to their default app, a file is only ever shown, never
/// opened by Launch Services, and everything else is refused.
nonisolated enum TerminalLink {
    enum Action: Equatable {
        case open(URL)
        /// An existing file or folder.
        case show(URL)
        case refuse
        /// Left to Ghostty, which opens only the files it writes itself, such
        /// as `write_screen_file:open`'s.
        case leaveToGhostty
    }

    static func action(
        for link: String,
        kind: TerminalOpenURLKind,
        directory: String?,
        hostNames: () -> [String] = ownHostNames,
        fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)
    ) -> Action {
        switch kind {
        case .text, .html: return .leaveToGhostty
        case .osc8, .unknown: break
        }
        guard let url = url(from: link), let scheme = url.scheme?.lowercased() else {
            return file(link, directory: directory, fileExists: fileExists)
        }
        switch scheme {
        case "http", "https": return url.host?.isEmpty == false ? .open(url) : .refuse
        case "mailto": return .open(url)
        case "file":
            guard isThisMac(host: url.host, names: hostNames), url.path.hasPrefix("/") else { return .refuse }
            return file(url.path, directory: nil, fileExists: fileExists)
        default:
            // `Makefile:12` also parses as a URL with a scheme.
            return file(link, directory: directory, fileExists: fileExists)
        }
    }

    /// `URL(string:)` alone encodes the `%` of every escape again once the
    /// link also holds a character a URL can't, so `a%20b/ü` turns into
    /// `a%2520b`. The host is left to it, since it encodes one its own way.
    private static func url(from link: String) -> URL? {
        if let url = URL(string: link, encodingInvalidCharacters: false) { return url }
        guard let prefix = link.prefixMatch(of: /[A-Za-z][A-Za-z0-9+.\-]*:(\/\/[^\/?#]*)?/) else { return nil }
        return URL(string: prefix.output.0 + encodingInvalidCharacters(in: link[prefix.range.upperBound...]))
    }

    private static func encodingInvalidCharacters(in text: Substring) -> String {
        let halves = text.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        return halves.map { half in
            half.replacing(/%(?![0-9A-Fa-f]{2})/, with: "%25")
                .addingPercentEncoding(withAllowedCharacters: validAfterHost) ?? ""
        }.joined(separator: "#")
    }

    private static let validAfterHost = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?@!$&'()*+,;=%"
    )

    private static func file(_ path: String, directory: String?, fileExists: (String) -> Bool) -> Action {
        // A compiler or `grep -n` prints `path:line:column`.
        let withoutPosition = path.replacing(/(:\d+){1,2}:?$/, with: "")
        for candidate in [path, withoutPosition] {
            guard let resolved = absolutePath(candidate, directory: directory), fileExists(resolved) else { continue }
            return .show(URL(filePath: resolved))
        }
        return .refuse
    }

    private static func absolutePath(_ path: String, directory: String?) -> String? {
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return (expanded as NSString).standardizingPath }
        guard let directory else { return nil }
        return ((directory as NSString).appendingPathComponent(expanded) as NSString).standardizingPath
    }

    /// `ls --hyperlink` names the host, and over SSH that is another machine,
    /// whose paths mean nothing here.
    private static func isThisMac(host: String?, names: () -> [String]) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty, host != "localhost" else { return true }
        return names().map { $0.lowercased() }.contains { host == $0 || host == $0.replacing(/\.local$/, with: "") }
    }

    /// Programs that print `file:` links use `gethostname()`, which can differ
    /// from `ProcessInfo`'s name.
    static func ownHostNames() -> [String] {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        let hostName = gethostname(&buffer, buffer.count - 1) == 0 ? String(cString: buffer) : nil
        return [ProcessInfo.processInfo.hostName, hostName].compactMap { $0 }
    }

    /// Answers Ghostty at once and does the work off the main thread, since a
    /// file check or a cold handler app can take a while.
    @MainActor
    static func open(_ link: String, kind: TerminalOpenURLKind, directory: String?) -> Bool {
        switch kind {
        case .text, .html: return false
        case .osc8, .unknown: break
        }
        Task.detached(priority: .userInitiated) {
            switch action(for: link, kind: kind, directory: directory) {
            case .open(let url): NSWorkspace.shared.open(url)
            // ⌘ is what makes a terminal link clickable, so unlike in a chat it
            // doesn't ask for Finder.
            case .show(let url): await ChatLinkOpener.show(url, asTab: true)
            case .refuse, .leaveToGhostty:
                Log.ghostty.info("Refused a terminal link: \(link, privacy: .private)")
            }
        }
        return true
    }
}
