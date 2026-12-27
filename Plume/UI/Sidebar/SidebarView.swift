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
    @State private var geometry = SidebarGeometry()
    @State private var viewportHeight: CGFloat = 0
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
                            rows
                        }
                    }
                    .animation(.easeOut(duration: 0.15), value: search.isActive)
                    .sidebarSelectionWashHost(
                        holdsSelection: search.isActive ? search.selectedRowID != nil : selection?.taskID != nil
                    )
                    .padding(.horizontal, SidebarMetrics.listHorizontalInset)
                    .padding(.bottom, SidebarMetrics.rowVerticalPadding)
                    .frame(minHeight: viewportHeight, alignment: .top)
                    // One destination over the whole list, placing the drop by
                    // its location, so there is no gap between rows where it
                    // misses. Inside the scroll view, so holding an item at
                    // either end of the list scrolls it.
                    .overlay {
                        if !search.isActive {
                            InAppDropArea(update: previewDrop, exit: InAppDrag.shared.clearSidebarPlacement, drop: drop)
                        }
                    }
                    .coordinateSpace(.named(SidebarGeometry.listSpace))
                    .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { geometry.listOrigin = $0 }
                }
                .overlay {
                    Color.clear
                        .allowsHitTesting(false)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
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

    /// One flat list, so a row keeps its identity, and slides, when its task
    /// moves to another section.
    private var rows: some View {
        let groupsByID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        let tasksByID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        return ForEach(displayedOrder.rows, id: \.self) { row in
            // One container per row, so the lazy list can count its rows
            // without building them.
            VStack(alignment: .leading, spacing: 0) {
                switch row {
                case .group(let id):
                    if let group = groupsByID[id] {
                        groupHeader(group)
                            .padding(.top, SidebarMetrics.headerTopSpacing)
                    }
                case .ungrouped:
                    Text("Ungrouped")
                        .sidebarSectionHeader()
                        .padding(.top, SidebarMetrics.headerTopSpacing)
                case .task(let id):
                    if let task = tasksByID[id] { taskRow(task) }
                }
            }
            .transition(InAppDrag.shared.movesSidebarRows ? DragMotion.springOpen : .sidebarSearchSwap)
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named(SidebarGeometry.listSpace))
            } action: { geometry.frames[row] = $0 }
            .onAppear { geometry.loadedRows.insert(row) }
            .onDisappear { geometry.loadedRows.remove(row) }
        }
    }

    private func groupHeader(_ group: TaskGroup) -> some View {
        GroupSectionHeader(
            group: group,
            isExpanded: group.isExpanded || InAppDrag.shared.sprungGroups.contains(group.id),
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
        .sidebarDropOutline(.group(group.id))
        .dragBlank(.group(group.id))
        .draggableItem(.group(group.id)) {
            geometry.globalFrame(of: .group(group.id), topInset: SidebarMetrics.headerTopSpacing)
        }
    }

    private func taskRow(_ task: WorkTask) -> some View {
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
                // A row sliding for a drag carries its own wash; the
                // container's would jump.
                washID: InAppDrag.shared.movesSidebarRows ? nil : task.id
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
            .sidebarDropOutline(.task(task.id))
            .dragBlank(.task(task.id))
            .draggableItem(.task(task.id)) { geometry.globalFrame(of: .task(task.id)) }
    }

    // MARK: - Drag and drop

    private var committedOrder: SidebarOrder {
        let drag = InAppDrag.shared
        return TaskStore.sidebarOrder(of: tasks, in: groups, opened: drag.sprungGroups, folded: drag.foldedGroup)
    }

    /// The sidebar as it would be if the drag in flight dropped now.
    private var displayedOrder: SidebarOrder {
        let drag = InAppDrag.shared
        guard let item = drag.item, let slot = drag.sidebarPlacement?.slot else { return committedOrder }
        return committedOrder.moving(item, to: slot)
    }

    private func slotFinder(for item: SidebarDragItem) -> SidebarSlotFinder {
        SidebarSlotFinder(
            holding: item,
            in: displayedOrder,
            spans: geometry.spans(holding: item),
            headerHeight: InAppDrag.shared.held?.size.height ?? 0,
            headerInset: SidebarMetrics.headerTopSpacing
        )
    }

    /// Where `item` lands with the pointer at `location`, in the list's
    /// space, or nil when it cannot land there.
    private func placement(of item: SidebarDragItem, at location: CGPoint) -> SidebarPlacement? {
        let drag = InAppDrag.shared
        if case .tab(let id) = item {
            guard let tab = openTab(id), let task = tasks.first(where: {
                geometry.loadedFrame(of: .task($0.id))?.contains(location) == true
            }), tab.task?.id != task.id, TaskStore.canMove(tab, into: task) else { return nil }
            return SidebarPlacement(target: .task(task.id))
        }
        let finder = slotFinder(for: item)
        let center = drag.held?.center(pointer: location).y ?? location.y
        let current = drag.sidebarPlacement?.slot
        if let group = finder.closedGroup(at: center) {
            return SidebarPlacement(slot: current, target: .group(group))
        }
        return finder.slot(at: center, keeping: current, sprung: drag.sprungGroups).map { SidebarPlacement(slot: $0) }
    }

    private func previewDrop(_ item: SidebarDragItem, at location: CGPoint) -> Bool {
        guard let placement = placement(of: item, at: location) else {
            InAppDrag.shared.clearSidebarPlacement()
            return false
        }
        InAppDrag.shared.showSidebarPlacement(placement)
        return true
    }

    private func drop(_ item: SidebarDragItem, at location: CGPoint, imageCenter: CGPoint?) -> Bool {
        let drag = InAppDrag.shared
        guard let placement = placement(of: item, at: location) else { return false }
        switch (placement.target, item) {
        case (.task(let id), .tab(let tabID)):
            guard let task = tasks.first(where: { $0.id == id }), let tab = openTab(tabID) else { return false }
            drag.end()
            TaskStore.moveTab(tab, to: task)
        case (.group(let id), .task(let taskID)):
            guard let group = groups.first(where: { $0.id == id }), let task = tasks.first(where: { $0.id == taskID })
            else { return false }
            drag.end(hiding: item) {
                TaskStore.move(task, to: group, siblings: tasksFor(group))
            }
        default:
            guard let slot = placement.slot else { return false }
            let center = slotFinder(for: item).center(of: slot)
            let order = committedOrder.moving(item, to: slot)
            if case .task(let id, _) = slot, let group = groups.first(where: { $0.id == id }), !group.isExpanded {
                group.isExpanded = true
            }
            drag.end()
            TaskStore.arrange(tasks, in: groups, as: order)
            if let imageCenter, let center, let row = geometry.loadedRows.lazy.compactMap({ geometry.frames[$0] }).first {
                drag.land(item, from: CGSize(width: imageCenter.x - row.midX, height: imageCenter.y - center))
            }
        }
        return true
    }

    private func openTab(_ id: UUID) -> TaskTab? {
        // The Reviews surface's tabs are in no row, so the store finds them.
        tasks.lazy.flatMap(\.liveTabs).first { $0.id == id } ?? TaskStore.openTab(id, in: context)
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
        tasks.filter { $0.group?.id == group.id }.sorted { $0.orderIndex < $1.orderIndex }
    }

    private var ungroupedTasks: [WorkTask] {
        tasks.filter { $0.group == nil }.sorted { $0.orderIndex < $1.orderIndex }
    }

    private func composeInGroup(_ group: TaskGroup) {
        HomeComposerTab.shared.compose(inGroup: group.id)
        selection = .home
    }
}

/// Where the sidebar's rows are. Not observable, since it changes with every
/// scroll and only a drag reads it.
@MainActor
final class SidebarGeometry {
    nonisolated static let listSpace = "sidebarList"

    /// Each row's last frame in the list's space. An unloaded row keeps its
    /// own, since SwiftUI doesn't report it again when the row comes back to
    /// the same place.
    var frames: [SidebarRowID: CGRect] = [:]
    var loadedRows: Set<SidebarRowID> = []
    /// The list's top left corner in the global space.
    var listOrigin: CGPoint = .zero

    func loadedFrame(of row: SidebarRowID) -> CGRect? {
        loadedRows.contains(row) ? frames[row] : nil
    }

    /// Where the loaded rows are, and the held one even when unloaded, for
    /// the height of its blank.
    func spans(holding item: SidebarDragItem) -> [SidebarRowID: ClosedRange<CGFloat>] {
        let held: SidebarRowID? = switch item {
        case .tab: nil
        case .task(let id): .task(id)
        case .group(let id): .group(id)
        }
        return frames.filter { loadedRows.contains($0.key) || $0.key == held }.mapValues { $0.minY...$0.maxY }
    }

    /// `topInset` is space above the row's content that is not part of it.
    func globalFrame(of row: SidebarRowID, topInset: CGFloat = 0) -> CGRect? {
        frames[row].map {
            CGRect(
                x: $0.minX + listOrigin.x, y: $0.minY + topInset + listOrigin.y,
                width: $0.width, height: $0.height - topInset
            )
        }
    }
}

extension WorkTask {
    var sidebarRowID: SidebarRowID { .task(id) }
}
