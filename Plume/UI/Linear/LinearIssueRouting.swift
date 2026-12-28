import AppKit
import Foundation

extension ProjectsConfiguration {
    /// `root` is a project root; nil is a link with no task behind it.
    nonisolated func resolvedLinearIssueDestination(forRoot root: String?, labEnabled: Bool) -> LinearIssueDestination {
        let settings = root.map(settings(forRepository:)) ?? defaults
        return LinearIssueRouting.effectiveDestination(settings.linearIssueDestination, labEnabled: labEnabled)
    }
}

enum LinearIssueRouting {
    /// The lab off always means Linear, whatever is stored. With the lab on
    /// and no choice, it is Plume.
    nonisolated static func effectiveDestination(_ explicit: LinearIssueDestination?, labEnabled: Bool) -> LinearIssueDestination {
        labEnabled ? explicit ?? .plume : .linear
    }

    /// The issue a link names, uppercased. Nil for a link with a fragment,
    /// such as `#comment-…`: Linear scrolls to it, and an issue tab can't.
    nonisolated static func identifier(in url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == "linear.app",
              url.fragment?.isEmpty ?? true
        else { return nil }
        // <workspace>/issue/<identifier>, then an optional title.
        let parts = url.pathComponents.filter { $0 != "/" }
        guard (3...4).contains(parts.count), parts[1] == "issue" else { return nil }
        return LinearIdentifier.normalize(parts[2])
    }

    /// False when the link should open in Linear: it names no issue, the
    /// destination is Linear, ⌘ is held, the issue isn't in a connected
    /// workspace's cache, or no task is on screen.
    @MainActor
    static func openInPlume(
        _ url: URL,
        destination: LinearIssueDestination,
        commandHeld: Bool,
        store: LinearStore = .shared,
        opening: IssueTabOpening = .shared
    ) -> Bool {
        guard destination == .plume, !commandHeld, let identifier = identifier(in: url),
              let target = store.issueTabTarget(identifier: identifier, url: url)
        else { return false }
        return opening.open(target)
    }

    /// Opens an issue link where the project at `directory` sends it. False
    /// for any other link, which is left to the caller.
    @MainActor
    static func follow(_ url: URL, directory: String?) -> Bool {
        guard identifier(in: url) != nil else { return false }
        ChatLinkOpener.open(.web(url), directory: directory.map { URL(fileURLWithPath: $0) })
        return true
    }
}

/// Opens an issue as a tab of the task on screen, in the window the click
/// came from.
final class IssueTabOpening: WindowLinkOpening<IssueTabTarget> {
    static let shared = IssueTabOpening { (NSApp.keyWindow?.windowNumber, NSApp.mainWindow?.windowNumber) }

    #if DEBUG
    /// A driven scratch instance is never active, so it has no key window.
    override func ownerWithoutActiveWindow(among owners: [UUID]) -> UUID? {
        !NSApp.isActive && owners.count == 1 ? owners.first : nil
    }
    #endif
}
