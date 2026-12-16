import AppKit
import Foundation
import Observation
import WebKit

/// One `WebPage` per web tab ID, kept while the tab lives so a task switch
/// keeps the page, its history and its scroll position. `TaskStore.forgetTab`
/// drops it.
@MainActor
final class WebTabStore {
    static let shared = WebTabStore()

    private var pages: [UUID: WebPage] = [:]

    /// The tab's page, created and loaded from `TaskTab.webURL` the first time
    /// the tab is shown, so a tab restored at launch loads nothing until then.
    func page(for tab: TaskTab) -> WebPage {
        if let existing = pages[tab.id] { return existing }
        let page = WebPage(tabID: tab.id) { [weak tab] url, title in
            guard let tab else { return }
            if let url, WebAddress.inTabSchemes.contains(url.scheme ?? ""), url.scheme != "about",
               tab.webURL != url.absoluteString {
                tab.webURL = url.absoluteString
            }
            if let title, !title.isEmpty, tab.title != title { tab.title = title }
        }
        pages[tab.id] = page
        if let url = tab.webURL.flatMap(URL.init(string:)) { page.load(url) }
        return page
    }

    func existingPage(for tabID: UUID) -> WebPage? {
        pages[tabID]
    }

    /// Shows `url` in the tab: now when its page exists, else when it is first shown.
    func load(_ url: URL, in tab: TaskTab) {
        tab.webURL = url.absoluteString
        pages[tab.id]?.load(url)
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
final class WebPage {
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
    @ObservationIgnored private let delegate: WebPageDelegate
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var failedURL: URL?
    @ObservationIgnored private let didChange: (URL?, String?) -> Void

    init(tabID: UUID, didChange: @escaping (URL?, String?) -> Void) {
        self.tabID = tabID
        self.didChange = didChange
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
        delegate = WebPageDelegate()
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
        let urlChanged = view.url != url
        let titleChanged = view.title != title
        if urlChanged { url = view.url }
        if titleChanged { title = view.title }
        if view.canGoBack != canGoBack { canGoBack = view.canGoBack }
        if view.canGoForward != canGoForward { canGoForward = view.canGoForward }
        if view.isLoading != isLoading { isLoading = view.isLoading }
        if view.estimatedProgress != estimatedProgress { estimatedProgress = view.estimatedProgress }
        if urlChanged || titleChanged { didChange(url, title) }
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

    fileprivate func setError(_ message: String?, failing failed: URL? = nil) {
        if loadError != message { loadError = message }
        failedURL = message == nil ? nil : failed
    }

    fileprivate func didFail(_ error: any Error) {
        let error = error as NSError
        // A navigation the user or a policy replaced isn't a failure.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == WKErrorDomain, error.code == 102 { return }
        setError(error.localizedDescription, failing: error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? url)
    }
}

/// `WKWebView`'s delegates, apart from `WebPage` so the page stays a plain
/// observable class.
@MainActor
private final class WebPageDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var page: WebPage?

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.allow)
            return
        }
        if WebAddress.inTabSchemes.contains(scheme) {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        // A frame can't launch an app on its own; only the page or a click can.
        if navigationAction.targetFrame?.isMainFrame != false || navigationAction.navigationType == .linkActivated {
            NSWorkspace.shared.open(url)
        }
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
        if let url = navigationAction.request.url, ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        }
        return nil
    }
}
