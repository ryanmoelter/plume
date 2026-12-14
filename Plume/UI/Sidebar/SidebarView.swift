import AppKit
import SwiftUI
import SwiftData

struct SidebarView: View {
    @Environment(\.modelContext) private var context
    @Binding var selection: SidebarSelection?

    @Query(filter: WorkTask.listedPredicate, sort: \WorkTask.orderIndex)
    private var tasks: [WorkTask]
    @Query(sort: \TaskGroup.orderIndex)
    private var groups: [TaskGroup]

    @Binding var archiveShown: Bool
    let showsAgentProviders: Bool
    /// Both delete and archive can touch a Plume-owned worktree, so
    /// `MainWindow` owns the shared confirmation dialog and this view only
    /// asks it to run one.
    let requestArchive: (WorkTask) -> Void
    let requestDelete: (WorkTask) -> Void
    let newAgentTask: () -> Void
    let newTerminalTask: () -> Void
    let search: ConversationSearchModel

    /// The group just created, whose popover opens with its name selected.
    @State private var newGroupID: UUID?
    /// The group or task whose appearance popover is open.
    @State private var appearanceEditingID: UUID?
    @Environment(\.theme) private var theme
    /// Each row and header's height, so a drop can tell which half it is over.
    @State private var dropTargetHeights: [UUID: CGFloat] = [:]
    /// Only ever set true. Setting a `FocusState` false resigns whatever is
    /// first responder at that moment.
    @FocusState private var isListFocused: Bool
    @Environment(\.openTaskTab) private var openTaskTab

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if search.isActive {
                            SidebarSearchResults(model: search)
                                .transition(.sidebarSearchSwap)
                        } else {
                            Group {
                                ForEach(groups) { group in
                                    groupHeader(group)
                                        .padding(.top, SidebarMetrics.headerTopSpacing)
                                    if group.isExpanded {
                                        taskRows(in: tasksFor(group))
                                    }
                                }

                                Text("Ungrouped")
                                    .sidebarSectionHeader()
                                    .padding(.top, SidebarMetrics.headerTopSpacing)
                                taskRows(in: ungroupedTasks)
                            }
                            .transition(.sidebarSearchSwap)
                        }
                    }
                    .animation(.easeOut(duration: 0.15), value: search.isActive)
                    .sidebarSelectionWashHost(
                        holdsSelection: search.isActive ? search.selectedRowID != nil : selection?.taskID != nil
                    )
                    .padding(.horizontal, SidebarMetrics.listHorizontalInset)
                    .padding(.bottom, SidebarMetrics.rowVerticalPadding)
                }
                // Bars rather than insets, so the tasks scrolling under them
                // get the scroll edge effect.
                .safeAreaBar(edge: .top) { pinnedRows }
                .safeAreaBar(edge: .bottom) { SidebarFooter(archiveShown: $archiveShown) }
                .onChange(of: selection) { _, selection in
                    guard let task = tasks.first(where: { $0.id == selection?.taskID }) else { return }
                    withAnimation { proxy.scrollTo(task.sidebarRowID) }
                }
                .controlSidebarReveal(proxy: proxy) { id in tasks.first { $0.id == id }?.sidebarRowID }
                .onChange(of: search.selectedRowID) { _, id in
                    guard let id else { return }
                    proxy.scrollTo(id)
                }
                .onChange(of: focusedTabID) { _, id in search.focusedTabDidChange(to: id) }
            }
            // Hand-built because `List(.sidebar)` paints its own accent
            // highlight on a row selected from code or right-clicked, with no
            // way to turn it off. The arrow keys and Delete need focus, so a
            // row claims it on tap.
            .focusable()
            .focused($isListFocused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                switch direction {
                case .up: moveSelection(by: -1)
                case .down: moveSelection(by: 1)
                default: break
                }
            }
            .onDeleteCommand {
                guard let task = tasks.first(where: { $0.id == selection?.taskID }) else { return }
                switch KeyboardRemoval.verbForDeleteKey(hasNeverStarted: task.hasNeverStarted) {
                case .archive: requestArchive(task)
                case .delete: requestDelete(task)
                }
            }
            .toolbar {
                ToolbarItem {
                    Menu {
                        Button("New Agent Task", systemImage: "bubble.left.and.bubble.right", action: newAgentTask)
                            .keyboardShortcut(AppSettings.shared.shortcutBindings[.newTask])
                        Button("New Terminal Task", systemImage: "apple.terminal", action: newTerminalTask)
                            .keyboardShortcut(AppSettings.shared.shortcutBindings[.newTerminalTask])
                        Divider()
                        Button("New Group", systemImage: "rectangle.3.group") {
                            let group = TaskStore.createGroup(in: context, existing: groups)
                            newGroupID = group.id
                            appearanceEditingID = group.id
                        }
                        .plumeID(AccessibilityID.newGroupButton)
                    } label: {
                        Label("Add", systemImage: "plus")
                            .labelStyle(.iconOnly)
                    } primaryAction: {
                        newAgentTask()
                    }
                    .menuStyle(.borderlessButton)
                    .plumeID(AccessibilityID.newTaskButton)
                }
            }
            .task {
                ConversationSearchService.shared.install { [container = context.container] in
                    ConversationSearchTab.snapshot(in: container.mainContext)
                }
                search.install(
                    open: { [context, openTaskTab] hit, query, opening in
                        ConversationSearchLanding.open(hit, query: query, opening: opening, in: context, openTaskTab: openTaskTab)
                    },
                    origin: { [context, $selection] in ConversationSearchLanding.origin(of: $selection.wrappedValue, in: context) },
                    restore: { [$selection, openTaskTab] in
                        ConversationSearchLanding.restore($0, selection: $selection, openTaskTab: openTaskTab)
                    }
                )
            }
            .overlay {
                if tasks.isEmpty, !search.isActive {
                    ContentUnavailableView {
                        Label("No Tasks", systemImage: "square.stack.3d.up")
                    } description: {
                        Text(AppSettings.shared.shortcutBindings[.newTask].map { "Press \($0.displayName) to start a task." }
                            ?? "Click + to start a task.")
                    } actions: {
                        Menu {
                            ImportSourceMenuItems { source in
                                if !ImportRequest.shared.request(source) { NSSound.beep() }
                            }
                        } label: {
                            Label("Import Conversations…", systemImage: "square.and.arrow.down")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .plumeID(AccessibilityID.sidebarImportMenu)
                    }
                }
            }
        }
    }

    private func groupHeader(_ group: TaskGroup) -> some View {
        GroupSectionHeader(
            group: group,
            isEmpty: tasksFor(group).isEmpty,
            onOpenHome: { composeInGroup(group) },
            onEdit: { appearanceEditingID = group.id }
        )
        .sidebarSectionHeader()
        .plumeID(AccessibilityID.groupHeader, label: group.name)
        .plumeMenuItem(AccessibilityID.groupNewTaskMenuItem, label: group.name) { composeInGroup(group) }
        .popover(isPresented: isEditingAppearance(of: group.id), arrowEdge: .trailing) {
            GroupAppearancePopover(group: group, selectsName: newGroupID == group.id)
        }
        .contextMenu {
            Button("Edit…") { appearanceEditingID = group.id }
                .plumeID(AccessibilityID.groupEditButton, label: group.name)
            Button("New Agent Task in Group…") { composeInGroup(group) }
            Divider()
            Button("Delete Group", role: .destructive) {
                TaskStore.deleteGroup(group, in: context)
            }
        }
        .sidebarDragAndDrop(
            .group(group.id),
            target: .group(group.id),
            heights: $dropTargetHeights
        ) { handleDrop($0, $1, onto: group) }
    }

    @ViewBuilder
    private func taskRows(in sectionTasks: [WorkTask]) -> some View {
        ForEach(sectionTasks, id: \.sidebarRowID) { task in
            TaskRowView(
                task: task,
                isSelected: selection == .task(task.id),
                showsAgentProviders: showsAgentProviders,
                onSelect: { select(task) }
            )
                .equatable()
                .sidebarRow(
                    isSelected: selection == .task(task.id),
                    tintBar: tintBar(for: task),
                    washTint: washTint(for: task),
                    washID: task.id
                )
                .onPress {
                    select(task)
                    TaskRowClick.rowClicked(task)
                }
                // Simultaneous, not exclusive: a plain `.onTapGesture` claims
                // the mouse-down, and the row's drag never starts.
                .simultaneousGesture(TapGesture(count: 2).onEnded { appearanceEditingID = task.id })
                .popover(isPresented: isEditingAppearance(of: task.id), arrowEdge: .trailing) {
                    TaskAppearancePopover(task: task)
                }
                .contextMenu {
                    Button { appearanceEditingID = task.id } label: { Label("Edit…", systemImage: "pencil") }
                        .plainMenuIcon()
                        .plumeID(AccessibilityID.taskEditButton, label: TitleStore.shared.displayTitle(for: task))
                    taskContextMenu(for: task)
                }
                .plumeMenuItem(
                    AccessibilityID.taskArchiveButton,
                    label: TitleStore.shared.displayTitle(for: task),
                    isPresent: !task.hasNeverStarted
                ) { requestArchive(task) }
                .plumeMenuItem(
                    AccessibilityID.taskRemoteControlAllButton,
                    label: TitleStore.shared.displayTitle(for: task),
                    value: TaskRemoteControlAllButton.title(for: task),
                    isPresent: TaskRemoteControlAllButton.isOffered(for: task)
                ) { TaskRemoteControlAllButton.apply(to: task) }
                .plumeMenuItem(
                    AccessibilityID.taskDeleteButton,
                    label: TitleStore.shared.displayTitle(for: task)
                ) { requestDelete(task) }
                .sidebarDragAndDrop(
                    .task(task.id),
                    target: .task(task.id),
                    heights: $dropTargetHeights
                ) { handleDrop($0, $1, onto: task) }
        }
    }

    // MARK: - Drag and drop

    private func handleDrop(_ item: SidebarDragItem, _ placement: SidebarDropPlacement, onto task: WorkTask) {
        switch item {
        case .tab(let id):
            dropTab(id, onto: task)
        case .task(let id):
            moveTask(id, placement, relativeTo: task)
        case .group:
            break
        }
    }

    private func handleDrop(_ item: SidebarDragItem, _ placement: SidebarDropPlacement, onto group: TaskGroup) {
        switch item {
        case .task(let id):
            guard let task = tasks.first(where: { $0.id == id }), task.group?.id != group.id else { return }
            TaskStore.move(task, to: group, siblings: tasksFor(group))
        case .group(let id):
            guard let move = SidebarDropRules.move(id, placement, group.id, in: groups.map(\.id)) else { return }
            TaskStore.moveGroups(groups, from: IndexSet(integer: move.from), to: move.to)
        case .tab:
            break
        }
    }

    /// Moves a tab and its attached children into `task`. Only the SwiftData
    /// relationship and ordering change — never the surface registry keyed by
    /// the tab's id.
    private func dropTab(_ tabID: UUID, onto task: WorkTask) {
        // The Reviews surface's tabs are in no row, so the store finds them.
        guard let tab = tasks.flatMap(\.liveTabs).first(where: { $0.id == tabID }) ?? TaskStore.openTab(tabID, in: context),
              tab.task?.id != task.id
        else { return }
        TaskStore.moveTab(tab, to: task)
    }

    /// Puts the dragged task before or after `target`, joining `target`'s
    /// group first when it comes from another one.
    private func moveTask(_ id: UUID, _ placement: SidebarDropPlacement, relativeTo target: WorkTask) {
        guard let dragged = tasks.first(where: { $0.id == id }) else { return }
        var section = target.group.map(tasksFor) ?? ungroupedTasks
        if dragged.group?.id != target.group?.id {
            TaskStore.move(dragged, to: target.group, siblings: section)
            section.append(dragged)
        }
        guard let move = SidebarDropRules.move(id, placement, target.id, in: section.map(\.id)) else { return }
        TaskStore.move(section, from: IndexSet(integer: move.from), to: move.to)
    }

    private func select(_ task: WorkTask) {
        selection = .task(task.id)
        focusList()
    }

    private func selectHome() {
        selection = .home
        focusList()
    }

    private func selectReviews() {
        selection = .reviews
        focusList()
    }

    /// A press selects before SwiftUI handles its mouse-down, and focus moved
    /// that early keeps the click from counting toward a row's double-click.
    private func focusList() {
        DispatchQueue.main.async { isListFocused = true }
    }

    private func selectIssues() {
        selection = .issues
        focusList()
    }

    private var pinnedRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarSearchField(model: search)
                .padding(.bottom, SidebarMetrics.rowVerticalPadding)

            if !search.isActive {
                SidebarHomeRow(tasks: tasks, isSelected: selection == .home, onSelect: selectHome)
                    .sidebarRow(isSelected: selection == .home, washID: SidebarSelection.home)
                    .onPress(perform: selectHome)
                    .transition(.sidebarSearchSwap)

                if showsReviews {
                    SidebarReviewsRow(isSelected: selection == .reviews, onSelect: selectReviews)
                        .sidebarRow(isSelected: selection == .reviews, washID: SidebarSelection.reviews)
                        .onPress(perform: selectReviews)
                        .transition(.sidebarSearchSwap)
                }

                if AppSettings.shared.labsIssuesEnabled {
                    SidebarIssuesRow(isSelected: selection == .issues, onSelect: selectIssues)
                        .sidebarRow(isSelected: selection == .issues, washID: SidebarSelection.issues)
                        .onPress(perform: selectIssues)
                        .transition(.sidebarSearchSwap)
                }
            }
        }
        .animation(.easeOut(duration: 0.15), value: search.isActive)
        .sidebarSelectionWashHost(holdsSelection: selection == .home || selection == .reviews || selection == .issues)
        .padding(.horizontal, SidebarMetrics.listHorizontalInset)
        .padding(.bottom, SidebarMetrics.pinnedBarBottomPadding)
    }

    private var focusedTabID: UUID? {
        tasks.first { $0.id == selection?.taskID }?.selectedTabID
    }

    private var showsReviews: Bool {
        AppSettings.shared.labsReviewEnabled
    }

    private func tintBar(for task: WorkTask) -> Color? {
        SidebarTaskAppearance(task: task, settings: .shared).barTint
            .flatMap(theme.colors.color(for:))
    }

    private func washTint(for task: WorkTask) -> Color? {
        SidebarTint.effective(for: task).flatMap(theme.colors.color(for:))
    }

    private func isEditingAppearance(of id: UUID) -> Binding<Bool> {
        Binding(
            get: { appearanceEditingID == id },
            set: { isPresented in
                if !isPresented, appearanceEditingID == id {
                    appearanceEditingID = nil
                    newGroupID = nil
                }
            }
        )
    }

    @ViewBuilder
    private func taskContextMenu(for task: WorkTask) -> some View {
        ReadStateButton(tabIDs: task.liveTabs.map(\.id), label: TitleStore.shared.displayTitle(for: task))
        if let tab = TaskRemoteControl.toggleableTab(in: task) {
            TaskRemoteControlToggle(tabID: tab.id)
        }
        if TaskRemoteControlAllButton.isOffered(for: task) {
            TaskRemoteControlAllButton(task: task)
        }
        if !groups.isEmpty || task.group != nil {
            Menu("Move to") {
                ForEach(groups) { group in
                    Button(group.name) {
                        TaskStore.move(task, to: group, siblings: tasksFor(group))
                    }
                    .disabled(task.group?.id == group.id)
                }
                Button("Ungrouped") {
                    TaskStore.move(task, to: nil, siblings: ungroupedTasks)
                }
                .disabled(task.group == nil)
            }
        }
        if !task.hasNeverStarted {
            Button("Archive") { requestArchive(task) }
        }
        legacyPullRequestMenuItems(for: task)
        Divider()
        Button("Delete", role: .destructive) { requestDelete(task) }
    }

    @ViewBuilder
    private func legacyPullRequestMenuItems(for task: WorkTask) -> some View {
        let primary = TaskStore.primaryAgentTab(of: task)
        if primary == nil, AppSettings.shared.showsPullRequestStatus {
            let legacyPins = TaskStore.legacyPinnedPullRequests(of: task)
            if !legacyPins.isEmpty {
                Menu("Unpin Pull Request") {
                    ForEach(legacyPins, id: \.self) { reference in
                        Button("Unpin \(reference.numberLabel)") {
                            TaskStore.unpinLegacyPullRequest(reference, from: task)
                        }
                    }
                }
            }
        }
    }

    /// Every task in the order the sidebar shows them, after the pinned rows.
    private var navigableTasks: [WorkTask] {
        groups.flatMap(tasksFor) + ungroupedTasks
    }

    private func moveSelection(by offset: Int) {
        let destination = SidebarKeyboardNavigation.destination(
            from: selection,
            in: SidebarKeyboardNavigation.entries(
                taskIDs: navigableTasks.map(\.id),
                showsReviews: showsReviews,
                showsIssues: AppSettings.shared.labsIssuesEnabled
            ),
            offset: offset
        )
        if let destination { selection = destination }
    }

    private func tasksFor(_ group: TaskGroup) -> [WorkTask] {
        tasks.filter { $0.group?.id == group.id }
    }

    private var ungroupedTasks: [WorkTask] {
        tasks.filter { $0.group == nil }
    }

    private func composeInGroup(_ group: TaskGroup) {
        HomeComposerTab.shared.compose(inGroup: group.id)
        selection = .home
    }
}

/// A task row's identity in the sidebar. Scoped to the row's section because
/// a `LazyVStack` keeps showing a row whose id moves from one of its
/// `ForEach`es to another, and stops updating it.
struct SidebarTaskRowID: Hashable {
    let groupID: UUID?
    let taskID: UUID
}

extension WorkTask {
    var sidebarRowID: SidebarTaskRowID {
        SidebarTaskRowID(groupID: group?.id, taskID: id)
    }
}
