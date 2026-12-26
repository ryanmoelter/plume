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
        fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)
    ) -> Action {
        switch kind {
        case .text, .html: return .leaveToGhostty
        case .osc8, .unknown: break
        }
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased() else {
            return file(link, directory: directory, fileExists: fileExists)
        }
        switch scheme {
        case "http", "https": return url.host?.isEmpty == false ? .open(url) : .refuse
        case "mailto": return .open(url)
        case "file":
            guard isThisMac(host: url.host), url.path.hasPrefix("/") else { return .refuse }
            return file(url.path, directory: nil, fileExists: fileExists)
        default:
            // `Makefile:12` also parses as a URL with a scheme.
            return file(link, directory: directory, fileExists: fileExists)
        }
    }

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
    private static func isThisMac(host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty, host != "localhost" else { return true }
        let own = ProcessInfo.processInfo.hostName.lowercased()
        return host == own || host == own.replacing(/\.local$/, with: "")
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
