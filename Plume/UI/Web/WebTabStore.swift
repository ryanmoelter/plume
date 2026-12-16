import AppKit
import Foundation
import Observation
import WebKit

/// One `WebTabPage` per web tab ID, kept while the tab lives so a task switch
/// keeps the page, its history and its scroll position. `TaskStore.forgetTab`
/// drops it.
@MainActor
final class WebTabStore {
    static let shared = WebTabStore()

    private var pages: [UUID: WebTabPage] = [:]

    /// The tab's page, created and loaded from `TaskTab.webURL` the first time
    /// the tab is shown, so a tab restored at launch loads nothing until then.
    func page(for tab: TaskTab) -> WebTabPage {
        if let existing = pages[tab.id] { return existing }
        let page = WebTabPage(
            tabID: tab.id,
            didCommit: { [weak tab] url in
                guard let tab, WebAddress.inTabSchemes.contains(url.scheme ?? ""), url.scheme != "about",
                      tab.webURL != url.absoluteString else { return }
                tab.webURL = url.absoluteString
            },
            didChangeTitle: { [weak tab] title in
                guard let tab, !title.isEmpty, tab.title != title else { return }
                tab.title = title
            }
        )
        pages[tab.id] = page
        if let url = tab.webURL.flatMap(URL.init(string:)) { page.load(url) }
        return page
    }

    func existingPage(for tabID: UUID) -> WebTabPage? {
        pages[tabID]
    }

    func forget(tabID: UUID) {
        pages.removeValue(forKey: tabID)?.close()
    }
}

/// A web tab's live page. It owns the tab's `WKWebView`, created once and
/// handed back on every mount, and mirrors the view's state for SwiftUI,
/// writing each value only when it changes.
@MainActor
@Observable
final class WebTabPage {
    /// Every web tab shares one persistent store, so signing in to claude.ai
    /// once signs in every tab, and the session survives a relaunch.
    private static let dataStore = WKWebsiteDataStore(
        forIdentifier: UUID(uuidString: "6B0E5C1A-3F0C-4A43-9E61-2C7D2B5F9A10")!
    )

    let tabID: UUID
    private(set) var url: URL?
    private(set) var title: String?
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private(set) var estimatedProgress = 0.0
    /// Why the last load failed; cleared when the next one starts.
    private(set) var loadError: String?
    /// The mount holding the web view, which can be in only one window.
    var viewOwner: UUID?
    /// Bumped to ask the address field to take focus.
    private(set) var addressFocusRequest = 0

    @ObservationIgnored let webView: WKWebView
    @ObservationIgnored private let delegate: WebTabPageDelegate
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var failedURL: URL?
    @ObservationIgnored private let didCommit: (URL) -> Void
    @ObservationIgnored private let didChangeTitle: (String) -> Void

    init(tabID: UUID, didCommit: @escaping (URL) -> Void, didChangeTitle: @escaping (String) -> Void) {
        self.tabID = tabID
        self.didCommit = didCommit
        self.didChangeTitle = didChangeTitle
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.dataStore
        // Google refuses sign-in from a user agent that names no browser.
        configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        webView = WKWebView(frame: .zero, configuration: configuration)
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        delegate = WebTabPageDelegate()
        delegate.page = self
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        observe()
    }

    private func observe() {
        func onChange<Value>(_ keyPath: KeyPath<WKWebView, Value>) -> NSKeyValueObservation {
            webView.observe(keyPath) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.sync() }
            }
        }
        observations = [
            onChange(\.url), onChange(\.title), onChange(\.canGoBack),
            onChange(\.canGoForward), onChange(\.isLoading), onChange(\.estimatedProgress),
        ]
    }

    private func sync() {
        let view = webView
        let titleChanged = view.title != title
        if view.url != url { url = view.url }
        if titleChanged { title = view.title }
        if view.canGoBack != canGoBack { canGoBack = view.canGoBack }
        if view.canGoForward != canGoForward { canGoForward = view.canGoForward }
        if view.isLoading != isLoading { isLoading = view.isLoading }
        if view.estimatedProgress != estimatedProgress { estimatedProgress = view.estimatedProgress }
        if titleChanged, let title { didChangeTitle(title) }
    }

    func load(_ url: URL) {
        setError(nil)
        webView.load(URLRequest(url: url))
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }

    func reloadOrStop() {
        if isLoading {
            webView.stopLoading()
        } else {
            tryAgain()
        }
    }

    /// Loads the page that failed, which may never have committed, else reloads.
    func tryAgain() {
        if loadError != nil, let failedURL {
            load(failedURL)
        } else if webView.url == nil, let url {
            load(url)
        } else {
            setError(nil)
            webView.reload()
        }
    }

    func focusAddressField() {
        addressFocusRequest += 1
    }

    func focusPage() {
        webView.window?.makeFirstResponder(webView)
    }

    func close() {
        observations.forEach { $0.invalidate() }
        observations = []
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    fileprivate func committed(_ url: URL) {
        didCommit(url)
    }

    fileprivate func setError(_ message: String?, failing failed: URL? = nil) {
        if loadError != message { loadError = message }
        failedURL = message == nil ? nil : failed
    }

    fileprivate func didFail(_ error: any Error) {
        let error = error as NSError
        // A navigation the user or a policy replaced isn't a failure.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", error.code == 102 { return }
        setError(error.localizedDescription, failing: error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? url)
    }
}

/// `WKWebView`'s delegates, apart from `WebTabPage` so the page stays a plain
/// observable class.
@MainActor
private final class WebTabPageDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var page: WebTabPage?

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        switch WebAddress.policy(for: url, userActivated: navigationAction.navigationType == .linkActivated) {
        case .allowInTab:
            decisionHandler(.allow)
        case .cancel:
            decisionHandler(.cancel)
        case .openExternally:
            decisionHandler(.cancel)
            NSWorkspace.shared.open(url)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        let response = navigationResponse.response as? HTTPURLResponse
        let disposition = response?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        let isAttachment = navigationResponse.isForMainFrame && disposition.hasPrefix("attachment")
        guard navigationResponse.canShowMIMEType, !isAttachment else {
            decisionHandler(.cancel)
            if let url = response?.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let url = webView.url { page?.committed(url) }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        page?.setError(nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        page?.didFail(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        page?.didFail(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    /// A link or script asking for a new window opens in the default browser.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url,
           WebAddress.newWindowPolicy(for: url, userActivated: navigationAction.navigationType == .linkActivated) == .openExternally {
            NSWorkspace.shared.open(url)
        }
        return nil
    }
}
