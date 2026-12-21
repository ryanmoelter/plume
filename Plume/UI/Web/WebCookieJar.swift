import Foundation
import Observation
import os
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
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let account: String
    @ObservationIgnored private var restoration: Task<Void, Never>?
    @ObservationIgnored private(set) var isRestored = false
    @ObservationIgnored private var pendingSave: Task<Void, Never>?
    @ObservationIgnored private var lastWrite: Task<Void, Never>?
    @ObservationIgnored private var saved: [WebCookie] = []

    private var cookieStore: WKHTTPCookieStore { dataStore.httpCookieStore }

    init(secrets: any SecretStore, account: String) {
        self.secrets = secrets
        self.account = account
        super.init()
    }

    /// Puts the saved cookies back, once.
    func restore() async {
        if let restoration { return await restoration.value }
        let task = Task { [secrets, account] in
            let cookies = await Task.detached {
                secrets.read(account: account).flatMap { try? JSONDecoder().decode([WebCookie].self, from: Data($0.utf8)) }
            }.value ?? []
            saved = cookies
            await add(cookies)
            isRestored = true
            cookieStore.add(self)
            await readSignIn()
        }
        restoration = task
        await task.value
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
        await save()
    }

    /// Forgets every web tab sign-in and all other website data.
    func clear() async {
        await restore()
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        await save()
    }

    /// Writes the current cookies now rather than after the usual pause.
    func save() async {
        pendingSave?.cancel()
        let cookies = await readSignIn()
        write(cookies)
        await lastWrite?.value
    }

    private func add(_ cookies: [WebCookie]) async {
        for cookie in cookies.compactMap(\.httpCookie) {
            await cookieStore.setCookie(cookie)
        }
    }

    @discardableResult
    private func readSignIn() async -> [WebCookie] {
        let cookies = await cookieStore.allCookies().compactMap(WebCookie.init)
        let now = Date.now
        let signedIn = cookies.contains { $0.signsInToClaude(at: now) }
        if isSignedInToClaude != signedIn { isSignedInToClaude = signedIn }
        return cookies
    }

    private func write(_ cookies: [WebCookie]) {
        let cookies = cookies.sorted { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }
        guard cookies != saved else { return }
        saved = cookies
        lastWrite = Task.detached { [secrets, account, lastWrite] in
            await lastWrite?.value
            do {
                if cookies.isEmpty {
                    try secrets.delete(account: account)
                } else {
                    try secrets.write(String(decoding: try JSONEncoder().encode(cookies), as: UTF8.self), account: account)
                }
            } catch {
                Log.app.error("Couldn't save web tab cookies: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

extension WebCookieJar: WKHTTPCookieStoreObserver {
    /// A page load changes many cookies at once, so a save waits for a pause.
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        pendingSave?.cancel()
        pendingSave = Task {
            let cookies = await readSignIn()
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            write(cookies)
        }
    }
}
