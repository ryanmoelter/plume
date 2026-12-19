import Foundation
import SwiftData
import SwiftUI

/// Opens a pull request the Reviews surface's way: the review tab some task
/// already has for it, wherever it was dragged, else a new one in the
/// surface. Either way the tab is selected within its task.
enum ReviewQueueOpening {
    @discardableResult
    static func open(
        _ pull: ReviewQueue.PullRequest,
        root: String?,
        in context: ModelContext
    ) -> (task: WorkTask, tab: TaskTab) {
        PullRequestTabTitles.shared.seed(pull.entry.title, for: pull.reference)
        return open(pull.reference, root: root, in: context)
    }

    @discardableResult
    static func open(
        _ reference: PullRequestReference,
        root: String?,
        in context: ModelContext
    ) -> (task: WorkTask, tab: TaskTab) {
        ReviewPaneVisibility.shared.isShown = false
        let target = ReviewTarget.pullRequest(reference)
        if let tab = existingTab(for: target, in: context), let task = tab.task, !task.isSurface {
            TaskStore.selectTab(tab, in: task)
            return (task, tab)
        }
        let surface = TaskStore.reviewsSurface(in: context)
        let isNew = !surface.liveTabs.contains { $0.kind == .review && $0.reviewTarget == target }
        let tab = TaskStore.openReviewBesideQueue(target, in: surface, context: context)
        if isNew {
            tab.workspace = root.map { .directory($0, repoPath: ProjectRoot.repositoryDirectory(forRoot: $0)) } ?? TabWorkspace()
        }
        return (surface, tab)
    }

    /// The surface's own tab first, then the oldest task's, so the same
    /// click always lands on the same tab.
    static func existingTab(for target: ReviewTarget, in context: ModelContext) -> TaskTab? {
        let tasks = ((try? context.fetch(FetchDescriptor<WorkTask>())) ?? [])
            .filter { $0.isLive && !$0.isArchived }
            .sorted { lhs, rhs in
                if lhs.isSurface != rhs.isSurface { return lhs.isSurface }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        return tasks.lazy
            .compactMap { $0.orderedLiveTabs.first { $0.kind == .review && $0.reviewTarget == target } }
            .first
    }
}

extension EnvironmentValues {
    /// Selects a task and its tab in the window that shows this view, unlike
    /// `Notifier.pendingRoute`, which every window answers.
    @Entry var openTaskTab: ((_ taskID: UUID, _ tabID: UUID) -> Void)?
}
