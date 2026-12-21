import Foundation
import Observation
import os
import Synchronization
import WebKit

/// The website data every web tab shares. WebKit keeps it in memory only,
/// since its own persistent store writes cookies to a plain file any process
/// can read. The jar saves the cookies in the Keychain instead and puts them
/// back before the first page loads, so a sign-in survives a relaunch.
@MainActor
@Observable
final class WebCookieJar: NSObject {
    static let shared = WebCookieJar(
        secrets: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            ? KeychainSecretStore(service: KeychainSecretStore.webCookiesService)
            : InMemorySecretStore(),
        account: AppPaths.directoryName
    )

    /// Whether web tabs hold a claude.ai sign-in; nil until the saved
    /// cookies are back.
    private(set) var isSignedInToClaude: Bool?

    @ObservationIgnored let dataStore = WKWebsiteDataStore.nonPersistent()
    /// Whether the last save reached the Keychain, so the cookies outlive a quit.
    private(set) var isSaved = true
    @ObservationIgnored private let vault: WebCookieVault
    @ObservationIgnored private var restoration: Task<Void, Never>?
    @ObservationIgnored private(set) var isRestored = false
    /// Whether the saved cookies were read. Until they are, nothing is
    /// written, since a write would replace them.
    @ObservationIgnored private var hasLoadedSaved = false
    @ObservationIgnored private var pendingSave: Task<Void, Never>?
    /// What the vault should hold, numbered so a late write never replaces a newer one.
    @ObservationIgnored private var latest: (version: Int, cookies: [WebCookie]) = (0, [])

    private var cookieStore: WKHTTPCookieStore { dataStore.httpCookieStore }

    init(secrets: any SecretStore, account: String) {
        vault = WebCookieVault(secrets: secrets, account: account)
        super.init()
    }

    /// Puts the saved cookies back, once.
    func restore() async {
        if let restoration { return await restoration.value }
        let task = Task {
            do {
                try await loadSaved()
            } catch {
                isSaved = false
                Log.app.error("Couldn't read web tab cookies: \(error.localizedDescription, privacy: .public)")
            }
            isRestored = true
            cookieStore.add(self)
            await refresh()
        }
        restoration = task
        await task.value
    }

    /// Adds the saved cookies to those set since launch, which win. A saved
    /// Claude sign-in is dropped when there is a newer one, so two accounts
    /// never mix.
    private func loadSaved() async throws {
        guard !hasLoadedSaved else { return }
        let saved = try await Task.detached { [vault] in try vault.read() }.value
        let current = await cookieStore.allCookies().compactMap(WebCookie.init)
        let hasNewerSignIn = current.contains { $0.signsInToClaude(at: .now) }
        await add(saved.filter { cookie in
            !(hasNewerSignIn && WebCookie.isClaudeDomain(cookie.domain))
                && !current.contains { ($0.domain, $0.path, $0.name) == (cookie.domain, cookie.path, cookie.name) }
        })
        hasLoadedSaved = true
    }

    /// Replaces the claude.ai cookies with the ones Firefox is signed in with.
    func importFromFirefox(folder: URL = FirefoxCookies.folder) async throws {
        await restore()
        let result = await Task.detached { () -> Result<[WebCookie], FirefoxCookies.Failure> in
            do throws(FirefoxCookies.Failure) {
                return .success(try FirefoxCookies.claudeSignIn(in: folder))
            } catch {
                return .failure(error)
            }
        }.value
        let imported = try result.get()
        for cookie in await cookieStore.allCookies() where WebCookie.isClaudeDomain(cookie.domain) {
            await cookieStore.deleteCookie(cookie)
        }
        await add(imported)
        try await save()
    }

    /// Forgets every web tab sign-in and all other website data.
    func clear() async throws {
        await restore()
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        pendingSave?.cancel()
        await refresh()
        let version = latest.version
        do {
            try await Task.detached { [vault] in try vault.clear(version: version) }.value
            hasLoadedSaved = true
            isSaved = true
        } catch {
            isSaved = false
            throw error
        }
    }

    /// Writes the current cookies now rather than after the usual pause.
    private func save() async throws {
        pendingSave?.cancel()
        await refresh()
        try await writeLatest()
    }

    private func writeLatest() async throws {
        do {
            if !hasLoadedSaved {
                try await loadSaved()
                await refresh()
            }
            let (version, cookies) = latest
            try await Task.detached { [vault] in try vault.write(cookies, version: version) }.value
            if !isSaved { isSaved = true }
        } catch {
            if isSaved { isSaved = false }
            throw error
        }
    }

    /// Writes what a quit would otherwise drop, on the calling thread.
    static func flushForQuit() {
        guard shared.isRestored, shared.hasLoadedSaved else { return }
        try? shared.vault.write(shared.latest.cookies, version: shared.latest.version)
    }

    private func add(_ cookies: [WebCookie]) async {
        for cookie in cookies.compactMap(\.httpCookie) {
            await cookieStore.setCookie(cookie)
        }
    }

    private func refresh() async {
        let cookies = await cookieStore.allCookies().compactMap(WebCookie.init)
            .sorted { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }
        latest = (latest.version + 1, cookies)
        let now = Date.now
        let signedIn = cookies.contains { $0.signsInToClaude(at: now) }
        if isSignedInToClaude != signedIn { isSignedInToClaude = signedIn }
    }
}

extension WebCookieJar: WKHTTPCookieStoreObserver {
    /// A page load changes many cookies at once, so a save waits for a pause.
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        pendingSave?.cancel()
        pendingSave = Task {
            await refresh()
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do {
                try await writeLatest()
            } catch {
                Log.app.error("Couldn't save web tab cookies: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// The Keychain item the jar's cookies are saved in.
private nonisolated final class WebCookieVault: Sendable {
    private struct Contents {
        var version = 0
        var cookies: [WebCookie] = []
    }

    private let secrets: any SecretStore
    private let account: String
    /// The last write that succeeded. Held through a write, so writes from
    /// different threads never overlap.
    private let contents = Mutex(Contents())

    init(secrets: any SecretStore, account: String) {
        self.secrets = secrets
        self.account = account
    }

    func read() throws -> [WebCookie] {
        try contents.withLock { contents in
            let saved = try secrets.load(account: account)
            contents.cookies = try saved.map { try JSONDecoder().decode([WebCookie].self, from: Data($0.utf8)) } ?? []
            return contents.cookies
        }
    }

    func clear(version: Int) throws {
        try contents.withLock { contents in
            try secrets.delete(account: account)
            contents = Contents(version: max(version, contents.version), cookies: [])
        }
    }

    func write(_ cookies: [WebCookie], version: Int) throws {
        try contents.withLock { contents in
            guard version > contents.version else { return }
            if cookies != contents.cookies {
                if cookies.isEmpty {
                    try secrets.delete(account: account)
                } else {
                    let json = String(decoding: try JSONEncoder().encode(cookies), as: UTF8.self)
                    try secrets.write(json, account: account)
                }
            }
            contents = Contents(version: version, cookies: cookies)
        }
    }
}
