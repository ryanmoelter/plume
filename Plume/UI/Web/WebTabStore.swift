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
            didSaveURL: { [weak tab] url in
                guard let tab, tab.webURL != url.absoluteString else { return }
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
    private(set) var lastDownload: WebDownload?
    /// Whether the bar shows `lastDownload`, for a few seconds after it ends.
    private(set) var showsDownloadNotice = false
    /// What the page asked for that waits on the user's answer.
    private(set) var pendingRequest: WebPendingRequest?

    @ObservationIgnored let webView: WebTabWebView
    @ObservationIgnored private var answerPending: ((Bool) -> Void)?
    @ObservationIgnored private let delegate: WebTabPageDelegate
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var failedURL: URL?
    /// Set from a load's start until it commits or fails, while the view's
    /// URL names a page that may never show.
    @ObservationIgnored private var hasProvisionalNavigation = false
    @ObservationIgnored private var lastCrash: Date?
    @ObservationIgnored private var downloadNoticeDismissal: Task<Void, Never>?
    @ObservationIgnored private let didSaveURL: (URL) -> Void
    @ObservationIgnored private let didChangeTitle: (String) -> Void

    init(tabID: UUID, didSaveURL: @escaping (URL) -> Void, didChangeTitle: @escaping (String) -> Void) {
        self.tabID = tabID
        self.didSaveURL = didSaveURL
        self.didChangeTitle = didChangeTitle
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.dataStore
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Google refuses sign-in from a user agent that names no browser.
        configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        webView = WebTabWebView(frame: .zero, configuration: configuration)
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
        func onChange<Value>(_ keyPath: KeyPath<WebTabWebView, Value>) -> NSKeyValueObservation {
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
        if view.url != url {
            url = view.url
            // WebKit changes the URL before it reports the navigation that
            // changed it, so decide once that report has arrived.
            Task { @MainActor [weak self] in self?.saveSameDocumentURL() }
        }
        if titleChanged { title = view.title }
        if view.canGoBack != canGoBack { canGoBack = view.canGoBack }
        if view.canGoForward != canGoForward { canGoForward = view.canGoForward }
        if view.isLoading != isLoading { isLoading = view.isLoading }
        if view.estimatedProgress != estimatedProgress { estimatedProgress = view.estimatedProgress }
        if titleChanged, let title { didChangeTitle(title) }
    }

    /// Saves the URL a page reached without a new navigation, like a
    /// single-page app's `pushState`.
    private func saveSameDocumentURL() {
        if let saved = WebAddress.savedURL(for: webView.url, isProvisional: hasProvisionalNavigation) {
            didSaveURL(saved)
        }
    }

    func load(_ url: URL) {
        setError(nil)
        hasProvisionalNavigation = true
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
        lastCrash = nil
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

    /// Allows or ignores what the page asked for.
    func answerPendingRequest(allow: Bool) {
        let answer = answerPending
        answerPending = nil
        pendingRequest = nil
        answer?(allow)
    }

    func close() {
        answerPendingRequest(allow: false)
        downloadNoticeDismissal?.cancel()
        observations.forEach { $0.invalidate() }
        observations = []
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    fileprivate func startedProvisionalNavigation() {
        hasProvisionalNavigation = true
        setError(nil)
    }

    /// Shows `request` until the user answers, replacing, and ignoring, any
    /// request still waiting. `answer` runs exactly once.
    fileprivate func ask(_ request: WebPendingRequest, answer: @escaping (Bool) -> Void) {
        let repeats = pendingRequest.map { $0.kind == request.kind && $0.name == request.name } ?? false
        let previous = answerPending
        answerPending = answer
        // A page asking again keeps the bar still rather than replaying it.
        if !repeats { pendingRequest = request }
        previous?(false)
    }

    fileprivate func committed(_ url: URL) {
        hasProvisionalNavigation = false
        // A request belongs to the page that made it.
        answerPendingRequest(allow: false)
        if let saved = WebAddress.savedURL(for: url, isProvisional: false) { didSaveURL(saved) }
    }

    fileprivate func navigationBecameDownload() {
        hasProvisionalNavigation = false
    }

    fileprivate func finishedDownload(_ download: WebDownload) {
        lastDownload = download
        showsDownloadNotice = true
        downloadNoticeDismissal?.cancel()
        downloadNoticeDismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.showsDownloadNotice = false
        }
    }

    /// Reloads once, but a page that crashes again within the window shows
    /// a failure instead, so a crashing page can't reload forever.
    fileprivate func webContentProcessTerminated() {
        hasProvisionalNavigation = false
        let now = Date.now
        defer { lastCrash = now }
        if Self.reloadsAfterCrash(previousCrash: lastCrash, now: now) {
            webView.reload()
        } else {
            setError("The page quit unexpectedly.", failing: url)
        }
    }

    nonisolated static func reloadsAfterCrash(previousCrash: Date?, now: Date) -> Bool {
        guard let previousCrash else { return true }
        return now.timeIntervalSince(previousCrash) >= 10
    }

    fileprivate func setError(_ message: String?, failing failed: URL? = nil) {
        if loadError != message { loadError = message }
        failedURL = message == nil ? nil : failed
    }

    fileprivate func didFail(_ error: any Error) {
        hasProvisionalNavigation = false
        let error = error as NSError
        // A navigation the user or a policy replaced isn't a failure, and
        // neither is media a plug-in plays in the main frame (204).
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", [102, 204].contains(error.code) { return }
        setError(error.localizedDescription, failing: error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? url)
    }
}

/// `WKWebView`'s delegates, apart from `WebTabPage` so the page stays a plain
/// observable class.
@MainActor
private final class WebTabPageDelegate: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    weak var page: WebTabPage?
    private var downloads: [ObjectIdentifier: URL] = [:]
    private var navigationGestures = WebNavigationGestures()

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func gestureIsActive(in webView: WKWebView) -> Bool {
        (webView as? WebTabWebView)?.gesture.isActive(now: now) ?? false
    }

    private func spendGesture(in webView: WKWebView) -> Bool {
        (webView as? WebTabWebView)?.gesture.spend(now: now) ?? false
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let policy = WebAddress.policy(for: url)
        if navigationAction.shouldPerformDownload, policy == .allowInTab {
            let userActivated = spendGesture(in: webView)
            decideDownload(WebAddress.downloadPolicy(userActivated: userActivated), named: Self.fileName(in: url)) {
                decisionHandler($0 ? .download : .cancel)
            }
            return
        }
        switch policy {
        case .allowInTab:
            if navigationAction.targetFrame?.isMainFrame == true {
                navigationGestures.record(gestureIsActive(in: webView), for: Self.mainFrameNavigation(of: navigationAction))
            }
            decisionHandler(.allow)
        case .askToOpen:
            decisionHandler(.cancel)
            askToOpen(url)
        case .cancel, .openExternally:
            decisionHandler(.cancel)
        }
    }

    private static func mainFrameNavigation(of action: WKNavigationAction) -> WKNavigation? {
        if #available(macOS 27, *) { return action.mainFrameNavigation }
        return nil
    }

    private static func mainFrameNavigation(of response: WKNavigationResponse) -> WKNavigation? {
        if #available(macOS 27, *) { return response.mainFrameNavigation }
        return nil
    }

    /// A web URL's file name, the best a download link offers before it starts.
    private static func fileName(in url: URL) -> String? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        let name = url.lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    /// Asks before handing `url` to the app that opens it, and does nothing
    /// when no app does.
    private func askToOpen(_ url: URL) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return }
        var name = FileManager.default.displayName(atPath: app.path)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        page?.ask(WebPendingRequest(kind: .openApp, name: name)) { allow in
            if allow { NSWorkspace.shared.open(url) }
        }
    }

    private func decideDownload(_ policy: WebAddress.ResponsePolicy, named name: String?, decide: @escaping (Bool) -> Void) {
        switch policy {
        case .download:
            decide(true)
        case .askToDownload:
            guard let page else { return decide(false) }
            page.ask(WebPendingRequest(kind: .download, name: name), answer: decide)
        case .allow, .cancel:
            decide(false)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        let response = navigationResponse.response as? HTTPURLResponse
        let disposition = response?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        let policy = WebAddress.responsePolicy(
            isMainFrame: navigationResponse.isForMainFrame,
            canShowMIMEType: navigationResponse.canShowMIMEType,
            isAttachment: disposition.hasPrefix("attachment"),
            beganWithGesture: navigationGestures.beganWithGesture(Self.mainFrameNavigation(of: navigationResponse))
        )
        switch policy {
        case .allow:
            decisionHandler(.allow)
        case .cancel:
            decisionHandler(.cancel)
        case .download, .askToDownload:
            decideDownload(policy, named: navigationResponse.response.suggestedFilename) {
                decisionHandler($0 ? .download : .cancel)
            }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let url = webView.url { page?.committed(url) }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        page?.startedProvisionalNavigation()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        page?.didFail(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        page?.didFail(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        page?.webContentProcessTerminated()
    }

    /// A link asking for a new window opens in the default browser.
    /// `javaScriptCanOpenWindowsAutomatically` is off, so WebKit asks for a
    /// script's window only during a click, but one click can ask many times,
    /// so each click or key press opens at most one.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        switch WebAddress.newWindowPolicy(for: url, userActivated: spendGesture(in: webView)) {
        case .openExternally: NSWorkspace.shared.open(url)
        case .askToOpen: askToOpen(url)
        case .allowInTab, .cancel: break
        }
        return nil
    }

    // MARK: Downloads

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        adopt(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        adopt(download)
    }

    private func adopt(_ download: WKDownload) {
        download.delegate = self
        page?.navigationBecameDownload()
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping @MainActor @Sendable (URL?) -> Void
    ) {
        let running = Set(downloads.values.map(\.standardizedFileURL))
        let file = WebDownloads.destination(suggested: suggestedFilename, in: WebDownloads.folder, reserved: running) {
            FileManager.default.fileExists(atPath: $0.path)
        }
        downloads[ObjectIdentifier(download)] = file
        completionHandler(file)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let file = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        let source = download.originalRequest?.url
        let origin = download.webView?.url
        Task { [weak self] in
            await Task.detached { WebDownloads.quarantine(file, source: source, origin: origin) }.value
            self?.page?.finishedDownload(WebDownload(name: file.lastPathComponent, file: file))
        }
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        let file = downloads.removeValue(forKey: ObjectIdentifier(download))
        let name = file?.lastPathComponent ?? download.originalRequest?.url?.lastPathComponent ?? ""
        page?.finishedDownload(WebDownload(name: name, file: nil))
    }
}
