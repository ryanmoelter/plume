import Foundation

/// What the sidebar has selected: a pinned destination or a task.
nonisolated enum SidebarSelection: Hashable {
    case home
    case reviews
    case issues
    case task(UUID)

    var taskID: UUID? {
        if case .task(let id) = self { id } else { nil }
    }

    func available(reviewsEnabled: Bool, issuesEnabled: Bool) -> SidebarSelection {
        switch self {
        case .reviews where !reviewsEnabled, .issues where !issuesEnabled: .home
        default: self
        }
    }

    func normalized(reviewsSurfaceID: UUID?, issuesSurfaceID: UUID?) -> SidebarSelection {
        guard let taskID else { return self }
        if taskID == reviewsSurfaceID { return .reviews }
        if taskID == issuesSurfaceID { return .issues }
        return self
    }
}
