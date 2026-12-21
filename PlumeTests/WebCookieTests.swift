import Foundation
import SQLite3
import Synchronization
import Testing
import WebKit
@testable import Plume

/// The Claude sign-in Plume reads from Firefox: only claude.ai's sign-in
/// cookies, from the container that used them last.
struct FirefoxCookiesTests {
    private let folder: URL
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "firefox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func clean() { try? FileManager.default.removeItem(at: folder) }

    private struct Row {
        var name = "sessionKey"
        var value = "secret"
        var host = ".claude.ai"
        var container = ""
        /// Milliseconds, as Firefox writes it now.
        var expiry: Int64 = 1_900_000_000_000
        var lastAccessed: Int64 = 1
        var sameSite = 1
    }

    private func profile(_ name: String, _ rows: [Row]) throws {
        let directory = folder.appending(path: "Profiles/\(name)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ini = folder.appending(path: "profiles.ini")
        let existing = (try? String(contentsOf: ini, encoding: .utf8)) ?? ""
        try (existing + "[Profile]\nIsRelative=1\nPath=Profiles/\(name)\n").write(to: ini, atomically: true, encoding: .utf8)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(directory.appending(path: "cookies.sqlite").path, &db) == SQLITE_OK)
        var sql = """
        CREATE TABLE moz_cookies (id INTEGER PRIMARY KEY, originAttributes TEXT NOT NULL DEFAULT '', name TEXT, value TEXT, \
        host TEXT, path TEXT, expiry INTEGER, lastAccessed INTEGER, isSecure INTEGER, isHttpOnly INTEGER, sameSite INTEGER);
        """
        for row in rows {
            sql += """
            INSERT INTO moz_cookies (originAttributes, name, value, host, path, expiry, lastAccessed, isSecure, isHttpOnly, sameSite) \
            VALUES ('\(row.container)', '\(row.name)', '\(row.value)', '\(row.host)', '/', \(row.expiry), \(row.lastAccessed), 1, 1, \(row.sameSite));
            """
        }
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    @Test func onlyClaudesSignInCookiesAreRead() throws {
        defer { clean() }
        try profile("a", [
            Row(), Row(name: "lastActiveOrg", value: "org"), Row(name: "__ssid", value: "tracker"),
            Row(name: "cf_clearance", container: "^partitionKey=%28https%2Cclaude.ai%29"),
            Row(value: "bank", host: "bank.example"), Row(value: "fake", host: "notclaude.ai"),
        ])
        let cookies = try FirefoxCookies.claudeSignIn(in: folder, now: now)
        #expect(cookies.map(\.name).sorted() == ["lastActiveOrg", "sessionKey"])
        #expect(cookies.allSatisfy { $0.domain == ".claude.ai" && $0.isSecure && $0.isHTTPOnly && $0.sameSite == "lax" })
        #expect(cookies.first?.expires == Date(timeIntervalSince1970: 1_900_000_000))
    }

    @Test func anOlderFirefoxStoresSeconds() throws {
        defer { clean() }
        try profile("a", [Row(expiry: 1_900_000_000)])
        #expect(try FirefoxCookies.claudeSignIn(in: folder, now: now).first?.expires == Date(timeIntervalSince1970: 1_900_000_000))
    }

    @Test func theContainerUsedLastWinsAndAccountsNeverMix() throws {
        defer { clean() }
        try profile("a", [
            Row(value: "home", lastAccessed: 5), Row(name: "lastActiveOrg", value: "home-org"),
            Row(value: "work", container: "^userContextId=2", lastAccessed: 9),
        ])
        try profile("b", [Row(value: "old", lastAccessed: 2)])
        #expect(try FirefoxCookies.claudeSignIn(in: folder, now: now).map(\.value) == ["work"])
    }

    @Test func aMissingOrExpiredSignInSaysSo() throws {
        defer { clean() }
        #expect(!FirefoxCookies.isInstalled(in: folder))
        #expect(throws: FirefoxCookies.Failure.unreadable) { try FirefoxCookies.claudeSignIn(in: folder, now: now) }
        try profile("a", [Row(expiry: 1_700_000_000_000), Row(name: "lastActiveOrg")])
        #expect(FirefoxCookies.isInstalled(in: folder))
        #expect(throws: FirefoxCookies.Failure.signedOut) { try FirefoxCookies.claudeSignIn(in: folder, now: now) }
    }

    @Test func aProfileOutsideFirefoxsFolderIsFound() {
        let folders = FirefoxCookies.profileFolders(ini: "[Profile0]\nPath=Profiles/x\n[Profile1]\nPath=/elsewhere/y\n", in: URL(filePath: "/f"))
        #expect(folders.map(\.path) == ["/f/Profiles/x", "/elsewhere/y"])
        clean()
    }

    @MainActor
    @Test func importingReplacesClaudesCookiesAndSavesThemForTheNextLaunch() async throws {
        defer { clean() }
        try profile("a", [Row(value: "new")])
        let secrets = InMemorySecretStore()
        let jar = WebCookieJar(secrets: secrets, account: "test")
        await jar.restore()
        #expect(jar.isSignedInToClaude == false)
        let old = WebCookie(
            name: "sessionKeyV3", value: "old", domain: ".claude.ai", path: "/", expires: .distantFuture,
            isSecure: true, isHTTPOnly: true
        )
        await jar.dataStore.httpCookieStore.setCookie(try #require(old.httpCookie))

        try await jar.importFromFirefox(folder: folder)
        #expect(jar.isSignedInToClaude == true)
        #expect(!jar.dataStore.isPersistent)

        let relaunched = WebCookieJar(secrets: secrets, account: "test")
        await relaunched.restore()
        let cookies = await relaunched.dataStore.httpCookieStore.allCookies()
        #expect(cookies.map(\.value) == ["new"])
        #expect(cookies.first?.isHTTPOnly == true)
        #expect(cookies.first?.isSecure == true)
        #expect(relaunched.isSignedInToClaude == true)

        try await relaunched.clear()
        #expect(relaunched.isSignedInToClaude == false)
        #expect(secrets.read(account: "test") == nil)
    }

    /// A Keychain that refuses everything while `isLocked`.
    private final class LockableStore: SecretStore {
        let isLocked = Mutex(false)
        let inner = InMemorySecretStore()
        func load(account: String) throws -> String? { try check(); return try inner.load(account: account) }
        func write(_ secret: String, account: String) throws { try check(); try inner.write(secret, account: account) }
        func delete(account: String) throws { try check(); try inner.delete(account: account) }
        private func check() throws { if isLocked.withLock({ $0 }) { throw KeychainError(status: errSecInteractionNotAllowed) } }
    }

    @MainActor
    @Test func aRefusedClearSaysSoAndTheNextOneDeletes() async throws {
        defer { clean() }
        try profile("a", [Row()])
        let secrets = LockableStore()
        let jar = WebCookieJar(secrets: secrets, account: "test")
        try await jar.importFromFirefox(folder: folder)

        secrets.isLocked.withLock { $0 = true }
        await #expect(throws: KeychainError.self) { try await jar.clear() }
        #expect(!jar.isSaved)
        #expect(secrets.inner.read(account: "test") != nil)

        secrets.isLocked.withLock { $0 = false }
        try await jar.clear()
        #expect(secrets.read(account: "test") == nil)
    }

    @MainActor
    @Test func aFailedReadNeverReplacesTheSavedCookies() async throws {
        defer { clean() }
        let secrets = LockableStore()
        let saved = [("site", "example.com"), ("sessionKeyV3", ".claude.ai")].map {
            WebCookie(
                name: $0.0, value: "saved", domain: $0.1, path: "/", expires: .distantFuture, isSecure: true, isHTTPOnly: true
            )
        }
        try secrets.inner.write(String(decoding: try JSONEncoder().encode(saved), as: UTF8.self), account: "test")
        try profile("a", [Row(value: "new")])

        secrets.isLocked.withLock { $0 = true }
        let jar = WebCookieJar(secrets: secrets, account: "test")
        await #expect(throws: KeychainError.self) { try await jar.importFromFirefox(folder: folder) }
        #expect(jar.isSignedInToClaude == true)
        #expect(!jar.isSaved)
        #expect(secrets.inner.read(account: "test")?.contains("sessionKeyV3") == true)

        secrets.isLocked.withLock { $0 = false }
        await #expect(throws: KeychainError.self) { try await jar.importFromFirefox(folder: folder) }
        #expect(secrets.read(account: "test")?.contains("sessionKeyV3") == true)

        let relaunched = WebCookieJar(secrets: secrets, account: "test")
        try await relaunched.importFromFirefox(folder: folder)
        #expect(relaunched.isSaved)
        let kept = try JSONDecoder().decode([WebCookie].self, from: Data(try #require(secrets.read(account: "test")).utf8))
        #expect(kept.map(\.name).sorted() == ["sessionKey", "site"])

        secrets.isLocked.withLock { $0 = true }
        let refused = WebCookieJar(secrets: secrets, account: "test")
        await refused.restore()
        secrets.isLocked.withLock { $0 = false }
        try await refused.clear()
        #expect(refused.isSaved)
        #expect(secrets.read(account: "test") == nil)
    }

    @MainActor
    @Test func aCookieAPageSetsIsSavedButASessionCookieIsnt() async throws {
        clean()
        let secrets = InMemorySecretStore()
        let jar = WebCookieJar(secrets: secrets, account: "test")
        await jar.restore()
        let kept = WebCookie(
            name: "kept", value: "1", domain: "example.com", path: "/", expires: Date(timeIntervalSinceNow: 3600),
            isSecure: false, isHTTPOnly: false
        )
        await jar.dataStore.httpCookieStore.setCookie(try #require(kept.httpCookie))
        await jar.dataStore.httpCookieStore.setCookie(try #require(HTTPCookie(properties: [
            .name: "session", .value: "1", .domain: "example.com", .path: "/",
        ])))
        for _ in 0..<500 where secrets.read(account: "test")?.contains("kept") != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        let saved = try #require(secrets.read(account: "test"))
        #expect(saved.contains("kept"))
        #expect(!saved.contains("session"))
    }
}
