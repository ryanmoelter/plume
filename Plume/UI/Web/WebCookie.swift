import Foundation

/// A cookie as Plume keeps it in the Keychain and reads it from a browser.
nonisolated struct WebCookie: Codable, Equatable, Sendable {
    var name: String
    var value: String
    /// A leading dot covers the subdomains too.
    var domain: String
    var path: String
    var expires: Date
    var isSecure: Bool
    var isHTTPOnly: Bool
    /// `lax`, `strict`, or nil when the site set none.
    var sameSite: String?

    static func isClaudeDomain(_ domain: String) -> Bool {
        let host = domain.lowercased()
        return host == "claude.ai" || host.hasSuffix(".claude.ai")
    }

    /// Whether claude.ai treats a browser holding this cookie as signed in.
    func signsInToClaude(at now: Date) -> Bool {
        Self.isClaudeDomain(domain) && ["sessionKey", "sessionKeyV3"].contains(name) && !value.isEmpty && expires > now
    }

    var httpCookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path, .expires: expires,
        ]
        if isSecure { properties[.secure] = "TRUE" }
        if isHTTPOnly { properties[Self.httpOnlyKey] = "TRUE" }
        if let sameSite { properties[.sameSitePolicy] = sameSite }
        return HTTPCookie(properties: properties)
    }

    /// Foundation reads this key but declares no constant for it.
    private static let httpOnlyKey = HTTPCookiePropertyKey("HttpOnly")
}

nonisolated extension WebCookie {
    /// Nil for a cookie that ends with the session, and for a partitioned
    /// one, whose partition can't be restored.
    init?(_ cookie: HTTPCookie) {
        guard let expires = cookie.expiresDate,
              cookie.properties?[HTTPCookiePropertyKey("StoragePartition")] == nil
        else { return nil }
        self.init(
            name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path, expires: expires,
            isSecure: cookie.isSecure, isHTTPOnly: cookie.isHTTPOnly, sameSite: cookie.sameSitePolicy?.rawValue
        )
    }
}
