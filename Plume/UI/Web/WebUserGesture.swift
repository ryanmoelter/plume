import AppKit
import Foundation
import WebKit

/// Whether something a page asks for came from the user. WebKit reports a
/// script's `click()` on a link as `.linkActivated`, just like a real click,
/// but no script can make the web view receive a mouse or key event, so an
/// action counts as the user's only within `window` of one.
nonisolated struct WebUserGesture: Equatable {
    static let window: TimeInterval = 1

    /// The system uptime of the last mouse or key event the web view received.
    var lastInput: TimeInterval?
    private var spentInput: TimeInterval?

    func isActive(now: TimeInterval) -> Bool {
        guard let lastInput else { return false }
        let age = now - lastInput
        return age >= 0 && age <= Self.window
    }

    /// Takes the gesture for a new window or a download, so one click or key
    /// press starts at most one.
    mutating func spend(now: TimeInterval) -> Bool {
        guard isActive(now: now), spentInput != lastInput else { return false }
        spentInput = lastInput
        return true
    }
}

/// Whether the current main-frame navigation began with a user gesture. It is
/// decided when WebKit asks about the navigation's action and read when its
/// response arrives, which may be long after the gesture. A server redirect
/// asks about the action again, so a navigation keeps its first answer. Where
/// WebKit doesn't name the navigation (before macOS 27), the latest answer
/// stands.
nonisolated struct WebNavigationGestures {
    private var navigation: AnyObject?
    private var beganWithGesture = false

    mutating func record(_ gesture: Bool, for navigation: AnyObject?) {
        if let navigation, navigation === self.navigation { return }
        self.navigation = navigation
        beganWithGesture = gesture
    }

    func beganWithGesture(_ navigation: AnyObject?) -> Bool {
        guard let navigation else { return beganWithGesture }
        return navigation === self.navigation && beganWithGesture
    }
}

/// A web tab's web view, which records when the user last clicked or typed in it.
final class WebTabWebView: WKWebView {
    var gesture = WebUserGesture()

    override func mouseDown(with event: NSEvent) {
        gesture.lastInput = event.timestamp
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        gesture.lastInput = event.timestamp
        super.mouseUp(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        gesture.lastInput = event.timestamp
        super.otherMouseUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        gesture.lastInput = event.timestamp
        super.keyDown(with: event)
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
