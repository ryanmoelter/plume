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
                HomeReviewsSection(store: store, open: open, select: select)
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

private struct HomeReviewsSection: View, ThemedView {
    let store: ReviewQueueStore
    let open: (_ taskID: UUID, _ tabID: UUID) -> Void
    let select: (_ taskID: UUID) -> Void
    @Environment(\.theme) var theme
    @Environment(\.modelContext) private var context

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Reviews")
                .font(typography.bodyLarge.font)
                .emphasis(.primary)
                .padding(.horizontal, HomeReviewRow.horizontalPadding)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 4)
            content
        }
        .plumeID(AccessibilityID.homeReviewsSection, value: stateValue)
    }

    @ViewBuilder
    private var content: some View {
        if let queue = store.queue, !queue.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(ReviewQueue.Group.allCases, id: \.self) { group in
                    let rows = queue.rows(in: group)
                    if !rows.isEmpty {
                        HomeReviewGroup(group: group, rows: rows, open: openRow)
                    }
                }
                if let failure = store.failureMessage {
                    message(
                        store.isStale ? "Couldn't refresh reviews: \(failure)" : "Some reviews couldn't load: \(failure)",
                        id: AccessibilityID.homeReviewsError
                    )
                }
            }
        } else if store.queue != nil, store.failureMessage == nil {
            message("Nothing to review.", id: AccessibilityID.homeReviewsEmptyState)
        } else if let failure = store.failureMessage {
            message("Couldn't load reviews: \(failure)", id: AccessibilityID.homeReviewsError)
        } else {
            message("Loading reviews…", id: AccessibilityID.homeReviewsLoading)
        }
    }

    private var stateValue: String {
        if let queue = store.queue {
            let counts = ReviewQueue.Group.allCases.map { "\($0.rawValue): \(queue.rows(in: $0).count)" }.joined(separator: ", ")
            return counts + (store.isPartial ? ", partial" : "") + (store.isStale ? ", failed" : "")
        }
        return store.failureMessage == nil ? "loading" : "failed"
    }

    private func message(_ text: String, id: String) -> some View {
        Text(text)
            .font(typography.body.font)
            .emphasis(.secondary)
            .lineLimit(2)
            .padding(.horizontal, HomeReviewRow.horizontalPadding)
            .plumeID(id)
    }

    private static var rowsAreFixtures: Bool {
        #if DEBUG
        ReviewQueueFixture.isActive
        #else
        false
        #endif
    }

    private func openRow(_ row: ReviewQueue.Row) {
        let pull = row.pullRequest
        let root = store.root(for: pull.reference)
        let settings = AppSettings.shared
        let labEnabled = settings.labsReviewEnabled
        guard let url = URL(string: pull.entry.url) else { return }
        if Self.rowsAreFixtures {
            // A fixture's URL names no real pull request, so it opens only
            // in Plume, against the fake GitHub backend.
            guard labEnabled else { return }
        } else {
            let destination = settings.projectsConfiguration.resolvedPullRequestDestination(forRoot: root, labEnabled: labEnabled)
            guard PullRequestRouting.shouldOpenInPlume(url: url, labEnabled: labEnabled, destination: destination) else {
                NSWorkspace.shared.open(destination.openingURL(for: url))
                return
            }
        }
        let opened = HomeReviewOpening.reviewTab(for: pull, root: root, in: context)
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

private struct HomeReviewGroup: View, ThemedView {
    let group: ReviewQueue.Group
    let rows: [ReviewQueue.Row]
    let open: (ReviewQueue.Row) -> Void
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage private var isExpanded: Bool
    @State private var isHovered = false

    init(group: ReviewQueue.Group, rows: [ReviewQueue.Row], open: @escaping (ReviewQueue.Row) -> Void) {
        self.group = group
        self.rows = rows
        self.open = open
        _isExpanded = AppStorage(wrappedValue: true, "homeReviews.\(group.rawValue).expanded")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isExpanded {
                ForEach(rows) { row in
                    HomeReviewRow(row: row, group: group) { open(row) }
                        .transition(.opacity)
                }
            }
        }
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : HomeSectionReveal.chevron) { isExpanded.toggle() }
    }

    private var header: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Text(group.title)
                    .font(typography.caption.semibold)
                Image(systemName: "chevron.right")
                    .font(typography.caption.font)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                if !isExpanded {
                    Text(rows.count, format: .number)
                        .font(typography.caption.font)
                        .monospacedDigit()
                        .emphasis(.subtle)
                }
                Spacer(minLength: 0)
            }
            .emphasis(.secondary)
            .padding(.horizontal, HomeReviewRow.horizontalPadding)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: SidebarMetrics.selectionCornerRadius)
                    .fill(isHovered ? Color.chatSurface(.backgroundTint, colorScheme: colorScheme) : .clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isHeader)
        .plumeHover { isHovered = $0 }
        .plumeID(
            AccessibilityID.homeReviewsGroupHeader,
            label: group.rawValue,
            value: isExpanded ? "expanded" : "collapsed",
            invoke: toggle
        )
    }
}

private struct HomeReviewRow: View, ThemedView {
    static let horizontalPadding: CGFloat = 10

    let row: ReviewQueue.Row
    let group: ReviewQueue.Group
    let action: () -> Void
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var summary: PullRequestSummary { PullRequestSummary(row.pullRequest.entry) }

    private var detail: String {
        let reference = row.pullRequest.reference
        return [
            "\(reference.owner)/\(reference.repo) \(reference.numberLabel)",
            group == .authored ? nil : row.pullRequest.author,
            row.stacked.isEmpty ? nil : "+\(row.stacked.count) stacked",
        ].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                PullRequestGlyphImage(glyph: PullRequestRowContent.leading(summary))
                    .font(typography.caption.font)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.pullRequest.entry.title)
                        .font(typography.body.font)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(detail)
                        .font(typography.caption.font)
                        .emphasis(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    ForEach(PullRequestRowContent.trailing(summary), id: \.self) { glyph in
                        PullRequestGlyphImage(glyph: glyph)
                    }
                }
                .font(typography.caption.font)
            }
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: SidebarMetrics.selectionCornerRadius)
                    .fill(isHovered ? Color.chatSurface(.backgroundTint, colorScheme: colorScheme) : .clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(row.pullRequest.entry.url)
        .plumeHover { isHovered = $0 }
        .plumeID(
            AccessibilityID.homeReviewRow,
            label: row.pullRequest.reference.shorthand,
            value: row.stacked.isEmpty ? group.rawValue : "\(group.rawValue), stack of \(row.stackSize)",
            invoke: action
        )
    }
}
