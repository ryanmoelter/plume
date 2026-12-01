import AppKit
import SwiftData
import SwiftUI

/// Where Home's Reviews section sits: a column right of "Needs attention"
/// when the page is wide enough, else below it.
enum HomeReviewsLayout {
    static let columnWidth: CGFloat = 340
    /// The gap between the columns' frames: 32 pt clear, plus the gutter
    /// that "Needs attention"'s headers and rows hang past their trailing
    /// edge on a page this wide.
    static let columnSpacing: CGFloat = 32 + HomeRow.gutterWidth

    /// Whether a page `width` wide seats the Reviews column beside a main
    /// column `contentWidth` wide, keeping `margin` clear on both outer
    /// edges.
    static func fitsBeside(width: CGFloat, contentWidth: CGFloat, margin: CGFloat) -> Bool {
        width - contentWidth - columnSpacing - columnWidth >= 2 * margin
    }

    /// How far left the page moves while the column sits beside it, so the
    /// two columns center together. The column overflows the page's width
    /// rather than widening it, which would widen every other section too.
    static let besideShift = (columnSpacing + columnWidth) / 2
}

/// "Needs attention" with the Reviews section beside or below it.
struct HomeNeedsAttentionAndReviews<NeedsAttention: View>: View, ThemedView {
    let isBeside: Bool
    let sectionStyle: HomeSectionStyle
    let open: (_ taskID: UUID, _ tabID: UUID) -> Void
    let select: (_ taskID: UUID) -> Void
    @ViewBuilder let needsAttention: () -> NeedsAttention
    @Environment(\.theme) var theme
    @State private var store = ReviewQueueStore.shared

    var body: some View {
        let beside = store.hasRepositories && isBeside
        // One layout for both arrangements keeps "Needs attention"'s
        // identity, and its state, across the width threshold.
        let layout = beside
            ? AnyLayout(HStackLayout(alignment: .top, spacing: HomeReviewsLayout.columnSpacing))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 32))
        layout {
            needsAttention()
                .frame(width: beside ? dimensions.contentWidth : nil, alignment: .leading)
            if store.hasRepositories {
                // Beside, the column's own edge is the gap "Needs attention"
                // hangs into, so its header can't bleed past it.
                HomeReviewsSection(
                    store: store,
                    style: beside ? HomeSectionStyle(bleed: 0, reveal: sectionStyle.reveal, endReveal: sectionStyle.endReveal) : sectionStyle,
                    open: open,
                    select: select
                )
                    .frame(width: beside ? HomeReviewsLayout.columnWidth : nil, alignment: .leading)
            }
        }
        .fixedSize(horizontal: beside, vertical: false)
    }
}

/// Keeps `ReviewQueueStore` tracking the projects of `tasks` and the
/// configured ones, and polling, while the view is on screen.
private struct HomeReviewsTracking: ViewModifier {
    let tasks: [WorkTask]
    @State private var store = ReviewQueueStore.shared
    @State private var settings = AppSettings.shared

    private struct Inputs: Equatable {
        let repoPaths: [String]
        let configuration: ProjectsConfiguration
    }

    func body(content: Content) -> some View {
        let inputs = Inputs(
            repoPaths: Array(Set(tasks.flatMap(\.tabRepositories))).sorted(),
            configuration: settings.projectsConfiguration
        )
        content.task(id: inputs) {
            await store.track(repoPaths: inputs.repoPaths, configuration: inputs.configuration)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(ReviewQueueStore.pollInterval))
                guard !Task.isCancelled else { return }
                store.refreshIfDue()
            }
        }
    }
}

extension View {
    func homeReviewsTracking(tasks: [WorkTask]) -> some View {
        modifier(HomeReviewsTracking(tasks: tasks))
    }
}

private struct HomeReviewsSection: View {
    let store: ReviewQueueStore
    let style: HomeSectionStyle
    let open: (_ taskID: UUID, _ tabID: UUID) -> Void
    let select: (_ taskID: UUID) -> Void
    @Environment(\.modelContext) private var context
    @AppStorage("homeReviewsExpanded") private var isExpanded = true

    var body: some View {
        HomeSection(
            title: "Reviews",
            header: .collapsible(.init(
                id: AccessibilityID.homeReviewsHeader, isExpanded: $isExpanded,
                emphasis: .primary, itemCount: ReviewQueueList.rowCount(of: store)
            )),
            style: style,
            count: ReviewQueueList.elementCount(of: store)
        ) { transition in
            ReviewQueueList(
                store: store, isCollapsible: true, transition: transition,
                actions: ReviewQueueRowActions(open: openRow, openInPlume: { openInPlume($0.pullRequest) })
            )
        }
        .plumeID(AccessibilityID.homeReviewsSection, value: ReviewQueueList.stateValue(of: store))
    }

    private func openRow(_ row: ReviewQueue.Row) {
        let pull = row.pullRequest
        let root = store.root(for: pull.reference)
        switch ReviewQueueRouting.choice(for: pull, root: root) {
        case .nowhere:
            return
        case .browser(let url):
            NSWorkspace.shared.open(url)
        case .plume:
            openInPlume(pull)
        }
    }

    private func openInPlume(_ pull: ReviewQueue.PullRequest) {
        let opened = HomeReviewOpening.reviewTab(for: pull, root: store.root(for: pull.reference), in: context)
        if opened.isNewTask {
            select(opened.task.id)
        } else {
            open(opened.task.id, opened.tab.id)
        }
    }
}

/// Opens a pull request from Home in a review tab: the one some task
/// already has for it, else a new task holding only that tab.
enum HomeReviewOpening {
    static func reviewTab(
        for pull: ReviewQueue.PullRequest,
        root: String?,
        in context: ModelContext
    ) -> (task: WorkTask, tab: TaskTab, isNewTask: Bool) {
        let target = ReviewTarget.pullRequest(pull.reference)
        let tasks = ((try? context.fetch(FetchDescriptor<WorkTask>())) ?? []).filter { !$0.isArchived }
        for task in tasks {
            if let tab = task.orderedLiveTabs.first(where: { $0.kind == .review && $0.reviewTarget == target }) {
                TaskStore.selectTab(tab, in: task)
                return (task, tab, false)
            }
        }
        let task = TaskStore.createTask(
            in: context,
            title: pull.entry.title,
            siblings: tasks.filter { $0.group == nil },
            firstTab: .review
        )
        let tab = task.tabs[0]
        tab.reviewTarget = target
        if let root {
            tab.workspace = .directory(root, repoPath: ProjectRoot.repositoryDirectory(forRoot: root))
        }
        return (task, tab, true)
    }
}
