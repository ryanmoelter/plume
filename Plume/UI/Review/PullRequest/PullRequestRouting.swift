import AppKit
import Foundation

extension ProjectsConfiguration {
    /// An explicit choice wins, except `.plume` with the Review lab off,
    /// which opens GitHub. With no choice the lab on makes it `.plume`.
    nonisolated func resolvedPullRequestDestination(forRoot root: String?, labEnabled: Bool) -> PullRequestDestination {
        let settings = root.map(settings(forRepository:)) ?? defaults
        return PullRequestRouting.effectiveDestination(settings.pullRequestDestination, labEnabled: labEnabled)
    }
}

enum PullRequestRouting {
    nonisolated static func effectiveDestination(_ explicit: PullRequestDestination?, labEnabled: Bool) -> PullRequestDestination {
        switch explicit {
        case .plume: labEnabled ? .plume : .github
        case .some(let destination): destination
        case nil: labEnabled ? .plume : .fallback
        }
    }

    /// The pull request a click should open as a Plume tab, if any.
    nonisolated static func reference(for url: URL, labEnabled: Bool, destination: PullRequestDestination) -> PullRequestReference? {
        guard labEnabled, destination == .plume,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com"
        else { return nil }
        return PullRequestReference(parsing: url.absoluteString)
    }

    nonisolated static func shouldOpenInPlume(url: URL, labEnabled: Bool, destination: PullRequestDestination) -> Bool {
        reference(for: url, labEnabled: labEnabled, destination: destination) != nil
    }
}

/// Opens a pull request as a tab in the task on screen, in the window the
/// click came from. Each `TaskDetailView` registers itself with its window,
/// because a chat row is hosted in AppKit and inherits no environment to
/// carry a handler.
@MainActor
final class PullRequestOpening {
    static let shared = PullRequestOpening()

    private final class Entry {
        weak var window: NSWindow?
        var handler: (PullRequestReference) -> Void

        init(handler: @escaping (PullRequestReference) -> Void) {
            self.handler = handler
        }
    }

    private var entries: [UUID: Entry] = [:]

    var isAvailable: Bool { target() != nil }

    func register(owner: UUID, handler: @escaping (PullRequestReference) -> Void) {
        if let entry = entries[owner] {
            entry.handler = handler
        } else {
            entries[owner] = Entry(handler: handler)
        }
    }

    func setWindow(_ window: NSWindow?, for owner: UUID) {
        entries[owner]?.window = window
    }

    func unregister(owner: UUID) {
        entries[owner] = nil
    }

    /// False when no task is on screen in the key or main window, so the
    /// caller falls back to the browser.
    @discardableResult
    func open(_ reference: PullRequestReference) -> Bool {
        guard let entry = target() else { return false }
        entry.handler(reference)
        return true
    }

    private func target() -> Entry? {
        let windows = entries.mapValues { $0.window?.windowNumber }
        guard let owner = Self.owner(
            among: windows, keyWindow: NSApp.keyWindow?.windowNumber, mainWindow: NSApp.mainWindow?.windowNumber
        ) else { return nil }
        return entries[owner]
    }

    /// The owner whose window is the key window, else the main window.
    nonisolated static func owner(among windows: [UUID: Int?], keyWindow: Int?, mainWindow: Int?) -> UUID? {
        for candidate in [keyWindow, mainWindow].compactMap({ $0 }) {
            if let owner = windows.first(where: { $0.value == candidate })?.key { return owner }
        }
        return nil
    }
}
