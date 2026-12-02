import Foundation
import SwiftData

/// Opens a review queue row's pull request in Plume: the review tab some
/// task already has for it, wherever it was dragged, else a new one in the
/// Reviews surface. Either way the tab is selected within its task.
enum ReviewQueueOpening {
    @discardableResult
    static func open(
        _ pull: ReviewQueue.PullRequest,
        root: String?,
        in context: ModelContext
    ) -> (task: WorkTask, tab: TaskTab) {
        let reference = pull.reference
        PullRequestTabTitles.shared.seed(pull.entry.title, for: reference)
        ReviewPaneVisibility.shared.isShown = false
        let target = ReviewTarget.pullRequest(reference)
        if let tab = existingTab(for: target, in: context), let task = tab.task {
            TaskStore.selectTab(tab, in: task)
            return (task, tab)
        }
        let surface = TaskStore.reviewsSurface(in: context)
        let tab = TaskStore.openReviewTab(for: target, in: surface, context: context)
        tab.workspace = root.map { .directory($0, repoPath: ProjectRoot.repositoryDirectory(forRoot: $0)) } ?? TabWorkspace()
        return (surface, tab)
    }

    static func existingTab(for target: ReviewTarget, in context: ModelContext) -> TaskTab? {
        let tasks = ((try? context.fetch(FetchDescriptor<WorkTask>())) ?? []).filter { $0.isLive && !$0.isArchived }
        return tasks.lazy
            .compactMap { $0.orderedLiveTabs.first { $0.kind == .review && $0.reviewTarget == target } }
            .first
    }
}
