import SwiftUI
import SwiftData

struct TaskDetailView: View {
    @Bindable var task: WorkTask
    let showsAgentProviders: Bool
    @Environment(\.modelContext) private var context
    @Environment(\.openTaskTab) private var openTaskTab

    /// Where the divider is while it is being dragged, written to the task
    /// once on release rather than on every pointer move. Held here so the
    /// strips follow the drag along with the content.
    @State private var draggedFraction: Double?
    @State private var openingOwner = UUID()

    var body: some View {
        HStack(spacing: 0) {
            tabs
            // A file clicked in the pane would open a local-diff tab in the surface.
            if ReviewPaneVisibility.shared.isShown && AppSettings.shared.labsReviewEnabled && !task.isSurface {
                Divider()
                ReviewDetailPane(task: task)
                    .frame(width: 300)
            }
        }
        .background(WindowProbe { window in
            PullRequestOpening.shared.setWindow(window, for: openingOwner)
            MarkdownTabOpening.shared.setWindow(window, for: openingOwner)
            WebTabOpening.shared.setWindow(window, for: openingOwner)
        })
        .onChange(of: task.id, initial: true) { old, _ in
            registerPullRequestOpening()
            if old != task.id, MarkdownOpenPrompt.shared.request?.taskID == old { MarkdownOpenPrompt.shared.dismiss() }
        }
        .onAppear { registerPullRequestOpening() }
        .onDisappear {
            PullRequestOpening.shared.unregister(owner: openingOwner)
            MarkdownTabOpening.shared.unregister(owner: openingOwner)
            WebTabOpening.shared.unregister(owner: openingOwner)
        }
        .navigationTitle(TitleStore.shared.displayTitle(for: task))
        .sheet(isPresented: openPullRequestPromptShown) {
            OpenPullRequestSheet(task: task)
        }
    }

    private func registerPullRequestOpening() {
        if task.isSurface {
            MarkdownTabOpening.shared.suspend(owner: openingOwner)
            WebTabOpening.shared.suspend(owner: openingOwner)
        } else {
            MarkdownTabOpening.shared.register(owner: openingOwner) { [task, context] path in
                TaskStore.openMarkdownTab(path: path, in: task, context: context)
            }
            WebTabOpening.shared.register(owner: openingOwner) { [task, context] url, besideTab in
                TaskStore.openWebTab(url: url, besideTab: besideTab, in: task, context: context)
            }
        }
        PullRequestOpening.shared.register(owner: openingOwner) { [task, context, openTaskTab] reference in
            guard task.isReviewsSurface else {
                ReviewNavigation.openPullRequest(reference, in: task, context: context)
                return
            }
            let opened = ReviewQueueOpening.open(
                reference, root: ReviewQueueStore.shared.root(for: reference), in: context
            )
            if opened.task.id != task.id { openTaskTab?(opened.task.id, opened.tab.id) }
        }
    }

    private var openPullRequestPromptShown: Binding<Bool> {
        Binding(
            get: { OpenPullRequestPrompt.shared.taskID == task.id },
            set: { if !$0 { OpenPullRequestPrompt.shared.taskID = nil } }
        )
    }

    private var tabs: some View {
        GeometryReader { proxy in
            let panes = task.panes
            let shown = task.paneTabIDs(in: panes)
            let committed = layout(panes: panes.count, fraction: task.splitFraction, width: proxy.size.width)
            let live = draggedFraction.map { layout(panes: panes.count, fraction: $0, width: proxy.size.width) } ?? committed
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(live.panes.indices, id: \.self) { pane in
                        if pane > 0 {
                            Rectangle()
                                .fill(.separator)
                                .frame(width: SplitLayout.dividerWidth)
                        }
                        TabStripView(
                            task: task,
                            pane: pane,
                            paneCount: panes.count,
                            tabs: panes.indices.contains(pane) ? panes[pane] : [],
                            shown: Set(shown),
                            showsAgentProviders: showsAgentProviders
                        )
                        .frame(width: live.panes[pane].width)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Divider()
                TabContentView(
                    task: task,
                    panes: panes,
                    shown: shown,
                    layout: live,
                    committedLayout: committed,
                    draggedFraction: $draggedFraction
                )
                .overlay { MarkdownOpenPaletteHost(task: task) }
            }
        }
    }

    private func layout(panes: Int, fraction: Double, width: CGFloat) -> SplitLayout {
        SplitLayout(paneCount: panes, fraction: fraction, width: width, minimumPaneWidth: WindowMetrics.paneMinimumWidth)
    }
}
