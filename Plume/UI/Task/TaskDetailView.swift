import SwiftUI
import SwiftData

struct TaskDetailView: View {
    @Bindable var task: WorkTask
    let showsAgentProviders: Bool
    @Environment(\.modelContext) private var context
    @Environment(\.openTaskTab) private var openTaskTab

    /// Held here so the strips follow the drag along with the content.
    @State private var dividerDrag = SplitDividerDrag()
    @State private var splitOpening = SplitOpening()
    @State private var paneResize = PaneResize()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var openingOwner = UUID()
    /// The task whose tab content is mounted. A switch changes the strip
    /// first, then unmounts the old content in the next turn and mounts the
    /// new content in the one after, so no turn does two of the three.
    @State private var contentTask: WorkTask?
    @State private var contentRequest = ContentMountRequest()
    @State private var readinessOwner = UUID()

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
            paneResize.controller = SwitchTransitionController.controller(for: window)
            PullRequestOpening.shared.setWindow(window, for: openingOwner)
            IssueTabOpening.shared.setWindow(window, for: openingOwner)
            FileTabOpening.shared.setWindow(window, for: openingOwner)
            ContentReadiness.shared.setWindow(window.map(ObjectIdentifier.init), for: readinessOwner)
            WebTabOpening.shared.setWindow(window, for: openingOwner)
        })
        .onChange(of: task.id, initial: true) { old, _ in
            registerPullRequestOpening()
            if old != task.id, MarkdownOpenPrompt.shared.request?.taskID == old { MarkdownOpenPrompt.shared.dismiss() }
        }
        .onAppear { registerPullRequestOpening() }
        .onChange(of: task.id, initial: true) { old, new in
            if old != new { ContentReadiness.shared.setContent(nil, mountedBy: readinessOwner) }
            mountContent(of: task)
        }
        .onAppear { if contentTask == nil { mountContent(of: task) } }
        .onDisappear {
            paneResize.cancel()
            ContentReadiness.shared.setContent(nil, mountedBy: readinessOwner)
            ContentReadiness.shared.setWindow(nil, for: readinessOwner)
            contentRequest.taskID = nil
            contentTask = nil
            PullRequestOpening.shared.unregister(owner: openingOwner)
            IssueTabOpening.shared.unregister(owner: openingOwner)
            FileTabOpening.shared.unregister(owner: openingOwner)
            WebTabOpening.shared.unregister(owner: openingOwner)
        }
        .environment(\.openIssueTab) { target in
            guard AppSettings.shared.labsIssuesEnabled, !task.isReviewsSurface else { return }
            openIssue(target)
        }
        .onChange(of: task.id) { dividerDrag.clear() }
        .background { SnapSpringClock(spring: dividerDrag.spring) }
        .background { SnapSpringClock(spring: splitOpening.spring) }
        .navigationTitle(TitleStore.shared.displayTitle(for: task))
        .sheet(isPresented: openPullRequestPromptShown) {
            OpenPullRequestSheet(task: task)
        }
    }

    private func openIssue(_ target: IssueTabTarget) {
        let opened = TaskStore.openIssueTab(for: target, in: task, context: context)
        if let owner = opened.task, owner.id != task.id { openTaskTab?(owner.id, opened.id) }
    }

    private func registerPullRequestOpening() {
        if task.isSurface {
            FileTabOpening.shared.suspend(owner: openingOwner)
            WebTabOpening.shared.suspend(owner: openingOwner)
        } else {
            FileTabOpening.shared.register(owner: openingOwner) { [task, context] path, besideTab in
                TaskStore.openLinkedFileTab(path: path, in: task, besideTab: besideTab, context: context)
            }
            WebTabOpening.shared.register(owner: openingOwner) { [task, context] url, besideTab in
                TaskStore.openWebTab(url: url, besideTab: besideTab, in: task, context: context)
            }
        }
        if task.isReviewsSurface {
            IssueTabOpening.shared.suspend(owner: openingOwner)
        } else {
            IssueTabOpening.shared.register(owner: openingOwner) { openIssue($0) }
        }
        guard !task.isIssuesSurface else {
            PullRequestOpening.shared.suspend(owner: openingOwner)
            return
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
            let maximized = TaskStore.maximizedPane(in: task)
            let committed = layout(panes: panes.count, fraction: task.splitFraction, width: proxy.size.width)
            let drag = dividerDrag.taskID == task.id ? dividerDrag : nil
            let shownTabs = panes.compactMap { pane in pane.first { shown.contains($0.id) } }
            let shownByPane = SplitOpening.Panes(taskID: task.id, shown: shownTabs.map(\.id))
            let opening = maximized == nil ? splitOpening.frame(for: shownByPane, reduceMotion: reduceMotion) : nil
            let dragged = (drag?.rawFraction.map { layout(panes: panes.count, fraction: $0, width: proxy.size.width) } ?? committed)
                .movingDivider(by: drag?.offset ?? 0)
            let live = opening.map { dragged.opening(narrowingPane: $0.narrowingPane, progress: $0.progress) }
                ?? dragged.maximizing(maximized)
            let current = PaneResizePlan.State(
                panes: shownByPane, layout: committed.maximizing(maximized), height: proxy.size.height,
                chatTabIDs: shownTabs.filter { ContentReadiness.Target.kind(of: $0) == .chat }.map(\.id)
            )
            VStack(spacing: 0) {
                SwitchStripHost {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            ForEach(live.visiblePanes, id: \.self) { pane in
                                if live.isSplit && pane > 0 {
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
                                ) {
                                    let target = committed.maximizing(maximized == pane ? nil : pane)
                                    paneResize.prepare(from: current, to: target, reduceMotion: reduceMotion)
                                    TaskStore.toggleMaximizePane(pane, in: task)
                                }
                                .frame(width: live.panes[pane].width)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .offset(x: live.panes[0].x)
                        .frame(width: proxy.size.width, alignment: .leading)
                        // Only an opening split overflows; a tab drag may draw past the edge.
                        .clipShape(Rectangle().inset(by: opening == nil ? -proxy.size.width : 0))
                        Divider()
                    }
                }
                Group {
                    if let contentTask, !contentTask.isDeleted {
                        // One call for both tasks, so the outgoing content
                        // keeps its identity through the strip's turn.
                        let isOutgoing = contentTask !== task
                        let outgoing = isOutgoing ? outgoingLayout(of: contentTask, width: proxy.size.width) : nil
                        TabContentView(
                            task: contentTask,
                            panes: outgoing?.panes ?? panes,
                            shown: outgoing?.shown ?? TabVisibility.onScreen(
                                TabContentHold.shared.shown(for: task.id) ?? shown, maximizedPane: maximized
                            ),
                            layout: outgoing?.layout ?? live,
                            committedLayout: outgoing?.layout ?? committed,
                            dividerDrag: isOutgoing ? nil : dividerDrag,
                            opening: isOutgoing ? nil : opening,
                            showsFocusBar: !paneResize.isRestoringFocusBar,
                            onDividerDragBegan: {
                                splitOpening.stop()
                                paneResize.cancel()
                            }
                        )
                        .clipShape(Rectangle().inset(by: opening == nil ? -proxy.size.width : 0))
                        .environment(\.contentReadinessOwner, readinessOwner)
                    } else {
                        Color.clear
                    }
                }
                .background {
                    TabSwitchTransitionAnchor(task: task, layout: live) {
                        paneResize.prepare(from: current, to: committed, reduceMotion: reduceMotion)
                    }
                }
                .overlay { MarkdownOpenPaletteHost(task: task) }
            }
            .onChange(of: shownByPane, initial: true) { _, panes in
                splitOpening.update(panes, reduceMotion: reduceMotion)
            }
            .onChange(of: current) { old, new in
                if old.layout.isSplit && maximized != nil { splitOpening.stop() }
                paneResize.update(from: old, to: new, task: task, reduceMotion: reduceMotion,
                                  tint: ThemeChrome.accent(for: colorScheme, isActive: appearsActive))
            }
        }
    }

    /// The task being left, as it was, for the turn that changes the strip.
    private func outgoingLayout(of outgoing: WorkTask, width: CGFloat) -> (panes: [[TaskTab]], shown: [UUID], layout: SplitLayout) {
        let panes = outgoing.panes
        let maximized = TaskStore.maximizedPane(in: outgoing)
        let shown = TabVisibility.onScreen(outgoing.paneTabIDs(in: panes), maximizedPane: maximized)
        let committed = layout(panes: panes.count, fraction: outgoing.splitFraction, width: width)
        return (panes, shown, committed.maximizing(maximized))
    }

    private func mountContent(of incoming: WorkTask) {
        let taskID = incoming.id
        guard contentRequest.taskID != taskID else { return }
        contentRequest.taskID = taskID
        let request = contentRequest
        let mount: @MainActor () -> Void = {
            guard request.taskID == taskID else { return }
            contentTask = incoming
            ContentReadiness.shared.setContent(taskID, mountedBy: readinessOwner)
        }
        AfterCommit.perform {
            guard request.taskID == taskID else { return }
            guard contentTask != nil else { return mount() }
            contentTask = nil
            AfterCommit.perform(mount)
        }
    }

    private func layout(panes: Int, fraction: Double, width: CGFloat) -> SplitLayout {
        SplitLayout(paneCount: panes, fraction: fraction, width: width, minimumPaneWidth: WindowMetrics.paneMinimumWidth)
    }
}

/// The task the latest switch asked to mount, so a mount a newer switch
/// overtook does nothing.
@MainActor
private final class ContentMountRequest {
    var taskID: UUID?
}
