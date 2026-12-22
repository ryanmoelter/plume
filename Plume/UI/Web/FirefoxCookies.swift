import Foundation

/// Reads the user's claude.ai sign-in from Firefox, and nothing else: the
/// query names claude.ai, and only the cookies a sign-in needs are kept.
nonisolated enum FirefoxCookies {
    enum Failure: LocalizedError, Equatable {
        case unreadable
        case signedOut

        var errorDescription: String? {
            switch self {
            case .unreadable: "Plume couldn't read Firefox's cookies."
            case .signedOut: "Sign in to Claude in Firefox first."
            }
        }
    }

    private static let signInNames: Set<String> = [
        "sessionKey", "sessionKeyLC", "sessionKeyV3", "sessionKeyV3LC", "lastActiveOrg", "routingHint",
        "anthropic-device-id",
    ]

    /// Firefox's folder. A debug build can point elsewhere, so an agent never
    /// imports the user's real sign-in.
    static var folder: URL {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["PLUME_FIREFOX_DIR"] {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        #endif
        return URL.applicationSupportDirectory.appending(path: "Firefox", directoryHint: .isDirectory)
    }

    static func isInstalled(in folder: URL = folder) -> Bool {
        !databases(in: folder).isEmpty
    }

    /// The most recently used claude.ai sign-in across Firefox's profiles
    /// and their containers.
    static func claudeSignIn(in folder: URL = folder, now: Date = .now) throws(Failure) -> [WebCookie] {
        var signIns: [SignIn] = []
        var readAny = false
        for database in databases(in: folder) {
            guard let rows = rows(of: database) else { continue }
            readAny = true
            signIns += self.signIns(from: rows, now: now)
        }
        guard readAny else { throw .unreadable }
        guard let latest = signIns.max(by: { $0.lastUsed < $1.lastUsed }) else { throw .signedOut }
        return latest.cookies
    }

    private struct SignIn {
        var cookies: [WebCookie]
        var lastUsed: Int64
    }

    private static func databases(in folder: URL) -> [URL] {
        guard let ini = try? String(contentsOf: folder.appending(path: "profiles.ini"), encoding: .utf8) else { return [] }
        return profileFolders(ini: ini, in: folder)
            .map { $0.appending(path: "cookies.sqlite") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func profileFolders(ini: String, in folder: URL) -> [URL] {
        ini.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("Path=") else { return nil }
            let path = String(line.dropFirst("Path=".count))
            return path.hasPrefix("/") ? URL(filePath: path) : folder.appending(path: path)
        }
    }

    private static func rows(of database: URL) -> [[String?]]? {
        SQLitePrivateCopy.read(database) { db in
            SQLitePrivateCopy.textRows(
                db,
                """
                SELECT originAttributes, name, value, host, path, expiry, lastAccessed, isSecure, isHttpOnly, sameSite \
                FROM moz_cookies WHERE host = 'claude.ai' OR host LIKE '%.claude.ai'
                """,
                columns: 10
            )
        } ?? nil
    }

    /// One sign-in per container (`originAttributes`), since each can hold a
    /// different account. A cookie partitioned under another site is skipped.
    private static func signIns(from rows: [[String?]], now: Date) -> [SignIn] {
        let own = rows.filter { !($0[0] ?? "").contains("partitionKey") }
        return Dictionary(grouping: own) { $0[0] ?? "" }.values.compactMap { rows in
            var signIn = SignIn(cookies: [], lastUsed: 0)
            for row in rows {
                guard let cookie = cookie(row), cookie.expires > now else { continue }
                signIn.cookies.append(cookie)
                if cookie.signsInToClaude(at: now) {
                    signIn.lastUsed = max(signIn.lastUsed, row[6].flatMap(Int64.init) ?? 0)
                }
            }
            return signIn.cookies.contains { $0.signsInToClaude(at: now) } ? signIn : nil
        }
    }

    private static func cookie(_ row: [String?]) -> WebCookie? {
        guard let name = row[1], signInNames.contains(name), let value = row[2], let host = row[3],
              let expiry = row[5].flatMap(Double.init)
        else { return nil }
        let sameSite: String? = switch row[9] {
        case "1": HTTPCookieStringPolicy.sameSiteLax.rawValue
        case "2": HTTPCookieStringPolicy.sameSiteStrict.rawValue
        default: nil
        }
        return WebCookie(
            name: name, value: value, domain: host, path: row[4] ?? "/",
            // Newer Firefox versions store milliseconds, older ones seconds.
            expires: Date(timeIntervalSince1970: expiry > 100_000_000_000 ? expiry / 1000 : expiry),
            isSecure: row[7] == "1", isHTTPOnly: row[8] == "1", sameSite: sameSite
        )
    }
}
