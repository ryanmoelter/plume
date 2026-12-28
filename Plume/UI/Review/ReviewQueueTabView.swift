import AppKit
import SwiftData
import SwiftUI

/// The review queue as a tab, at Home's content width. In the Reviews
/// surface a row opens its pull request through `ReviewQueueOpening`; in any
/// other task, in a review tab of that task.
struct ReviewQueueTabView: View {
    static let symbol = "person.checkmark.and.xmark"

    let task: WorkTask
    @Environment(\.colorScheme) private var colorScheme
    @State private var settings = AppSettings.shared
    @Query private var tasks: [WorkTask]

    var body: some View {
        ReviewQueueTabContent(task: task)
            .reviewQueueTracking(tasks: TaskStore.listed(tasks.filter { !$0.isArchived }))
            .plumeTheme(bodySize: CGFloat(settings.chatFontSize))
            .environment(\.chatFontSize, CGFloat(settings.chatFontSize))
            .foregroundStyle(ThemeChrome.foreground(for: colorScheme) ?? .primary)
            .background(ThemeChrome.background(for: colorScheme) ?? Color.clear)
    }
}

private struct ReviewQueueTabContent: View, ThemedView {
    let task: WorkTask
    @Environment(\.theme) var theme
    @Environment(\.modelContext) private var context
    @Environment(\.openTaskTab) private var openTaskTab
    @State private var store = ReviewQueueStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Reviews")
                    .font(typography.bodyLarge.font)
                    .emphasis(.primary)
                    .padding(.horizontal, ReviewQueueRow.horizontalPadding)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, Spacing.xxs)
                if store.hasRepositories {
                    ReviewQueueList(
                        store: store,
                        openReference: task.isReviewsSurface ? TaskStore.reviewBesideQueue(in: task) : nil,
                        actions: ReviewQueueRowActions(open: openRow, openInPlume: { openInPlume($0.pullRequest) })
                    )
                } else if !store.hasResolved {
                    ReviewQueueMessage(text: "Loading reviews…", id: AccessibilityID.homeReviewsLoading)
                } else {
                    ReviewQueueMessage(
                        text: "No GitHub projects to review.",
                        id: AccessibilityID.homeReviewsEmptyState
                    )
                }
            }
            .frame(maxWidth: dimensions.contentWidth, alignment: .leading)
            .padding(.horizontal, dimensions.horizontalEdgePadding)
            .padding(.vertical, Spacing.xxl)
            .frame(maxWidth: .infinity)
        }
        .plumeID(
            AccessibilityID.reviewQueueTab,
            value: store.hasRepositories || !store.hasResolved ? ReviewQueueList.stateValue(of: store) : "no repositories"
        )
    }

    private func openRow(_ row: ReviewQueue.Row) {
        let pull = row.pullRequest
        switch ReviewQueueRouting.choice(for: pull, root: store.root(for: pull.reference)) {
        case .nowhere:
            return
        case .browser(let url):
            NSWorkspace.shared.open(url)
        case .plume:
            openInPlume(pull)
        }
    }

    private func openInPlume(_ pull: ReviewQueue.PullRequest) {
        guard task.isReviewsSurface else {
            PullRequestTabTitles.shared.seed(pull.entry.title, for: pull.reference)
            ReviewNavigation.openPullRequest(pull.reference, in: task, context: context)
            return
        }
        let opened = ReviewQueueOpening.open(pull, root: store.root(for: pull.reference), in: context)
        if opened.task.id != task.id { openTaskTab?(opened.task.id, opened.tab.id) }
    }
}
