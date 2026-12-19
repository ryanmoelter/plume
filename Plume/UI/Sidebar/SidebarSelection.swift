import Foundation

/// What the sidebar has selected: the Home overview, the Reviews surface, or
/// one task.
nonisolated enum SidebarSelection: Hashable {
    case home
    case reviews
    case task(UUID)

    var taskID: UUID? {
        if case .task(let id) = self { id } else { nil }
    }

    /// What can actually be shown: Reviews only while the Review lab is on,
    /// else Home in its place.
    func available(reviewsEnabled: Bool) -> SidebarSelection {
        self == .reviews && !reviewsEnabled ? .home : self
    }

    /// The Reviews surface is a task underneath, but only `.reviews` shows it
    /// as one, with its row highlighted.
    func normalized(reviewsSurfaceID: UUID?) -> SidebarSelection {
        if let reviewsSurfaceID, taskID == reviewsSurfaceID { .reviews } else { self }
    }
}
