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

    var body: some View {
        VStack(spacing: 0) {
            WebNavigationBar(page: page, tab: tab)
            WebProgressLine(label: page.tabID.uuidString, isLoading: page.isLoading, progress: page.estimatedProgress)
            if let request = page.pendingRequest {
                WebRequestBar(label: page.tabID.uuidString, request: request, answer: page.answerPendingRequest)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            ZStack {
                WebViewSlot(page: page)
                if let error = page.loadError {
                    WebLoadFailure(label: page.tabID.uuidString, message: error, tryAgain: page.tryAgain)
                        .transition(.opacity)
                } else if page.url == nil, !page.isLoading {
                    WebBlankPage()
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: page.loadError)
            .animation(.easeInOut(duration: 0.2), value: page.url == nil)
        }
        .animation(.easeInOut(duration: 0.2), value: page.pendingRequest)
        .claimsPaneFocus(isVisible: isVisible, isFocused: isFocused) {
            if page.url == nil, tab.webURL == nil {
                page.focusAddressField()
            } else {
                page.focusPage()
            }
        }
        .onChange(of: isFocused) { if !isFocused { page.cancelPendingFocus() } }
        .onDisappear { page.cancelPendingFocus() }
    }
}

private struct WebNavigationBar: View {
    let page: WebTabPage
    let tab: TaskTab

    @State private var address = ""
    @FocusState private var addressFocused: Bool

    var body: some View {
        HStack(spacing: 2) {
            barButton("chevron.backward", help: "Back", id: AccessibilityID.webBackButton, action: page.goBack)
                .disabled(!page.canGoBack)
            barButton("chevron.forward", help: "Forward", id: AccessibilityID.webForwardButton, action: page.goForward)
                .disabled(!page.canGoForward)
            barButton(
                page.isLoading ? "xmark" : "arrow.clockwise",
                help: page.isLoading ? "Stop" : "Reload",
                id: AccessibilityID.webReloadButton,
                value: page.isLoading ? "stop" : "reload",
                action: page.reloadOrStop
            )
            .disabled(page.url == nil && !page.isLoading && page.loadError == nil)
            addressField
                .padding(.horizontal, 4)
            if page.showsDownloadNotice, let download = page.lastDownload {
                WebDownloadNotice(label: tab.id.uuidString, download: download)
                    .padding(.trailing, 4)
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
            barButton(
                "arrow.up.forward.app", help: "Open in Browser", id: AccessibilityID.webOpenInBrowserButton,
                action: openInBrowser
            )
            .disabled(page.url == nil)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.bar)
        .animation(.easeInOut(duration: 0.25), value: page.showsDownloadNotice)
        .animation(.easeInOut(duration: 0.25), value: page.lastDownload)
        // Blurring the field resyncs it, so a page changing its URL never
        // replaces what the user is typing.
        .onChange(of: page.url, initial: true) { if !addressFocused { showCurrentAddress() } }
        .onChange(of: addressFocused) { if !addressFocused { showCurrentAddress() } }
        .onChange(of: page.addressFocusRequest) { addressFocused = true }
    }

    private var addressField: some View {
        TextField("Address", text: $address, prompt: Text("Enter an address"))
            .textFieldStyle(.plain)
            .font(.callout)
            .lineLimit(1)
            .focused($addressFocused)
            .onSubmit(submit)
            .onExitCommand {
                showCurrentAddress()
                page.focusPage()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(addressFocused ? 0.9 : 0.5), in: .rect(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(.tint.opacity(addressFocused ? 0.6 : 0), lineWidth: 1)
            }
            .animation(.easeOut(duration: 0.15), value: addressFocused)
            .plumeID(
                AccessibilityID.webAddressField,
                label: tab.id.uuidString,
                value: WebAddress.displayString(for: page.url),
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
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityLabel(help)
        .plumeID(id, label: tab.id.uuidString, value: value, invoke: action)
    }

    private func showCurrentAddress() {
        let current = WebAddress.displayString(for: page.url ?? tab.webURL.flatMap(URL.init(string:)))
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
        guard let url = page.url else { return }
        NSWorkspace.shared.open(url)
    }
}

/// A finished download, shown in the bar for a few seconds after it ends.
private struct WebDownloadNotice: View {
    let label: String
    let download: WebDownload

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: download.file == nil ? "exclamationmark.triangle" : "arrow.down.circle")
            Text(download.file == nil ? "Download failed" : "Downloaded \(download.name)")
                .lineLimit(1)
                .truncationMode(.middle)
            if download.file != nil {
                Button("Show in Finder", action: showInFinder)
                    .buttonStyle(.link)
                    .plumeID(AccessibilityID.webDownloadShowInFinderButton, label: label, invoke: showInFinder)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: 280)
        .help(download.file?.path ?? download.name)
        .plumeID(AccessibilityID.webDownloadNotice, label: label, value: download.file == nil ? "failed" : download.name)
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

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: request.kind == .openApp ? "arrow.up.forward.app" : "arrow.down.circle")
                .foregroundStyle(.secondary)
            Text(request.message)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button("Ignore", action: ignore)
                .plumeID(AccessibilityID.webRequestIgnoreButton, label: label, invoke: ignore)
            Button(request.allowTitle, action: allow)
                .plumeID(AccessibilityID.webRequestAllowButton, label: label, value: request.allowTitle, invoke: allow)
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .plumeID(AccessibilityID.webRequestBar, label: label, value: request.kind.rawValue)
    }

    private func allow() { answer(true) }
    private func ignore() { answer(false) }
}

/// A thin line under the bar that fills as the page loads, and fades once it has.
private struct WebProgressLine: View {
    let label: String
    let isLoading: Bool
    let progress: Double

    var body: some View {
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
        .plumeID(AccessibilityID.webProgress, label: label, value: isLoading ? String(format: "%.2f", progress) : nil)
    }
}

private struct WebBlankPage: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "globe")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            Text("Enter an address above")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}

private struct WebLoadFailure: View {
    let label: String
    let message: String
    let tryAgain: () -> Void

    var body: some View {
        VStack(spacing: 10) {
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
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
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
                    .plumeID(AccessibilityID.webView, label: page.tabID.uuidString, value: page.url?.absoluteString)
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
