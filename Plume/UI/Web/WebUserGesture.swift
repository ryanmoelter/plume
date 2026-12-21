import AppKit
import Foundation
import WebKit

/// Whether something a page asks for came from the user. WebKit reports a
/// script's `click()` on a link as `.linkActivated`, just like a real click,
/// but no script can make the web view receive a mouse or key event, so an
/// action counts as the user's only within `window` of one.
///
/// A click is one gesture from mouse-down to mouse-up: the mouse-up keeps it
/// alive for the click handlers that run on it, but doesn't renew one that
/// was spent on mouse-down.
nonisolated struct WebUserGesture: Equatable {
    static let window: TimeInterval = 1

    /// Counts gestures, so a navigation can name the one it began with.
    typealias ID = Int

    private var current: ID = 0
    /// The system uptime of the current gesture's latest event.
    private var lastInput: TimeInterval?
    /// Every gesture up to this one is spent.
    private var spentThrough: ID = 0

    /// The latest input's gesture, spent or not; 0 before any input.
    var latest: ID { current }

    /// A mouse-down or key-down.
    mutating func begin(at time: TimeInterval) {
        current += 1
        lastInput = time
    }

    /// The mouse-up that ends the current gesture's click.
    mutating func extend(at time: TimeInterval) {
        guard lastInput != nil else { return begin(at: time) }
        lastInput = time
    }

    /// The gesture still able to start a window or a download, if any.
    func active(now: TimeInterval) -> ID? {
        guard let lastInput, !isSpent(current) else { return nil }
        let age = now - lastInput
        return age >= 0 && age <= Self.window ? current : nil
    }

    func isSpent(_ id: ID) -> Bool {
        id <= spentThrough
    }

    /// Takes the active gesture for a new window or a download, so one click
    /// or key press starts at most one.
    mutating func spend(now: TimeInterval) -> Bool {
        guard let id = active(now: now) else { return false }
        return spend(id)
    }

    /// Takes `id` however long ago it was, for a navigation that began with
    /// it and became a download. False when it was already spent.
    mutating func spend(_ id: ID) -> Bool {
        guard !isSpent(id) else { return false }
        spentThrough = max(spentThrough, id)
        return true
    }

    /// Whether a key-down is the user acting on the page. A held key's
    /// repeats would otherwise start a window or a download each, Esc
    /// cancels, and a ⌘ chord belongs to the menus.
    static func keyDownBegins(isRepeat: Bool, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let escape: UInt16 = 53
        return !isRepeat && keyCode != escape && !modifiers.contains(.command)
    }
}

/// A page may ask the user for something without a gesture once per
/// main-frame navigation, so it can't put request after request under the
/// pointer. A later ask is dropped until the user clicks or types in the
/// page, or the page navigates.
nonisolated struct WebGesturelessRequests {
    /// The latest gesture when the page last asked without one, if it has
    /// since this navigation began.
    private var usedAt: WebUserGesture.ID?

    mutating func admit(userActivated: Bool, latestGesture: WebUserGesture.ID) -> Bool {
        if userActivated { return true }
        if usedAt == latestGesture { return false }
        usedAt = latestGesture
        return true
    }

    mutating func pageNavigated() {
        usedAt = nil
    }
}

/// The gesture the current main-frame navigation began with, if any. It is
/// decided when WebKit asks about the navigation's action and read when its
/// response arrives, which may be long after the gesture. A server redirect
/// asks about the action again, so a navigation keeps its first answer. Where
/// WebKit doesn't name the navigation (before macOS 27), the latest answer
/// stands.
nonisolated struct WebNavigationGestures {
    private var navigation: AnyObject?
    private var gesture: WebUserGesture.ID?

    mutating func record(_ gesture: WebUserGesture.ID?, for navigation: AnyObject?) {
        if let navigation, navigation === self.navigation { return }
        self.navigation = navigation
        self.gesture = gesture
    }

    func gesture(for navigation: AnyObject?) -> WebUserGesture.ID? {
        guard let navigation else { return gesture }
        return navigation === self.navigation ? gesture : nil
    }
}

/// A web tab's web view, which records when the user last clicked or typed in
/// it, and leaves out the context menu items that would open a new window or
/// download: the menu pick comes too long after the right-click to count as
/// a gesture.
final class WebTabWebView: WKWebView {
    var gesture = WebUserGesture()
    var didMoveToWindow: (() -> Void)?

    private static let removedMenuItems: Set<String> = [
        "WKMenuItemIdentifierOpenLinkInNewWindow",
        "WKMenuItemIdentifierDownloadLinkedFile",
        "WKMenuItemIdentifierOpenImageInNewWindow",
        "WKMenuItemIdentifierDownloadImage",
        "WKMenuItemIdentifierOpenMediaInNewWindow",
        "WKMenuItemIdentifierDownloadMedia",
        "WKMenuItemIdentifierOpenFrameInNewWindow",
    ]

    override func mouseDown(with event: NSEvent) {
        gesture.begin(at: event.timestamp)
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        gesture.extend(at: event.timestamp)
        super.mouseUp(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        gesture.begin(at: event.timestamp)
        super.otherMouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        gesture.extend(at: event.timestamp)
        super.otherMouseUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if WebUserGesture.keyDownBegins(isRepeat: event.isARepeat, keyCode: event.keyCode, modifiers: event.modifierFlags) {
            gesture.begin(at: event.timestamp)
        }
        super.keyDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { didMoveToWindow?() }
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        for item in menu.items where item.identifier.map({ Self.removedMenuItems.contains($0.rawValue) }) == true {
            menu.removeItem(item)
        }
        Self.trimSeparators(in: menu)
        super.willOpenMenu(menu, with: event)
    }

    private static func trimSeparators(in menu: NSMenu) {
        var previousIsSeparator = true
        for item in menu.items {
            if item.isSeparatorItem, previousIsSeparator { menu.removeItem(item) } else { previousIsSeparator = item.isSeparatorItem }
        }
        if menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.items.count - 1) }
    }
}

/// Something the page asked for that waits on the user, shown in a bar over the page.
nonisolated struct WebPendingRequest: Identifiable, Equatable {
    enum Kind: String, Equatable {
        case openApp, download
    }

    let id = UUID()
    let kind: Kind
    /// The app's name, or the file's; nil for a download whose page names no file.
    let name: String?
    /// What an app would be asked to open (`WebAddress.requestTarget`).
    let target: String?
    /// The whole URL it would open or download, which the bar never shows.
    let url: URL?

    init(kind: Kind, name: String?, target: String? = nil, url: URL? = nil) {
        self.kind = kind
        self.name = name.map(WebDownloads.withoutInvisibles)
        self.target = target
        self.url = url
    }

    /// Whether `other` asks for the very same thing. Requests that only look
    /// alike in the bar don't count, or a click could approve the wrong one.
    func isRepeated(by other: WebPendingRequest) -> Bool {
        kind == other.kind && name == other.name && target == other.target && url != nil && url == other.url
    }

    /// How long the bar's Open and Download stay disabled after it appears,
    /// so a click aimed at the page can't land on them.
    static let armingDelay: Duration = .milliseconds(500)

    var message: String {
        switch kind {
        case .openApp: "This page wants to open “\(name ?? "an app")”."
        case .download: name.map { "This page wants to download “\($0)”." } ?? "This page wants to download a file."
        }
    }

    var allowTitle: String {
        switch kind {
        case .openApp: "Open"
        case .download: "Download"
        }
    }
}

/// A page's `alert`, `confirm` or `prompt`, shown over the page until the
/// user answers.
nonisolated struct WebDialog: Identifiable, Equatable {
    enum Kind: String, Equatable {
        case alert, confirm, prompt
    }

    let id = UUID()
    let kind: Kind
    /// The host of the frame that asked; empty for one with no host.
    let host: String
    let message: String
    let defaultText: String

    var title: String { host.isEmpty ? "This page says:" : "\(host) says:" }
    var hasCancel: Bool { kind != .alert }
}
