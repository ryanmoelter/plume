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
/// click came from.
final class PullRequestOpening: WindowLinkOpening<PullRequestReference> {
    static let shared = PullRequestOpening { (NSApp.keyWindow?.windowNumber, NSApp.mainWindow?.windowNumber) }
}

/// Opens a link's target in the window the click came from. Each
/// `TaskDetailView` registers itself with its window, because a chat row is
/// hosted in AppKit and inherits no environment to carry a handler.
@MainActor
class WindowLinkOpening<Target> {
    private final class Entry {
        weak var window: NSWindow?
        var handler: ((Target) -> Void)?
    }

    private let activeWindowNumbers: () -> (key: Int?, main: Int?)
    private var entries: [UUID: Entry] = [:]

    init(activeWindowNumbers: @escaping () -> (key: Int?, main: Int?)) {
        self.activeWindowNumbers = activeWindowNumbers
    }

    var isAvailable: Bool { target() != nil }

    func register(owner: UUID, handler: @escaping (Target) -> Void) {
        entry(for: owner).handler = handler
    }

    func suspend(owner: UUID) {
        entries[owner]?.handler = nil
    }

    func setWindow(_ window: NSWindow?, for owner: UUID) {
        if let window {
            entry(for: owner).window = window
        } else {
            entries[owner]?.window = nil
        }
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

    /// False when neither the key nor the main window can open the link in Plume.
    @discardableResult
    func open(_ link: Target) -> Bool {
        guard let handler = target() else { return false }
        handler(link)
        return true
    }

    private func target() -> ((Target) -> Void)? {
        let windows = entries.filter { $0.value.handler != nil }.mapValues { $0.window?.windowNumber }
        let active = activeWindowNumbers()
        guard let owner = Self.owner(among: windows, keyWindow: active.key, mainWindow: active.main)
            ?? ownerWithoutActiveWindow(among: Array(windows.keys))
        else { return nil }
        return entries[owner]?.handler
    }

    /// The owner to use when neither the key nor the main window has one.
    func ownerWithoutActiveWindow(among owners: [UUID]) -> UUID? { nil }

    /// The owner whose window is the key window, else the main window.
    nonisolated static func owner(among windows: [UUID: Int?], keyWindow: Int?, mainWindow: Int?) -> UUID? {
        for candidate in [keyWindow, mainWindow].compactMap({ $0 }) {
            if let owner = windows.first(where: { $0.value == candidate })?.key { return owner }
        }
        return nil
    }
}
