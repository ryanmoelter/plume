import AppKit
import Foundation

/// Opens a link as a web tab of the task on screen, in the window the click
/// came from. Each `TaskDetailView` registers itself.
@MainActor
final class WebTabOpening {
    static let shared = WebTabOpening()

    private final class Entry {
        weak var window: NSWindow?
        /// Nil while the view shows a task that takes no web tabs.
        var handler: ((URL, UUID?) -> Void)?
    }

    private var entries: [UUID: Entry] = [:]

    func register(owner: UUID, handler: @escaping (URL, UUID?) -> Void) {
        entry(for: owner).handler = handler
    }

    /// Keeps the owner's window, which `WindowProbe` reports only once, for
    /// when it registers again.
    func suspend(owner: UUID) {
        entry(for: owner).handler = nil
    }

    func setWindow(_ window: NSWindow?, for owner: UUID) {
        entry(for: owner).window = window
    }

    func unregister(owner: UUID) {
        entries[owner] = nil
    }

    private func entry(for owner: UUID) -> Entry {
        if let entry = entries[owner] { return entry }
        let entry = Entry()
        entries[owner] = entry
        return entry
    }

    /// False when no task that takes web tabs is on screen in the key or main
    /// window, so the caller falls back to the browser. The tab opens beside
    /// `besideTab`, else beside the focused pane.
    @discardableResult
    func open(_ url: URL, besideTab: UUID? = nil) -> Bool {
        let windows = entries.filter { $0.value.handler != nil }.mapValues { $0.window?.windowNumber }
        var found = PullRequestOpening.owner(
            among: windows, keyWindow: NSApp.keyWindow?.windowNumber, mainWindow: NSApp.mainWindow?.windowNumber
        )
        #if DEBUG
        // A driven scratch instance is never active, so it has no key window
        // and its clicks would open the user's browser.
        if found == nil, !NSApp.isActive, windows.count == 1 { found = windows.keys.first }
        #endif
        guard let owner = found, let handler = entries[owner]?.handler else { return false }
        handler(url, besideTab)
        return true
    }
}
