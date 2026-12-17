import Foundation

/// What a web tab's address field and its links mean, kept apart from WebKit
/// so it can be tested without a web view.
nonisolated enum WebAddress {
    /// Schemes a web tab loads itself. Anything else a page navigates to
    /// (`mailto:`, an app's own scheme) is the system's to open.
    static let inTabSchemes: Set<String> = ["http", "https", "about", "blob", "data"]

    enum NavigationPolicy: Equatable {
        case allowInTab, cancel, openExternally, askToOpen
    }

    /// A non-web scheme launches an app, so the tab always asks first, click
    /// or not: a script's `click()` looks like a click. `file:` never leaves
    /// the tab.
    static func policy(for url: URL) -> NavigationPolicy {
        let scheme = url.scheme?.lowercased() ?? ""
        if inTabSchemes.contains(scheme) { return .allowInTab }
        if scheme == "file" { return .cancel }
        return .askToOpen
    }

    /// A new window opens in the default browser only on the user's gesture,
    /// so a script can't flood the browser with windows.
    static func newWindowPolicy(for url: URL, userActivated: Bool) -> NavigationPolicy {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" { return userActivated ? .openExternally : .cancel }
        return policy(for: url) == .allowInTab ? .cancel : policy(for: url)
    }

    enum ResponsePolicy: Equatable {
        case allow, cancel, download, askToDownload
    }

    /// A download writes a file, so one the user didn't start waits for them
    /// to allow it.
    static func downloadPolicy(userActivated: Bool) -> ResponsePolicy {
        userActivated ? .download : .askToDownload
    }

    /// A page the tab can't show, or one served as an attachment, downloads,
    /// but only in the main frame: a frame of the page can't start one.
    static func responsePolicy(
        isMainFrame: Bool, canShowMIMEType: Bool, isAttachment: Bool, beganWithGesture: Bool
    ) -> ResponsePolicy {
        guard isMainFrame else { return canShowMIMEType ? .allow : .cancel }
        return canShowMIMEType && !isAttachment ? .allow : downloadPolicy(userActivated: beganWithGesture)
    }

    /// The URL a tab saves for its page, or nil to keep the saved one: a
    /// navigation that hasn't committed may yet fail, and only an http(s)
    /// page can be loaded again after a relaunch. A `blob:` URL dies with its
    /// page, and a `data:` URL can be megabytes long. A sign-in page is never
    /// saved, so a signed-out artifact's redirect to it keeps the artifact.
    static func savedURL(for url: URL?, isProvisional: Bool) -> URL? {
        guard !isProvisional, let url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", !isSignIn(url) else { return nil }
        return url
    }

    private static let signInHosts: Set<String> = [
        "auth.workos.com", "api.workos.com", "sso.claude.com", "accounts.google.com",
    ]

    private static func isSignIn(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        if signInHosts.contains(host) { return true }
        guard host == "claude.ai" || host.hasSuffix(".claude.ai") else { return false }
        let path = url.path().lowercased()
        return ["/login", "/sso-callback"].contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// The URL typed text names, or nil when it names none. A bare host
    /// (`claude.ai`, `localhost:8080/x`) gets `https://`, except `localhost`
    /// and IP addresses, which get `http://`.
    static func url(fromTyped text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if let scheme = scheme(of: trimmed) {
            guard scheme == "http" || scheme == "https", let url = URL(string: trimmed), url.host() != nil else { return nil }
            return url
        }
        let host = trimmed.prefix { $0 != "/" && $0 != ":" && $0 != "?" && $0 != "#" }
        guard host.contains(".") || host == "localhost" else { return nil }
        let isLocal = host == "localhost" || host.allSatisfy { $0.isNumber || $0 == "." }
        guard let url = URL(string: (isLocal ? "http://" : "https://") + trimmed), url.host() != nil else { return nil }
        return url
    }

    /// A scheme only when the text spells one out with `://`, or is a
    /// `mailto:`-style URL with no host; `localhost:8080` has none.
    private static func scheme(of text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let candidate = text[..<colon]
        guard let first = candidate.first, first.isLetter,
              candidate.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." })
        else { return nil }
        let rest = text[text.index(after: colon)...]
        if rest.hasPrefix("//") { return candidate.lowercased() }
        return rest.first?.isNumber == true ? nil : candidate.lowercased()
    }

    /// What the address field shows for a page.
    static func displayString(for url: URL?) -> String {
        guard let url, url.absoluteString != "about:blank" else { return "" }
        return url.absoluteString
    }

    /// Whether two URLs show the same page: the same artifact, however its
    /// URL is spelled, or else the same URL.
    static func showsSamePage(_ lhs: URL, _ rhs: URL) -> Bool {
        if case .artifact(let left) = ReferenceTarget.classify(lhs, base: nil),
           case .artifact(let right) = ReferenceTarget.classify(rhs, base: nil) {
            return left == right
        }
        return comparable(lhs) == comparable(rhs)
    }

    /// Whether a tab found for `requested` must load it again because its
    /// page has moved on to another one. A sign-in page, or one the tab
    /// wouldn't save, still counts as on its way to `requested`.
    static func reopens(_ requested: URL, showing current: URL?) -> Bool {
        guard let current = savedURL(for: current, isProvisional: false) else { return false }
        return !showsSamePage(current, requested)
    }

    /// `https://Example.com` and `https://example.com/` are one page.
    private static func comparable(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if components.path.isEmpty { components.path = "/" }
        return components.string ?? url.absoluteString
    }

    static func isArtifact(_ url: URL) -> Bool {
        if case .artifact = ReferenceTarget.classify(url, base: nil) { return true }
        return false
    }
}

/// Where a clicked claude.ai artifact link opens. Persisted by raw value.
nonisolated enum ArtifactLinkOpening: String, CaseIterable, Identifiable, Sendable {
    case besideChat
    case browser

    var id: String { rawValue }

    var label: String {
        switch self {
        case .besideChat: "Beside the chat"
        case .browser: "In your browser"
        }
    }

    /// Holding ⌘ picks the other destination.
    static func opensInWebTab(_ url: URL, setting: ArtifactLinkOpening, commandHeld: Bool) -> Bool {
        WebAddress.isArtifact(url) && (setting == .besideChat) != commandHeld
    }
}
