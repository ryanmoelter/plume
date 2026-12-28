import AppKit
import SwiftUI
import WebKit

/// A web tab: a slim navigation bar over the page. Unmounted while hidden;
/// the page in `WebTabStore` keeps its web view across mounts.
struct WebTabView: View {
    let tab: TaskTab
    let isVisible: Bool
    let isFocused: Bool

    @State private var page: WebTabPage?

    var body: some View {
        Group {
            if let page {
                WebTabPageView(page: page, tab: tab, isVisible: isVisible, isFocused: isFocused)
            } else {
                Color.clear
            }
        }
        .onAppear { page = WebTabStore.shared.page(for: tab) }
    }
}

private struct WebTabPageView: View {
    let page: WebTabPage
    let tab: TaskTab
    let isVisible: Bool
    let isFocused: Bool

    @State private var signIn = WebSignInActions()

    private var label: String { page.tabID.uuidString }

    /// Google refuses to sign in inside a web view, so a signed-out tab
    /// offers the browser's sign-in.
    private var offersSignIn: Bool {
        signIn.canImport && page.wantsClaudeSignIn && WebCookieJar.shared.isSignedInToClaude == false
    }

    var body: some View {
        let state = page.navigationState
        VStack(spacing: 0) {
            // Above the bars that slide out from under it.
            VStack(spacing: 0) {
                WebNavigationBar(page: page, tab: tab, state: state, isVisible: isVisible)
                WebProgressLine(page: page, isLoading: state.showsLoading)
            }
            .zIndex(1)
            if let request = page.pendingRequest {
                WebRequestBar(label: label, request: request) { page.answerPendingRequest(request.id, allow: $0) }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if offersSignIn {
                WebSignInOffer(actions: signIn, label: label)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            ZStack {
                WebViewSlot(page: page)
                if let error = page.loadError {
                    WebLoadFailure(label: label, message: error, tryAgain: page.tryAgain)
                        .transition(.opacity)
                } else if page.url == nil, !page.isLoading {
                    WebBlankPage()
                        .transition(.opacity)
                }
                if page.pendingDialog != nil {
                    // Takes the page's clicks, leaving the bar and other panes usable.
                    Color.black.opacity(0.2)
                        .contentShape(.rect)
                        .onTapGesture(perform: page.focusDialog)
                        .transition(.opacity)
                }
                if let dialog = page.pendingDialog {
                    WebDialogCard(label: label, dialog: dialog, focusRequest: page.dialogFocusRequest, answer: page.answerDialog)
                        .id(dialog.id)
                        .padding(Spacing.l)
                        .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
            .background { WebChromeBackground() }
            .animation(.easeInOut(duration: 0.2), value: page.loadError)
            .animation(.easeInOut(duration: 0.2), value: page.url == nil)
            .animation(.snappy(duration: 0.2), value: page.pendingDialog)
        }
        .animation(.snappy(duration: 0.2), value: page.pendingRequest)
        .animation(.snappy(duration: 0.2), value: offersSignIn)
        .task { await signIn.checkAvailability() }
        .claimsPaneFocus(isVisible: isVisible, isFocused: isFocused) {
            if page.pendingDialog != nil {
                page.focusDialog()
            } else if page.url == nil, tab.webURL == nil {
                page.focusAddressField()
            } else {
                page.focusPage()
            }
        }
        .onChange(of: page.pendingDialog?.id) { old, new in
            guard isFocused else { return }
            if new != nil {
                page.focusDialog()
            } else if old != nil {
                page.focusPage()
            }
        }
        .onChange(of: isFocused) { if !isFocused { page.cancelPendingFocus() } }
        .onDisappear { page.cancelPendingFocus() }
        .modifier(WebPageCommandsPublisher(page: page, isFocused: isFocused))
    }
}

/// Publishes the Tab menu's web commands from the focused pane's web tab.
/// Its own body reads only what the menu shows, so the menu isn't rebuilt
/// for every change the page view redraws for.
private struct WebPageCommandsPublisher: ViewModifier {
    let page: WebTabPage
    let isFocused: Bool

    func body(content: Content) -> some View {
        let state = page.navigationState
        let label = page.tabID.uuidString
        content
            .focusedSceneValue(\.webPageCommands, isFocused ? commands(state) : nil)
            .plumeMenuItem(AccessibilityID.webOpenLocationInvoke, label: label, isPresent: isFocused) { page.focusAddressField() }
            .plumeMenuItem(AccessibilityID.webReloadInvoke, label: label, isPresent: isFocused, isEnabled: state.canReload) { page.reload() }
            .plumeMenuItem(AccessibilityID.webStopInvoke, label: label, isPresent: isFocused, isEnabled: state.canStop) { page.stop() }
            .plumeMenuItem(AccessibilityID.webBackInvoke, label: label, isPresent: isFocused, isEnabled: state.canGoBack) { page.goBack() }
            .plumeMenuItem(AccessibilityID.webForwardInvoke, label: label, isPresent: isFocused, isEnabled: state.canGoForward) {
                page.goForward()
            }
    }

    private func commands(_ state: WebNavigationState) -> WebPageCommands {
        WebPageCommands(
            state: state,
            openLocation: page.focusAddressField,
            reload: page.reload,
            stop: page.stop,
            goBack: page.goBack,
            goForward: page.goForward
        )
    }
}

private struct WebNavigationBar: View {
    let page: WebTabPage
    let tab: TaskTab
    let state: WebNavigationState
    let isVisible: Bool

    @State private var address = ""
    @FocusState private var addressFocused: Bool

    var body: some View {
        HStack(spacing: Spacing.xxxs) {
            barButton("chevron.backward", help: "Back", id: AccessibilityID.webBackButton, action: page.goBack)
                .disabled(!state.canGoBack)
            barButton("chevron.forward", help: "Forward", id: AccessibilityID.webForwardButton, action: page.goForward)
                .disabled(!state.canGoForward)
            barButton(
                state.showsLoading ? "xmark" : "arrow.clockwise",
                help: state.showsLoading ? "Stop" : "Reload",
                id: AccessibilityID.webReloadButton,
                value: state.showsLoading ? "stop" : "reload",
                action: page.reloadOrStop
            )
            .disabled(!state.showsLoading && !state.canReload)
            addressField
                .frame(minWidth: 120)
                .clipped()
                .padding(.horizontal, Spacing.xxs)
            if page.showsDownloadNotice, let download = page.lastDownload {
                // The address field yields first, so a long file name keeps
                // its start and extension.
                WebDownloadNotice(
                    label: tab.id.uuidString, download: download, isVisible: isVisible,
                    dismiss: page.dismissDownloadNotice
                )
                .layoutPriority(1)
                .padding(.trailing, Spacing.xxs)
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
            barButton(
                LinkOpenIcon.symbol, help: "Open in Browser", id: AccessibilityID.webOpenInBrowserButton,
                action: openInBrowser
            )
            .disabled(shownURL == nil)
        }
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, Spacing.xs)
        .background { WebChromeBackground() }
        .animation(.easeInOut(duration: 0.25), value: page.showsDownloadNotice)
        .animation(.easeInOut(duration: 0.25), value: page.lastDownload)
        // Blurring the field resyncs it, so a page changing its URL never
        // replaces what the user is typing.
        .onChange(of: page.displayedURL, initial: true) { if !addressFocused { showCurrentAddress() } }
        .onChange(of: addressFocused) { if !addressFocused { showCurrentAddress() } }
        .onChange(of: page.addressFocusRequest) {
            addressFocused = true
            // Focusing a field already focused keeps its selection, and
            // Open Location always selects the whole address.
            DispatchQueue.main.async {
                if addressFocused { NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil) }
            }
        }
    }

    /// The page the bar names: the one the tab shows, or before it first
    /// commits, the one it saved.
    private var shownURL: URL? {
        page.displayedURL ?? tab.webURL.flatMap(URL.init(string:))
    }

    private var addressField: some View {
        let resting = addressFocused ? nil : WebAddress.restingParts(for: shownURL)
        return TextField("Address", text: $address, prompt: Text("Enter an address"))
            .textFieldStyle(.plain)
            .font(.callout)
            .lineLimit(1)
            // At rest the label draws the address; the field stays beneath
            // it, transparent, so a click still lands in the field.
            .foregroundStyle(resting == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.clear))
            .overlay(alignment: .leading) {
                if let resting {
                    WebRestingAddress(parts: resting)
                        .allowsHitTesting(false)
                }
            }
            .focused($addressFocused)
            .onSubmit(submit)
            .onExitCommand {
                showCurrentAddress()
                page.focusPage()
            }
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xxs)
            .background(.quaternary.opacity(addressFocused ? 0.9 : 0.5), in: .rect(cornerRadius: CornerRadius.medium))
            .overlay {
                RoundedRectangle(cornerRadius: CornerRadius.medium)
                    .strokeBorder(.tint.opacity(addressFocused ? 0.6 : 0), lineWidth: 1)
            }
            .animation(.easeOut(duration: 0.15), value: addressFocused)
            .plumeID(
                AccessibilityID.webAddressField,
                label: tab.id.uuidString,
                value: WebAddress.displayString(for: page.displayedURL),
                setValue: { text in
                    address = text
                    submit()
                }
            )
    }

    private func barButton(
        _ symbol: String, help: String, id: String, value: String? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 24, height: 22)
                .contentShape(.rect)
                .contentTransition(.symbolEffect(.replace))
                // Or a symbol replacing while the pane slides in is drawn
                // where the button was when the replace began.
                .geometryGroup()
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityLabel(help)
        .plumeID(id, label: tab.id.uuidString, value: value, invoke: action)
    }

    private func showCurrentAddress() {
        let current = WebAddress.displayString(for: shownURL)
        if address != current { address = current }
    }

    private func submit() {
        guard let url = WebAddress.url(fromTyped: address) else {
            NSSound.beep()
            return
        }
        page.load(url)
        page.focusPage()
    }

    private func openInBrowser() {
        guard let url = shownURL else { return }
        WebAddress.openExternally(url)
    }
}

/// The address while the user isn't editing it: the registrable domain in
/// full and in the primary color, and the rest secondary, giving way first
/// after the domain and then before it.
private struct WebRestingAddress: View {
    let parts: WebAddressParts

    var body: some View {
        HStack(spacing: 0) {
            Text(parts.subdomain)
                .foregroundStyle(.secondary)
                .truncationMode(.head)
                .layoutPriority(1)
            Text(parts.domain)
                .fixedSize()
                .layoutPriority(2)
            Text(parts.rest)
                .foregroundStyle(.secondary)
                .truncationMode(.tail)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The latest download, shown in the bar while it runs and for a few
/// seconds after it ends. The countdown runs only while the tab is on screen
/// and the pointer is off the notice.
private struct WebDownloadNotice: View {
    let label: String
    let download: WebDownload
    let isVisible: Bool
    let dismiss: (UUID) -> Void

    private struct Countdown: Hashable {
        let id: UUID
        let isRunning: Bool
    }

    @State private var isHovered = false
    /// What a paused countdown had left.
    @State private var paused: (id: UUID, remaining: Duration)?

    var body: some View {
        HStack(spacing: Spacing.xxs) {
            icon
            // The icon carries the state, so a narrow pane spends its width on the name.
            Text(download.state == .failed ? message : download.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentTransition(.opacity)
                .accessibilityLabel(message)
            if download.file != nil {
                Button(action: showInFinder) {
                    Image(systemName: "magnifyingglass")
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .help("Reveal in Finder")
                .accessibilityLabel("Reveal in Finder")
                    .plumeID(AccessibilityID.webDownloadShowInFinderButton, label: label, invoke: showInFinder)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: 280)
        .help(download.file?.path ?? download.name)
        .plumeHover { isHovered = $0 }
        .task(id: Countdown(id: download.id, isRunning: countsDown)) { await countDown() }
        .plumeID(AccessibilityID.webDownloadNotice, label: label, value: value)
    }

    @ViewBuilder private var icon: some View {
        switch download.state {
        case .running(let fraction):
            Group {
                if let fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
            }
            .progressViewStyle(.circular)
            .controlSize(.mini)
            .plumeID(AccessibilityID.webDownloadProgress, label: label, value: fraction.map { String(format: "%.2f", $0) })
        case .finished:
            Image(systemName: "arrow.down.circle")
        case .failed:
            Image(systemName: "exclamationmark.triangle")
        }
    }

    private var message: String {
        switch download.state {
        case .running: "Downloading \(download.name)…"
        case .finished: "Downloaded \(download.name)"
        case .failed: "Download failed"
        }
    }

    private var value: String {
        switch download.state {
        case .running: "downloading"
        case .finished: download.name
        case .failed: "failed"
        }
    }

    private var countsDown: Bool { !download.isRunning && isVisible && !isHovered }

    private func countDown() async {
        guard countsDown else { return }
        let id = download.id
        let remaining = paused.flatMap { $0.id == id ? $0.remaining : nil } ?? WebDownload.noticeDuration
        let start = ContinuousClock.now
        do {
            try await Task.sleep(for: remaining)
            dismiss(id)
        } catch {
            paused = (id, remaining - start.duration(to: .now))
        }
    }

    private func showInFinder() {
        guard let file = download.file else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
}

/// Asks whether to do what the page asked for: open an app, or download a
/// file the user didn't start.
private struct WebRequestBar: View {
    let label: String
    let request: WebPendingRequest
    let answer: (Bool) -> Void

    @State private var armedRequest: UUID?

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: request.kind == .openApp ? "arrow.up.forward.app" : "arrow.down.circle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                Text(request.message)
                if let target = request.target {
                    Text(target)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: Spacing.xs)
            Button("Ignore", action: ignore)
                .plumeID(AccessibilityID.webRequestIgnoreButton, label: label, invoke: ignore)
            Button(request.allowTitle, action: allow)
                .plumeID(AccessibilityID.webRequestAllowButton, label: label, value: request.allowTitle, invoke: allow)
                .disabled(armedRequest != request.id)
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .frame(maxWidth: .infinity)
        .background { WebChromeBackground() }
        .overlay(alignment: .bottom) { Divider() }
        .plumeID(AccessibilityID.webRequestBar, label: label, value: request.kind.rawValue)
        .task(id: request.id) {
            try? await Task.sleep(for: WebPendingRequest.armingDelay)
            if !Task.isCancelled { armedRequest = request.id }
        }
    }

    private func allow() {
        guard armedRequest == request.id else { return }
        answer(true)
    }
    private func ignore() { answer(false) }
}

private struct WebSignInOffer: View {
    let actions: WebSignInActions
    let label: String

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: actions.error == nil ? "person.crop.circle.badge.questionmark" : "exclamationmark.triangle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                Text("You're signed out of Claude here")
                Text(actions.error ?? "Google sign-in doesn't work in Plume.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            .lineLimit(1)
            .truncationMode(.tail)
            Spacer(minLength: Spacing.xs)
            Button("Use Firefox Sign-In", action: importSignIn)
                .plumeID(AccessibilityID.webImportSignInButton, label: label, invoke: importSignIn)
                .disabled(actions.isWorking)
                .help("Copies only your claude.ai sign-in from Firefox, and keeps it in your Keychain")
                .layoutPriority(1)
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .frame(maxWidth: .infinity)
        .background { WebChromeBackground() }
        .overlay(alignment: .bottom) { Divider() }
        .animation(.easeInOut(duration: 0.2), value: actions.error)
        .plumeID(AccessibilityID.webSignInOffer, label: label, value: actions.error)
    }

    private func importSignIn() {
        actions.importFromFirefox()
    }
}

/// A thin line under the bar that fills as the page loads, and fades once it has.
private struct WebProgressLine: View {
    let page: WebTabPage
    let isLoading: Bool

    var body: some View {
        let progress = page.estimatedProgress
        ZStack(alignment: .leading) {
            Divider()
            GeometryReader { proxy in
                Rectangle()
                    .fill(.tint)
                    .frame(width: proxy.size.width * max(0.08, progress))
                    .animation(.easeOut(duration: 0.25), value: progress)
            }
            .frame(height: 2)
            .opacity(isLoading ? 1 : 0)
            .animation(.easeInOut(duration: isLoading ? 0.1 : 0.4), value: isLoading)
        }
        .frame(height: 2, alignment: .top)
        .plumeID(AccessibilityID.webProgress, label: page.tabID.uuidString, value: isLoading ? String(format: "%.2f", progress) : nil)
    }
}

/// The theme's background, so the tab matches the chat beside it.
private struct WebChromeBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ThemeChrome.background(for: colorScheme) ?? Color(nsColor: .windowBackgroundColor)
    }
}

private struct WebBlankPage: View {
    var body: some View {
        Image(systemName: "globe")
            .font(.system(size: 40))
            .foregroundStyle(.quaternary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { WebChromeBackground() }
    }
}

/// A page's `alert`, `confirm` or `prompt`, over the page alone. Return
/// answers OK and Esc Cancel while it has focus.
private struct WebDialogCard: View {
    let label: String
    let dialog: WebDialog
    let focusRequest: Int
    let answer: (String?) -> Void

    private enum Focus { case card, field }

    @State private var text = ""
    @FocusState private var focus: Focus?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(dialog.title)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(dialog.message)
                .lineLimit(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            if dialog.kind == .prompt {
                TextField("", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .field)
                    .onSubmit(ok)
                    .onExitCommand(perform: cancel)
                    .plumeID(AccessibilityID.webDialogTextField, label: label, value: text, setValue: { text = $0 })
            }
            HStack(spacing: Spacing.xs) {
                Spacer()
                if dialog.hasCancel {
                    Button("Cancel", action: cancel)
                        .plumeID(AccessibilityID.webDialogCancelButton, label: label, invoke: cancel)
                }
                Button("OK", action: ok)
                    .buttonStyle(.borderedProminent)
                    .plumeID(AccessibilityID.webDialogOKButton, label: label, invoke: ok)
            }
        }
        .padding(Spacing.base)
        .frame(maxWidth: 340)
        .background(.regularMaterial, in: .rect(cornerRadius: CornerRadius.overlay))
        .overlay { RoundedRectangle(cornerRadius: CornerRadius.overlay).strokeBorder(.separator) }
        .shadow(color: .black.opacity(0.2), radius: 16, y: 6)
        .focusable(dialog.kind != .prompt)
        .focused($focus, equals: .card)
        .focusEffectDisabled()
        .onKeyPress(.return) {
            ok()
            return .handled
        }
        .onExitCommand(perform: cancel)
        .onAppear { text = dialog.defaultText }
        .onChange(of: focusRequest) {
            DispatchQueue.main.async { focus = dialog.kind == .prompt ? .field : .card }
        }
        .plumeID(AccessibilityID.webDialog, label: label, value: dialog.kind.rawValue)
    }

    private func ok() { answer(text) }
    private func cancel() { answer(nil) }
}

private struct WebLoadFailure: View {
    let label: String
    let message: String
    let tryAgain: () -> Void

    var body: some View {
        VStack(spacing: Spacing.s) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title)
                .foregroundStyle(.secondary)
            Text("Couldn't open this page")
                .font(.headline)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Try Again", action: tryAgain)
                .plumeID(AccessibilityID.webTryAgainButton, label: label, invoke: tryAgain)
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { WebChromeBackground() }
        .plumeID(AccessibilityID.webLoadError, label: label, value: message)
    }
}

/// Where the page's web view mounts. A web view can be in only one window, so
/// the newest mount takes it, and an older one offers to take it back. A
/// mount draws the web view before its claim lands too, while no other mount
/// holds it.
private struct WebViewSlot: View {
    let page: WebTabPage

    @State private var id = UUID()

    var body: some View {
        ZStack {
            if page.viewOwner == nil || page.viewOwner == id {
                WebViewHost(webView: page.webView)
                    .plumeID(AccessibilityID.webView, label: page.tabID.uuidString, value: page.displayedURL?.absoluteString)
            } else {
                ContentUnavailableView {
                    Label("Open in another window", systemImage: "macwindow.on.rectangle")
                } actions: {
                    Button("Show Here", action: showHere)
                        .plumeID(AccessibilityID.webShowHereButton, label: page.tabID.uuidString, invoke: showHere)
                }
            }
        }
        .onAppear(perform: showHere)
        .onChange(of: page.viewOwner) { if page.viewOwner == nil { showHere() } }
        .onDisappear {
            if page.viewOwner == id { page.viewOwner = nil }
        }
    }

    private func showHere() {
        if page.viewOwner != id { page.viewOwner = id }
    }
}

/// Hosts the page's web view, which outlives this view: each mount adds the
/// same web view to a fresh container.
private struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if webView.superview !== container { attach(to: container) }
    }

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        for subview in container.subviews { subview.removeFromSuperview() }
    }

    private func attach(to container: NSView) {
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }
}
