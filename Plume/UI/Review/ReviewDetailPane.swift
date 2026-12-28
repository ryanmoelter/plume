import Observation
import SwiftData
import SwiftUI

/// Whether the task-level review pane is open. Window-wide and in memory: the
/// spike only needs to try the layout.
@MainActor
@Observable
final class ReviewPaneVisibility {
    static let shared = ReviewPaneVisibility()
    var isShown = false
}

enum ReviewNavigation {
    /// The task's review of its own folder, which the pane stands in for.
    static func localReviewTab(in task: WorkTask) -> TaskTab? {
        task.orderedLiveTabs.first { $0.kind == .review && $0.reviewTarget == .local }
    }

    /// Selects the task's review tab, adding one if it has none. The tab
    /// replaces the pane, which shows the same review.
    @discardableResult
    static func openLocalReview(in task: WorkTask, context: ModelContext) -> TaskTab {
        ReviewPaneVisibility.shared.isShown = false
        if let existing = localReviewTab(in: task) {
            TaskStore.selectTab(existing, in: task)
            return existing
        }
        return TaskStore.addTab(to: task, kind: .review, in: context)
    }

    /// Shows `path` in the task's review tab.
    static func open(path: String, in task: WorkTask, context: ModelContext) {
        let tab = openLocalReview(in: task, context: context)
        // A tab with no folder follows the task's selection, so the folder
        // it shows is known only once it is selected.
        if let directory = TabDirectoryStore.shared.reviewDirectory(for: tab, in: task) {
            ReviewStore.shared.model(for: directory).reveal(path)
        }
    }

    @discardableResult
    static func openPullRequest(_ reference: PullRequestReference, in task: WorkTask, context: ModelContext) -> TaskTab {
        ReviewPaneVisibility.shared.isShown = false
        return TaskStore.openReviewTab(for: .pullRequest(reference), in: task, context: context)
    }
}

/// The task folder's file tree, beside the tabs and outside any one of them.
struct ReviewDetailPane: View {
    let task: WorkTask

    var body: some View {
        Group {
            if let directory = TabDirectoryStore.shared.reviewDirectory(for: ReviewNavigation.localReviewTab(in: task), in: task) {
                ReviewDetailPaneContent(task: task, model: ReviewStore.shared.model(for: directory))
                    .id(directory)
            } else {
                ContentUnavailableView("No Folder", systemImage: "folder")
            }
        }
        .plumeTheme(bodySize: CGFloat(AppSettings.defaultChatFontSize), setsAmbientFont: false)
        .plumeID(AccessibilityID.reviewDetailPane)
    }
}

private struct ReviewDetailPaneContent: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.modelContext) private var context
    let task: WorkTask
    let model: ReviewModel

    @State private var changedOnly = false
    /// Folders the reader flipped from their default, which is open when the
    /// folder holds a change and closed otherwise.
    @State private var flipped: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text((model.directory as NSString).lastPathComponent)
                    .font(typography.caption.font.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Toggle("Changed files only", isOn: $changedOnly)
                    .toggleStyle(.checkbox)
                    .font(typography.caption.font)
                    .plumeID(
                        AccessibilityID.reviewChangedOnlyToggle,
                        value: changedOnly ? "on" : "off",
                        invoke: { changedOnly.toggle() }
                    )
            }
            .padding(.horizontal, Spacing.s)
            .padding(.top, Spacing.xs)
            HStack {
                ReviewBasePicker(model: model)
                Spacer()
            }
            .padding(.horizontal, Spacing.s)
            .padding(.bottom, Spacing.xs)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let summaries = Dictionary(model.files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
                    ForEach(rows) { row in
                        self.row(row, summary: summaries[row.node.path])
                    }
                }
                .padding(.vertical, Spacing.xxs)
            }
        }
        .onAppear { model.retain() }
        .onDisappear { model.release() }
    }

    private var tree: ReviewFileTree { changedOnly ? model.changedTree : model.tree }

    private var rows: [ReviewFileTree.Row] {
        let tree = tree
        let changedOnly = changedOnly
        return tree.visibleRows { path in
            if changedOnly { return true }
            let hasChanges = tree.changedDescendants[path] != nil
            return hasChanges != flipped.contains(path)
        }
    }

    private func row(_ row: ReviewFileTree.Row, summary: DiffFileSummary?) -> some View {
        let node = row.node
        let change = tree.changes[node.path]
        let changedBelow = tree.changedDescendants[node.path]
        let isSelected = node.path == model.selectedPath
        return Button {
            if node.isDirectory {
                if flipped.contains(node.path) { flipped.remove(node.path) } else { flipped.insert(node.path) }
            } else if change != nil {
                ReviewNavigation.open(path: node.path, in: task, context: context)
            }
        } label: {
            HStack(spacing: Spacing.xxs) {
                Image(systemName: node.isDirectory ? (row.isExpanded ? "chevron.down" : "chevron.right") : "doc")
                    .font(.system(size: 9))
                    .frame(width: 12)
                    .emphasis(.subtle)
                Text(node.name)
                    .lineLimit(1)
                    .foregroundStyle(change.map { ReviewChangeBadge.color(for: $0, in: colors) } ?? (changedBelow != nil ? colors.foreground : colors.foreground.opacity(0.6)))
                Spacer(minLength: Spacing.xxs)
                if let change {
                    if let summary { ReviewChangeMagnitudeView(file: summary) }
                    ReviewChangeBadge(kind: change)
                } else if let changedBelow {
                    Text("\(changedBelow)")
                        .font(typography.caption.mono)
                        .foregroundStyle(colors.attention)
                }
            }
            .font(typography.caption.font)
            .padding(.leading, CGFloat(row.depth) * Spacing.s + Spacing.xs)
            .padding(.trailing, Spacing.xs)
            .padding(.vertical, Spacing.xxxs)
            .contentShape(.rect)
            .background(isSelected ? colors.selection : .clear, in: .rect(cornerRadius: CornerRadius.small))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Spacing.xxs)
        .plumeID(
            AccessibilityID.reviewTreeRow,
            label: node.path,
            value: change?.rawValue ?? (changedBelow.map { "\($0) changed" })
        )
    }
}
