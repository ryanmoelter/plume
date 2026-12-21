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
    /// What a tab not shown yet should load, whole. `TaskTab.webURL` leaves
    /// out what may be secret.
    private var requestedURLs: [UUID: URL] = [:]

    /// Has `tab`, which has no page yet, load `url` when it is first shown.
    func request(_ url: URL, for tab: TaskTab) {
        requestedURLs[tab.id] = url
        tab.webURL = WebAddress.savedURL(for: url, isProvisional: false)?.absoluteString
    }

    /// Where every tab's running downloads are being written.
    var downloadingFiles: Set<URL> {
        pages.values.reduce(into: []) { $0.formUnion($1.downloadingFiles) }
    }

    func requestedURL(for tabID: UUID) -> URL? {
        requestedURLs[tabID]
    }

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
        if let url = requestedURLs.removeValue(forKey: tab.id) ?? tab.webURL.flatMap(URL.init(string:)) { page.load(url) }
        return page
    }

    /// Loads every tab on claude.ai again, after its sign-in changed.
    func reloadClaudePages() {
        for page in pages.values where page.wantsClaudeSignIn { page.reloadAfterSignInChange() }
    }

    func existingPage(for tabID: UUID) -> WebTabPage? {
        pages[tabID]
    }

    func forget(tabID: UUID) {
        requestedURLs[tabID] = nil
        pages.removeValue(forKey: tabID)?.close()
    }
}

/// A web tab's live page. It owns the tab's `WKWebView`, created once and
/// handed back on every mount, and mirrors the view's state for SwiftUI,
/// writing each value only when it changes.
@MainActor
@Observable
final class WebTabPage {
    let tabID: UUID
    /// The view's URL, which names a navigation's destination as soon as it
    /// starts. Only internal state reads it; the user sees `displayedURL`.
    private(set) var url: URL?
    /// The page the tab actually shows: set when a navigation commits, and
    /// when the page changes its URL without one once nothing is loading. A
    /// page can start a navigation to any site that never answers, so the
    /// address bar never names a page before it commits.
    private(set) var displayedURL: URL?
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
    /// The latest download to start, running or ended.
    private(set) var lastDownload: WebDownload?
    /// Whether the bar shows `lastDownload`: while it runs, and for a few
    /// seconds after it ends.
    private(set) var showsDownloadNotice = false
    /// What the page asked for that waits on the user's answer.
    private(set) var pendingRequest: WebPendingRequest?
    /// The page's `alert`, `confirm` or `prompt` waiting on the user.
    private(set) var pendingDialog: WebDialog?
    /// Bumped to ask the dialog to take focus.
    private(set) var dialogFocusRequest = 0
    /// The URL the tab was last told to load, which a redirect (to sign in,
    /// say) may never save, so opening it again still finds this tab.
    @ObservationIgnored private(set) var openedURL: URL?

    /// The claude.ai page the shown page is, or is a sign-in for.
    @ObservationIgnored private var claudeDestination: URL?
    /// The same for the navigation under way, which may never commit.
    @ObservationIgnored private var provisionalClaudeDestination: URL?

    @ObservationIgnored let webView: WebTabWebView
    @ObservationIgnored private var answerPending: ((Bool) -> Void)?
    @ObservationIgnored private var dialogAnswer: ((String?) -> Void)?
    /// The web view stays transparent until its first page paints, so the
    /// pane shows the window background rather than WebKit's white.
    @ObservationIgnored private var hasRevealedWebView = false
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
    /// Until a navigation commits, the view's URL names only a page that may
    /// never show, even once loading stops.
    @ObservationIgnored private var hasCommitted = false
    /// A load held until the saved cookies are back.
    @ObservationIgnored private var waitingLoad: Task<Void, Never>?
    @ObservationIgnored private var lastCrash: Date?
    @ObservationIgnored private let didSaveURL: (URL) -> Void
    @ObservationIgnored private let didChangeTitle: (String) -> Void

    init(tabID: UUID, didSaveURL: @escaping (URL) -> Void, didChangeTitle: @escaping (String) -> Void) {
        self.tabID = tabID
        self.didSaveURL = didSaveURL
        self.didChangeTitle = didChangeTitle
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WebCookieJar.shared.dataStore
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        webView = WebTabWebView(frame: .zero, configuration: configuration)
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.alphaValue = 0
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
        var mayHaveSettled = false
        if view.url != url {
            url = view.url
            mayHaveSettled = true
        }
        if titleChanged { title = view.title }
        if view.canGoBack != canGoBack { canGoBack = view.canGoBack }
        if view.canGoForward != canGoForward { canGoForward = view.canGoForward }
        if view.isLoading != isLoading {
            isLoading = view.isLoading
            if !isLoading { mayHaveSettled = true }
        }
        // A same-document load (a fragment) reports no navigation, so
        // nothing else would ever clear the flag `load` set.
        if !view.isLoading, hasProvisionalNavigation {
            hasProvisionalNavigation = false
            mayHaveSettled = true
        }
        // WebKit changes the URL before it reports the navigation that
        // changed it, so decide once that report has arrived.
        if mayHaveSettled { Task { @MainActor [weak self] in self?.saveSameDocumentURL() } }
        if view.estimatedProgress != estimatedProgress { estimatedProgress = view.estimatedProgress }
        if titleChanged, let title { didChangeTitle(title) }
    }

    /// Shows and saves the URL a page reached without a new navigation, like
    /// a single-page app's `pushState`.
    private func saveSameDocumentURL() {
        guard hasCommitted,
              let settled = Self.settledURL(
                  webView.url, isLoading: webView.isLoading, hasProvisionalNavigation: hasProvisionalNavigation
              )
        else { return }
        if displayedURL != settled { displayedURL = settled }
        claudeDestination = Self.claudeDestination(claudeDestination, headingTo: settled)
        if let saved = WebAddress.savedURL(for: settled, isProvisional: false) { didSaveURL(saved) }
    }

    /// Back, Forward and a swipe change the view's URL, and start it loading,
    /// before WebKit reports their navigation, so a URL counts only once the
    /// view stops loading. A navigation that failed has put the view's URL
    /// back by then; one that committed showed and saved itself.
    nonisolated static func settledURL(_ url: URL?, isLoading: Bool, hasProvisionalNavigation: Bool) -> URL? {
        isLoading || hasProvisionalNavigation ? nil : url
    }

    func load(_ url: URL) {
        openedURL = url
        start(url)
    }

    private func start(_ url: URL) {
        answerDialog(nil)
        setError(nil)
        // The view's URL changes before WebKit reports the navigation.
        hasProvisionalNavigation = true
        provisionalClaudeDestination = Self.claudeDestination(nil, headingTo: url)
        waitingLoad?.cancel()
        guard !WebCookieJar.shared.isRestored else {
            webView.load(URLRequest(url: url))
            return
        }
        self.url = url
        waitingLoad = Task { [weak self] in
            await WebCookieJar.shared.restore()
            guard !Task.isCancelled else { return }
            self?.webView.load(URLRequest(url: url))
        }
    }

    /// Whether to offer the browser's Claude sign-in: on claude.ai, or on
    /// the way to it through a sign-in page.
    var wantsClaudeSignIn: Bool {
        guard let displayedURL else { return false }
        return WebAddress.isClaude(displayedURL)
            || WebAddress.isSignIn(displayedURL) && claudeDestination != nil
    }

    func headed(to url: URL) {
        // A redirect continues the navigation under way; anything else starts from the shown page.
        let previous = hasProvisionalNavigation ? provisionalClaudeDestination : claudeDestination
        provisionalClaudeDestination = Self.claudeDestination(previous, headingTo: url)
    }

    /// A sign-in page is only on the way, so it keeps the destination.
    nonisolated static func claudeDestination(_ previous: URL?, headingTo url: URL) -> URL? {
        if WebAddress.isSignIn(url), let previous { return previous }
        return WebAddress.isClaude(url) ? url : nil
    }

    /// The page to load once the sign-in is there, or nil to reload this one.
    var destinationAfterSignIn: URL? {
        guard let displayedURL, WebAddress.isSignIn(displayedURL) else { return nil }
        return claudeDestination
    }

    func reloadAfterSignInChange() {
        if let destinationAfterSignIn {
            start(destinationAfterSignIn)
        } else {
            // `reload` would retry a failed load rather than the page shown.
            answerPendingRequest(allow: false)
            answerDialog(nil)
            setError(nil)
            webView.reload()
        }
    }

    /// Whether the last load failed or stopped before showing its page, so
    /// opening the same URL again should load it again.
    var needsReload: Bool {
        !isLoading && !hasProvisionalNavigation && pendingRequest == nil && (loadError != nil || !hasCommitted)
    }

    private func cancelWaitingLoad() {
        guard let waitingLoad else { return }
        waitingLoad.cancel()
        self.waitingLoad = nil
        if !webView.isLoading { hasProvisionalNavigation = false }
    }

    var navigationState: WebNavigationState {
        WebNavigationState(
            hasPage: url != nil,
            isLoading: isLoading,
            hasError: loadError != nil,
            isWaitingOnRequest: pendingRequest?.kind == .download,
            canGoBack: canGoBack,
            canGoForward: canGoForward
        )
    }

    func goBack() {
        answerDialog(nil)
        webView.goBack()
    }

    func goForward() {
        answerDialog(nil)
        webView.goForward()
    }

    func reloadOrStop() {
        if navigationState.showsLoading { stop() } else { reload() }
    }

    func stop() {
        cancelWaitingLoad()
        webView.stopLoading()
        answerPendingRequest(allow: false)
    }

    /// Ignores any request first, since a held download decision would
    /// otherwise outlive the page it came from.
    func reload() {
        answerPendingRequest(allow: false)
        tryAgain()
    }

    /// Loads the page that failed, which may never have committed, else reloads.
    func tryAgain() {
        answerDialog(nil)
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

    func focusDialog() {
        wantsFocusInWindow = false
        dialogFocusRequest += 1
    }

    func cancelPendingFocus() {
        wantsFocusInWindow = false
    }

    private func webViewMovedToWindow() {
        if wantsFocusInWindow { focusPage() }
    }

    /// Answers the request the user saw. A page can replace it before the
    /// bar redraws, and the click must not approve the new one.
    func answerPendingRequest(_ id: UUID, allow: Bool) {
        guard pendingRequest?.id == id else { return }
        answerPendingRequest(allow: allow)
    }

    /// Allows or ignores what the page asked for.
    func answerPendingRequest(allow: Bool) {
        let answer = answerPending
        answerPending = nil
        pendingNavigation = nil
        if pendingRequest != nil { pendingRequest = nil }
        answer?(allow)
    }

    /// Answers the page's dialog: `text` for OK, which an alert and a
    /// confirm ignore, or nil for Cancel.
    func answerDialog(_ text: String?) {
        let answer = dialogAnswer
        dialogAnswer = nil
        if pendingDialog != nil { pendingDialog = nil }
        answer?(text)
    }

    var downloadingFiles: Set<URL> { delegate.downloadingFiles }

    func dismissDownloadNotice(_ id: UUID) {
        guard let lastDownload, lastDownload.id == id, !lastDownload.isRunning, showsDownloadNotice else { return }
        showsDownloadNotice = false
    }

    func close() {
        cancelWaitingLoad()
        answerPendingRequest(allow: false)
        answerDialog(nil)
        delegate.dismissPanels()
        observations.forEach { $0.invalidate() }
        observations = []
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    fileprivate func startedProvisionalNavigation() {
        hasProvisionalNavigation = true
        answerDialog(nil)
        setError(nil)
    }

    /// Shows `dialog` until the user answers. `answer` runs exactly once; a
    /// dialog arriving while another shows is cancelled at once.
    func present(_ dialog: WebDialog, answer: @escaping (String?) -> Void) {
        guard pendingDialog == nil else { return answer(nil) }
        dialogAnswer = answer
        pendingDialog = dialog
    }

    /// Shows `request` until the user answers, replacing, and ignoring, any
    /// request still waiting. `answer` runs exactly once.
    func ask(
        _ request: WebPendingRequest, holding navigation: WKNavigation? = nil, answer: @escaping (Bool) -> Void
    ) {
        let repeats = pendingRequest?.isRepeated(by: request) ?? false
        let previous = answerPending
        answerPending = answer
        pendingNavigation = navigation
        // A page asking again keeps the bar still rather than replaying it.
        if !repeats { pendingRequest = request }
        previous?(false)
    }

    fileprivate func committed(_ url: URL) {
        hasProvisionalNavigation = false
        hasCommitted = true
        claudeDestination = Self.claudeDestination(provisionalClaudeDestination, headingTo: url)
        if displayedURL != url { displayedURL = url }
        // A request belongs to the page that made it.
        answerPendingRequest(allow: false)
        if let saved = WebAddress.savedURL(for: url, isProvisional: false) { didSaveURL(saved) }
        if !hasRevealedWebView { revealAfterFirstPaint() }
    }

    /// WebKit reports no first paint, so a frame after commit stands in for
    /// one, with a timeout in case the page never draws a frame.
    private func revealAfterFirstPaint() {
        webView.callAsyncJavaScript(Self.nextFrameScript, arguments: [:], in: nil, in: .defaultClient) { [weak self] _ in
            Task { @MainActor in self?.revealWebView() }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.revealWebView()
        }
    }

    private static let nextFrameScript =
        "await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))"

    private func revealWebView() {
        guard !hasRevealedWebView else { return }
        hasRevealedWebView = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            webView.animator().alphaValue = 1
        }
    }

    fileprivate func navigationBecameDownload() {
        hasProvisionalNavigation = false
    }

    fileprivate func startedDownload(_ download: WebDownload) {
        lastDownload = download
        if !showsDownloadNotice { showsDownloadNotice = true }
    }

    fileprivate func updateDownload(_ download: WebDownload) {
        let shown = WebDownload.shown(current: lastDownload, update: download)
        guard shown != lastDownload else { return }
        lastDownload = shown
        if !showsDownloadNotice { showsDownloadNotice = true }
    }

    /// Reloads once, but a page that crashes again within the window shows
    /// a failure instead, so a crashing page can't reload forever.
    fileprivate func webContentProcessTerminated() {
        hasProvisionalNavigation = false
        answerDialog(nil)
        let now = Date.now
        defer { lastCrash = now }
        if Self.reloadsAfterCrash(previousCrash: lastCrash, now: now) {
            webView.reload()
        } else {
            setError("The page quit unexpectedly.", failing: url)
        }
    }

    /// A download request held on a navigation that ended can never
    /// download. Before macOS 27 WebKit names no held navigation, so no
    /// failure is known to be its, and Stop or the next commit clears it.
    nonisolated static func failureEndsRequest(holding held: AnyObject?, failed: AnyObject?) -> Bool {
        guard let held else { return false }
        return held === failed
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
        if pendingRequest?.kind == .download, Self.failureEndsRequest(holding: pendingNavigation, failed: navigation) {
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
    private var downloads: [ObjectIdentifier: RunningDownload] = [:]
    var downloadingFiles: Set<URL> { Set(downloads.values.map(\.file.standardizedFileURL)) }
    private var navigationGestures = WebNavigationGestures()
    private var gesturelessRequests = WebGesturelessRequests()

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Downloads whose file name is still being chosen.
    private var choosingDestination: Set<ObjectIdentifier> = []

    private struct RunningDownload {
        let id: UUID
        let file: URL
        let progress: NSKeyValueObservation
    }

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
            decideDownload(
                WebAddress.downloadPolicy(userActivated: userActivated), named: Self.fileName(in: url), from: url, in: webView
            ) {
                decisionHandler($0 ? .download : .cancel)
            }
            return
        }
        switch policy {
        case .allowInTab:
            if navigationAction.targetFrame?.isMainFrame == true {
                page?.headed(to: url)
                navigationGestures.record(activeGesture(in: webView), for: Self.mainFrameNavigation(of: navigationAction))
            }
            decisionHandler(.allow)
        case .askToOpen:
            decisionHandler(.cancel)
            askToOpen(url, in: webView, userActivated: activeGesture(in: webView) != nil)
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
    private func askToOpen(_ url: URL, in webView: WKWebView, userActivated: Bool) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url),
              admitsRequest(in: webView, userActivated: userActivated)
        else { return }
        var name = FileManager.default.displayName(atPath: app.path)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        let request = WebPendingRequest(kind: .openApp, name: name, target: WebAddress.requestTarget(for: url), url: url)
        page?.ask(request) { allow in
            if allow { WebAddress.openExternally(url) }
        }
    }

    private func admitsRequest(in webView: WKWebView, userActivated: Bool) -> Bool {
        let latest = (webView as? WebTabWebView)?.gesture.latest ?? 0
        return gesturelessRequests.admit(userActivated: userActivated, latestGesture: latest)
    }

    /// An ask to download only ever comes without a gesture.
    private func decideDownload(
        _ policy: WebAddress.ResponsePolicy, named name: String?, from url: URL?, holding navigation: WKNavigation? = nil,
        in webView: WKWebView, decide: @escaping (Bool) -> Void
    ) {
        switch policy {
        case .download:
            decide(true)
        case .askToDownload:
            guard let page, admitsRequest(in: webView, userActivated: false) else { return decide(false) }
            page.ask(WebPendingRequest(kind: .download, name: name, url: url), holding: navigation, answer: decide)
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
            decideDownload(
                policy, named: navigationResponse.response.suggestedFilename, from: navigationResponse.response.url,
                holding: navigation, in: webView
            ) {
                decisionHandler($0 ? .download : .cancel)
            }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        gesturelessRequests.pageNavigated()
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
        let userActivated = spendGesture(in: webView)
        switch WebAddress.newWindowPolicy(for: url, userActivated: userActivated) {
        case .openExternally: WebAddress.openExternally(url)
        case .askToOpen: askToOpen(url, in: webView, userActivated: userActivated)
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

    /// `alert`, `confirm` and `prompt` show over the page, so the rest of
    /// the window stays usable, and only on a tab on screen.
    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        guard panelWindow(for: webView) != nil, let page else { return completionHandler() }
        page.present(Self.dialog(.alert, message: message, from: frame)) { _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        guard panelWindow(for: webView) != nil, let page else { return completionHandler(false) }
        page.present(Self.dialog(.confirm, message: message, from: frame)) { completionHandler($0 != nil) }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        guard panelWindow(for: webView) != nil, let page else { return completionHandler(nil) }
        page.present(Self.dialog(.prompt, message: prompt, defaultText: defaultText, from: frame), answer: completionHandler)
    }

    private static func dialog(
        _ kind: WebDialog.Kind, message: String, defaultText: String? = nil, from frame: WKFrameInfo
    ) -> WebDialog {
        WebDialog(kind: kind, host: frame.securityOrigin.host, message: message, defaultText: defaultText ?? "")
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
        let key = ObjectIdentifier(download)
        choosingDestination.insert(key)
        Task {
            let file = await Self.unusedDestination(suggested: suggestedFilename)
            // The download can fail while its name is being chosen.
            guard choosingDestination.remove(key) != nil else { return completionHandler(nil) }
            start(download, writingTo: file)
            completionHandler(file)
        }
    }

    /// Checks the disk off the main actor, and again if another download
    /// took the name meanwhile.
    private static func unusedDestination(suggested: String) async -> URL {
        while true {
            let reserved = WebTabStore.shared.downloadingFiles
            let file = await Task.detached {
                WebDownloads.destination(suggested: suggested, in: WebDownloads.folder, reserved: reserved) {
                    FileManager.default.fileExists(atPath: $0.path)
                }
            }.value
            if !WebTabStore.shared.downloadingFiles.contains(file.standardizedFileURL) { return file }
        }
    }

    private func start(_ download: WKDownload, writingTo file: URL) {
        let id = UUID()
        let name = file.lastPathComponent
        let progress = download.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let fraction = WebDownload.fraction(completed: progress.completedUnitCount, total: progress.totalUnitCount)
            Task { @MainActor in
                self?.page?.updateDownload(WebDownload(id: id, name: name, state: .running(fraction: fraction)))
            }
        }
        downloads[ObjectIdentifier(download)] = RunningDownload(id: id, file: file, progress: progress)
        page?.startedDownload(WebDownload(id: id, name: name, state: .running(fraction: nil)))
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let running = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        running.progress.invalidate()
        let file = running.file
        let source = download.originalRequest?.url
        let origin = download.webView?.url
        Task { [weak self] in
            await Task.detached { WebDownloads.quarantine(file, source: source, origin: origin) }.value
            self?.page?.updateDownload(WebDownload(id: running.id, name: file.lastPathComponent, state: .finished(file)))
        }
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        choosingDestination.remove(ObjectIdentifier(download))
        let running = downloads.removeValue(forKey: ObjectIdentifier(download))
        running?.progress.invalidate()
        let name = running?.file.lastPathComponent ?? download.originalRequest?.url?.lastPathComponent ?? ""
        page?.updateDownload(WebDownload(id: running?.id ?? UUID(), name: name, state: .failed))
    }
}
