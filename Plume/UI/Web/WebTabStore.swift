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
    /// The URL the tab was last told to load, which a redirect (to sign in,
    /// say) may never save, so opening it again still finds this tab.
    @ObservationIgnored private(set) var openedURL: URL?

    @ObservationIgnored let webView: WebTabWebView
    @ObservationIgnored private var answerPending: ((Bool) -> Void)?
    /// The held navigation a download request decides, when WebKit names it.
    @ObservationIgnored private var pendingNavigation: WKNavigation?
    /// A focus claim made before the web view was in a window.
    @ObservationIgnored private var wantsFocusInWindow = false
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
        webView.didMoveToWindow = { [weak self] in self?.webViewMovedToWindow() }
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
        // A same-document load (a fragment) reports no navigation, so
        // nothing else would ever clear the flag `load` set.
        if !view.isLoading, hasProvisionalNavigation {
            hasProvisionalNavigation = false
            Task { @MainActor [weak self] in self?.saveSameDocumentURL() }
        }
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
        openedURL = url
        start(url)
    }

    private func start(_ url: URL) {
        setError(nil)
        // The view's URL changes before WebKit reports the navigation.
        hasProvisionalNavigation = true
        webView.load(URLRequest(url: url))
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }

    func reloadOrStop() {
        if isLoading {
            webView.stopLoading()
            answerPendingRequest(allow: false)
        } else {
            tryAgain()
        }
    }

    /// Loads the page that failed, which may never have committed, else reloads.
    func tryAgain() {
        lastCrash = nil
        if loadError != nil, let failedURL {
            start(failedURL)
        } else if webView.url == nil, let url {
            start(url)
        } else {
            setError(nil)
            webView.reload()
        }
    }

    func focusAddressField() {
        wantsFocusInWindow = false
        addressFocusRequest += 1
    }

    func focusPage() {
        guard let window = webView.window else {
            wantsFocusInWindow = true
            return
        }
        wantsFocusInWindow = false
        window.makeFirstResponder(webView)
    }

    func cancelPendingFocus() {
        wantsFocusInWindow = false
    }

    private func webViewMovedToWindow() {
        if wantsFocusInWindow { focusPage() }
    }

    /// Allows or ignores what the page asked for.
    func answerPendingRequest(allow: Bool) {
        let answer = answerPending
        answerPending = nil
        pendingNavigation = nil
        if pendingRequest != nil { pendingRequest = nil }
        answer?(allow)
    }

    func close() {
        answerPendingRequest(allow: false)
        delegate.dismissPanels()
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
    fileprivate func ask(
        _ request: WebPendingRequest, holding navigation: WKNavigation? = nil, answer: @escaping (Bool) -> Void
    ) {
        let repeats = pendingRequest.map { $0.kind == request.kind && $0.name == request.name } ?? false
        let previous = answerPending
        answerPending = answer
        pendingNavigation = navigation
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

    fileprivate func didFail(_ navigation: WKNavigation?, error: any Error) {
        hasProvisionalNavigation = false
        // A download request waiting on a navigation that ended can never
        // download.
        if pendingRequest?.kind == .download, pendingNavigation == nil || pendingNavigation === navigation {
            answerPendingRequest(allow: false)
        }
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

    /// The sheets showing for the page, each with what dismisses it unanswered.
    private var panels: [ObjectIdentifier: (window: NSWindow, sheet: NSWindow)] = [:]

    private func activeGesture(in webView: WKWebView) -> WebUserGesture.ID? {
        (webView as? WebTabWebView)?.gesture.active(now: now)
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
                navigationGestures.record(activeGesture(in: webView), for: Self.mainFrameNavigation(of: navigationAction))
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

    private func decideDownload(
        _ policy: WebAddress.ResponsePolicy, named name: String?, holding navigation: WKNavigation? = nil,
        decide: @escaping (Bool) -> Void
    ) {
        switch policy {
        case .download:
            decide(true)
        case .askToDownload:
            guard let page else { return decide(false) }
            page.ask(WebPendingRequest(kind: .download, name: name), holding: navigation, answer: decide)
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
        let navigation = Self.mainFrameNavigation(of: navigationResponse)
        let tabWebView = webView as? WebTabWebView
        let gesture = navigationGestures.gesture(for: navigation).flatMap { id in
            tabWebView?.gesture.isSpent(id) == false ? id : nil
        }
        let policy = WebAddress.responsePolicy(
            isMainFrame: navigationResponse.isForMainFrame,
            canShowMIMEType: navigationResponse.canShowMIMEType,
            isAttachment: disposition.hasPrefix("attachment"),
            beganWithGesture: gesture != nil
        )
        // One gesture downloads at most one file, however many navigations
        // it began.
        if policy == .download, let gesture { _ = tabWebView?.gesture.spend(gesture) }
        switch policy {
        case .allow:
            decisionHandler(.allow)
        case .cancel:
            decisionHandler(.cancel)
        case .download, .askToDownload:
            decideDownload(policy, named: navigationResponse.response.suggestedFilename, holding: navigation) {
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
        page?.didFail(navigation, error: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        page?.didFail(navigation, error: error)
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

    // MARK: Panels

    /// A file input's chooser. Like every panel, it shows as a sheet only on
    /// a tab on screen, and answers at once otherwise.
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor ([URL]?) -> Void
    ) {
        guard let window = panelWindow(for: webView) else { return completionHandler(nil) }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        track(panel, on: window)
        panel.beginSheetModal(for: window) { [weak self] response in
            self?.untrack(panel)
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        guard let window = panelWindow(for: webView) else { return completionHandler() }
        let alert = Self.alert(message, from: frame, buttons: ["OK"])
        show(alert, on: window) { _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        guard let window = panelWindow(for: webView) else { return completionHandler(false) }
        let alert = Self.alert(message, from: frame, buttons: ["OK", "Cancel"])
        show(alert, on: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        guard let window = panelWindow(for: webView) else { return completionHandler(nil) }
        let alert = Self.alert(prompt, from: frame, buttons: ["OK", "Cancel"])
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        show(alert, on: window) { completionHandler($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
    }

    /// Ends every sheet the page is showing, each answering as if cancelled.
    func dismissPanels() {
        for (window, sheet) in panels.values { window.endSheet(sheet, returnCode: .cancel) }
        panels = [:]
    }

    private func panelWindow(for webView: WKWebView) -> NSWindow? {
        guard let window = webView.window, window.isVisible, !webView.isHiddenOrHasHiddenAncestor else { return nil }
        return window
    }

    private static func alert(_ message: String, from frame: WKFrameInfo, buttons: [String]) -> NSAlert {
        let alert = NSAlert()
        let host = frame.securityOrigin.host
        alert.messageText = host.isEmpty ? "This page says:" : "\(host) says:"
        alert.informativeText = message
        for title in buttons { alert.addButton(withTitle: title) }
        return alert
    }

    private func show(_ alert: NSAlert, on window: NSWindow, answer: @escaping (NSApplication.ModalResponse) -> Void) {
        track(alert.window, on: window)
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.untrack(alert.window)
            answer(response)
        }
    }

    private func track(_ sheet: NSWindow, on window: NSWindow) {
        panels[ObjectIdentifier(sheet)] = (window, sheet)
    }

    private func untrack(_ sheet: NSWindow) {
        panels[ObjectIdentifier(sheet)] = nil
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
