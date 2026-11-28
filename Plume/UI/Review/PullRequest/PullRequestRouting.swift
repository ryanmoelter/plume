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

/// Opens a pull request as a tab in the task on screen. `TaskDetailView`
/// registers itself, because a chat row is hosted in AppKit and inherits no
/// environment to carry a handler.
@MainActor
final class PullRequestOpening {
    static let shared = PullRequestOpening()

    private var owner: UUID?
    private var handler: ((PullRequestReference) -> Void)?

    var isAvailable: Bool { handler != nil }

    func register(owner: UUID, handler: @escaping (PullRequestReference) -> Void) {
        self.owner = owner
        self.handler = handler
    }

    func unregister(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        handler = nil
    }

    /// False when no task is on screen, so the caller falls back to the browser.
    @discardableResult
    func open(_ reference: PullRequestReference) -> Bool {
        guard let handler else { return false }
        handler(reference)
        return true
    }
}
