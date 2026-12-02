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
    @ViewBuilder let needsAttention: () -> NeedsAttention
    @Environment(\.theme) var theme
    @State private var store = ReviewQueueStore.shared

    var body: some View {
        let showsReviews = store.showsQueue
        let beside = showsReviews && isBeside
        // One layout for both arrangements keeps "Needs attention"'s
        // identity, and its state, across the width threshold.
        let layout = beside
            ? AnyLayout(HStackLayout(alignment: .top, spacing: HomeReviewsLayout.columnSpacing))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 32))
        layout {
            needsAttention()
                .frame(width: beside ? dimensions.contentWidth : nil, alignment: .leading)
            if showsReviews {
                // Beside, the column's own edge is the gap "Needs attention"
                // hangs into, so its header can't bleed past it.
                HomeReviewsSection(
                    store: store,
                    style: beside ? HomeSectionStyle(bleed: 0, reveal: sectionStyle.reveal, endReveal: sectionStyle.endReveal) : sectionStyle,
                    open: open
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
        let isEnabled: Bool
        let repoPaths: [String]
        let configuration: ProjectsConfiguration
    }

    func body(content: Content) -> some View {
        let inputs = Inputs(
            isEnabled: store.isLabEnabled,
            repoPaths: Array(Set(tasks.flatMap(\.tabRepositories))).sorted(),
            configuration: settings.projectsConfiguration
        )
        // A changed input cancels the running loop, so turning the lab off
        // stops the polling.
        content.task(id: inputs) {
            guard inputs.isEnabled else { return }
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
        let opened = ReviewQueueOpening.open(pull, root: store.root(for: pull.reference), in: context)
        open(opened.task.id, opened.tab.id)
    }
}
