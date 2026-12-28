import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct TabStripView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var task: WorkTask
    let pane: Int
    let paneCount: Int
    /// This pane's tabs, in strip order.
    let tabs: [TaskTab]
    /// The tab each pane shows.
    let shown: Set<UUID>
    let showsAgentProviders: Bool

    @Query(sort: \WorkTask.orderIndex) private var allTasks: [WorkTask]

    /// Each chip's frame in the strip's coordinate space, which is where a
    /// drop reports its location.
    @State private var chipFrames: [UUID: CGRect] = [:]
    /// Each children toggle's frame, keyed by its parent tab, so a collapsed
    /// group's bar reaches under it.
    @State private var toggleFrames: [UUID: CGRect] = [:]
    /// The chips an expand is revealing, in strip order.
    @State private var revealing: [UUID] = []
    /// The chips fading out before a collapse shuts their space.
    @State private var fading: Set<UUID> = []
    /// Collapses waiting on their chips' fade, keyed by parent tab ID.
    @State private var pendingCollapses: [UUID: PendingCollapse] = [:]
    /// The group bars follow the chips' layout, which arrives already at its
    /// new place, so they take the running expand or collapse themselves.
    @State private var barAnimation: Animation?

    /// The strip's top-left corner in the global space.
    @State private var stripOrigin: CGPoint = .zero

    private static let chipSpacing: CGFloat = Spacing.xs
    private nonisolated static let coordinateSpace = "tabStrip"

    private func addTab(_ kind: TabKind) {
        TaskStore.addTab(to: task, kind: kind, pane: pane, in: context)
    }

    /// The strip as it would be if the drag in flight dropped now.
    private var displayedTabs: [TaskTab] {
        let drag = InAppDrag.shared
        if drag.isTabLeavingStrip, let dragged = draggedTab {
            let leaving = Set(TaskStore.subtree(of: dragged, in: task.tabs(inPane: dragged.paneIndex)).map(\.id))
            return tabs.filter { !leaving.contains($0.id) }
        }
        guard let placement = drag.tabPlacement, placement.taskID == task.id, let dragged = draggedTab,
              let panes = TaskStore.panes(of: task, moving: dragged, toPane: placement.pane, at: placement.position),
              panes.indices.contains(pane)
        else { return tabs }
        return panes[pane]
    }

    private var draggedTab: TaskTab? {
        guard case .tab(let id) = InAppDrag.shared.item else { return nil }
        return task.tabs.first { $0.id == id }
    }

    /// A tab arriving from the other pane is the one its new pane shows.
    private var grouping: TabStripGrouping {
        let displayed = displayedTabs
        let arriving = draggedTab.flatMap { dragged in
            displayed.contains { $0.id == dragged.id } && !tabs.contains { $0.id == dragged.id } ? dragged.id : nil
        }
        return TaskStore.grouping(of: displayed, shown: arriving ?? displayed.first { shown.contains($0.id) }?.id)
    }

    var body: some View {
        let paneLabel = paneCount > 1 ? "pane \(pane + 1)" : nil
        let grouping = grouping
        let visibleTabs = displayedTabs.filter { !grouping.hidden.contains($0.id) }
        HStack(spacing: Self.chipSpacing) {
            ForEach(visibleTabs) { tab in
                TabChip(
                    task: task,
                    tab: tab,
                    pane: pane,
                    paneCount: paneCount,
                    paneLabel: paneLabel,
                    isSelected: task.selectedTabID == tab.id,
                    isShown: shown.contains(tab.id),
                    showsAgentProviders: showsAgentProviders,
                    themeForeground: ThemeChrome.foreground(for: colorScheme),
                    select: {
                        TaskStore.selectTab(tab, in: task)
                        // Re-selecting the focused tab leaves focus where it
                        // was, so nothing else clears a mark set by Mark as
                        // Unread.
                        UnreadStore.shared.markFocusedTabViewed()
                    },
                    close: {
                        MarkdownUnsavedChanges.confirmClose(tab) { TaskStore.closeTab(tab, in: context) }
                    },
                    moveToNewTask: { moveToNewTask(tab) }
                )
                .dragBlank(.tab(tab.id))
                .draggableTab(tab) { globalFrame(of: tab.id) }
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .named(Self.coordinateSpace))
                } action: { chipFrames[tab.id] = $0 }
                .opacity(fading.contains(tab.id) ? 0 : 1)
                .transition(chipTransition(tab.id))
                if let group = grouping.group(parentID: tab.id) {
                    let isFading = isFadingOut(group, in: grouping)
                    TabChildrenToggle(
                        title: paneLabel.map { "\(chipTitle(of: tab)) (\($0))" } ?? chipTitle(of: tab),
                        childCount: grouping.hiddenDescendantCount(of: group),
                        isCollapsed: group.isCollapsed || isFading,
                        toggle: { toggleChildren(of: tab, isCollapsed: group.isCollapsed, isFading: isFading) }
                    )
                    .onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .named(Self.coordinateSpace))
                    } action: { toggleFrames[tab.id] = $0 }
                    .opacity(fading.contains(tab.id) ? 0 : 1)
                    .transition(chipTransition(tab.id))
                }
            }

            if !task.isSurface {
                newTabMenu(paneLabel: paneLabel)
            }

            Spacer(minLength: 0)

            if let paneLabel {
                let maximized = TaskStore.maximizedPane(in: task) == pane
                let title = maximized ? "Restore Split" : "Maximize Pane"
                let toggle = { TaskStore.toggleMaximizePane(pane, in: task) }
                Button(action: toggle) {
                    Image(systemName: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(title)
                .accessibilityLabel(title)
                .plumeID(AccessibilityID.maximizePaneButton, label: paneLabel, value: title, invoke: toggle)
            }
        }
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, Spacing.xs)
        .plumeID(AccessibilityID.tabStrip, label: paneLabel)
        .coordinateSpace(.named(Self.coordinateSpace))
        .background(alignment: .topLeading) {
            TabStripGroupBars(
                bars: groupBars(grouping),
                color: groupBarColor,
                highlightColor: ChatRole.selection(for: colorScheme),
                animation: barAnimation ?? (InAppDrag.shared.item == nil ? nil : DragMotion.reflow)
            )
        }
        // One destination for the whole strip, placing the drop by its
        // location, so there is no gap between chips where a drop misses.
        .background { InAppDropArea(update: previewDrop, exit: clearPreview, drop: drop) }
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { stripOrigin = $0 }
        .themeTint(colorScheme: colorScheme)
        .onChange(of: task.id) {
            commitPendingCollapses()
            revealing = []
            fading = []
            barAnimation = nil
        }
    }

    private struct PendingCollapse {
        let parent: TaskTab
        let hidden: Set<UUID>
        let id = UUID()
    }

    /// A task switch ends the fade early, so its collapse still lands.
    private func commitPendingCollapses() {
        for pending in pendingCollapses.values where !pending.parent.isDeleted && fading.isSuperset(of: pending.hidden) {
            TaskStore.setChildrenCollapsed(true, of: pending.parent)
        }
        pendingCollapses = [:]
    }

    private func chipTransition(_ id: UUID) -> AnyTransition {
        TabStripReveal.chipTransition(revealIndex: revealing.firstIndex(of: id), count: revealing.count, reduceMotion: reduceMotion)
    }

    private func isFadingOut(_ group: TabStripGrouping.Group, in grouping: TabStripGrouping) -> Bool {
        !group.isCollapsed && grouping.ids[group.range].dropFirst().contains { fading.contains($0) }
    }

    /// Opens or closes `parent`'s child chips the way a Home section opens
    /// and closes, so the strip never changes this way on a task switch.
    private func toggleChildren(of parent: TaskTab, isCollapsed: Bool, isFading: Bool) {
        let before = grouping
        let shownID = before.shown
        if isFading {
            let reopening = fading
            withAnimation(TabStripReveal.chipEntrance) { fading.subtract(reopening) }
            return
        }
        if isCollapsed {
            let after = TaskStore.grouping(of: tabs, shown: shownID, settingChildrenCollapsed: false, of: parent.id)
            let shown = TabStripReveal.shown(from: before, to: after)
            let width = reduceMotion ? nil : TabStripReveal.expandWidth(count: shown.count)
            barAnimation = width
            withAnimation(width) {
                revealing = shown
                TaskStore.setChildrenCollapsed(false, of: parent)
            } completion: {
                guard revealing == shown else {
                    barAnimation = nil
                    return
                }
                // The bars held back from the revealed chips catch up now.
                let catchUp = TabStripReveal.chipEntrance
                barAnimation = catchUp
                withAnimation(catchUp) { revealing = [] } completion: { barAnimation = nil }
            }
        } else {
            let after = TaskStore.grouping(of: tabs, shown: shownID, settingChildrenCollapsed: true, of: parent.id)
            let hidden = TabStripReveal.hidden(from: before, to: after)
            guard !reduceMotion, !hidden.isEmpty else {
                barAnimation = nil
                TaskStore.setChildrenCollapsed(true, of: parent)
                return
            }
            revealing = []
            barAnimation = TabStripReveal.collapseFade
            let pending = PendingCollapse(parent: parent, hidden: Set(hidden))
            pendingCollapses[parent.id] = pending
            withAnimation(TabStripReveal.collapseFade) {
                fading.formUnion(hidden)
            } completion: {
                if pendingCollapses[parent.id]?.id == pending.id { pendingCollapses[parent.id] = nil }
                // Reopened while the chips were fading.
                guard fading.isSuperset(of: hidden) else { return }
                let width = TabStripReveal.collapseWidth(count: hidden.count)
                barAnimation = width
                withAnimation(width) {
                    TaskStore.setChildrenCollapsed(true, of: parent)
                    fading.subtract(hidden)
                } completion: {
                    barAnimation = nil
                }
            }
        }
    }

    private func newTabMenu(paneLabel: String?) -> some View {
        Menu {
            Button("Chat Tab") { addTab(.agent) }
            Button("Terminal Tab") { addTab(.terminal) }
            Button {
                addTab(.device)
            } label: {
                Label("Device Tab", systemImage: "ipad.landscape.and.iphone")
            }
            Button(action: openFile) {
                Label("File…", systemImage: "doc")
            }
            if AppSettings.shared.labsIssuesEnabled {
                Button("Issues Tab", systemImage: "checklist") { addTab(.issueQueue) }
            }
            if AppSettings.shared.labsWebTabsEnabled {
                Button {
                    addTab(.web)
                } label: {
                    Label("Web Tab", systemImage: "globe")
                }
            }
        } label: {
            Image(systemName: "plus")
                .frame(width: 22, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("New tab")
        .accessibilityLabel("New tab")
        .plumeID(AccessibilityID.newTabButton, label: paneLabel)
        .plumeMenuItem(AccessibilityID.newChatTabMenuItem, label: paneLabel) { addTab(.agent) }
        .plumeMenuItem(AccessibilityID.newTerminalTabMenuItem, label: paneLabel) { addTab(.terminal) }
        .plumeMenuItem("new-issues-tab-menu-item", label: paneLabel, isPresent: AppSettings.shared.labsIssuesEnabled) { addTab(.issueQueue) }
        .plumeMenuItem(AccessibilityID.newAndroidDeviceTabMenuItem, label: paneLabel) { addTab(.device) }
        .plumeMenuItem(AccessibilityID.newMarkdownTabMenuItem, label: paneLabel, invoke: openFile)
        .plumeMenuItem(
            AccessibilityID.newWebTabMenuItem, label: paneLabel, isPresent: AppSettings.shared.labsWebTabsEnabled
        ) { addTab(.web) }
    }

    private func openFile() {
        MarkdownOpenPrompt.shared.show(for: task, pane: pane)
    }

    /// The shown chips as they are drawn, each reaching over its children
    /// toggle.
    private var chipSpans: [DragReorder.Item<UUID>] {
        DragReorder.inLayoutOrder(grouping.visibleIDs.compactMap { id in
            guard let chip = chipFrames[id] else { return nil }
            let toggle = grouping.group(parentID: id) == nil ? nil : toggleFrames[id]
            return DragReorder.Item(id: id, span: chip.minX...max(chip.maxX, toggle?.maxX ?? chip.maxX))
        })
    }

    private func globalFrame(of id: UUID) -> CGRect? {
        chipFrames[id]?.offsetBy(dx: stripOrigin.x, dy: stripOrigin.y)
    }

    private func chipTitle(of tab: TaskTab) -> String {
        TitleStore.shared.chipTitle(for: tab, hasConversation: tab.hasConversation)
    }

    private var groupBarColor: Color {
        (ThemeChrome.foreground(for: colorScheme) ?? .primary).opacity(0.3)
    }

    /// One bar per shown group, under its parent through its last shown
    /// chip. A group enclosing another shown group sits a step lower, so the
    /// innermost bar is the nearest to the chips. Every group holding the
    /// pane's selected tab is highlighted.
    private func groupBars(_ grouping: TabStripGrouping) -> [TabStripGroupBars.Bar] {
        let highlighted = displayedTabs.first { shown.contains($0.id) }.map { grouping.groupParents(containing: $0.id) } ?? []
        let visible = grouping.visibleGroups
        func levels(_ group: TabStripGrouping.Group) -> Int {
            let inner = visible.filter { $0.range != group.range && group.range.contains($0.range.lowerBound) && group.range.contains($0.range.upperBound) }
            return 1 + (inner.map(levels).max() ?? 0)
        }
        return visible.compactMap { group in
            // A chip an expand is still revealing may not have faded in yet,
            // so no bar reaches under it.
            let lastArrived = grouping.ids[group.range].last {
                !grouping.hidden.contains($0) && !revealing.contains($0)
            } ?? group.parentID
            guard !fading.contains(group.parentID), !revealing.contains(group.parentID),
                  let parent = chipFrames[group.parentID],
                  let last = chipFrames[lastArrived] else { return nil }
            let end = max(last.maxX, toggleFrames[group.parentID]?.maxX ?? last.maxX)
            return TabStripGroupBars.Bar(
                id: group.parentID,
                title: (displayedTabs.first { $0.id == group.parentID }.map(chipTitle(of:)) ?? "")
                    + (paneCount > 1 ? " (pane \(pane + 1))" : ""),
                minX: parent.minX,
                maxX: end,
                y: parent.maxY + 2 + CGFloat(levels(group) - 1) * 3,
                isHighlighted: highlighted.contains(group.parentID)
            )
        }
    }

    /// Where `draggedID` lands with the pointer at `location`, or nil when it
    /// cannot land in this strip.
    private func placement(of draggedID: UUID, at location: CGPoint) -> TabStripPlacement? {
        guard let tab = task.tabs.first(where: { $0.id == draggedID }) else { return nil }
        let held = InAppDrag.shared.held ?? HeldFrame(size: chipFrames[draggedID]?.size ?? .zero)
        let spans = chipSpans
        let block = Set(TaskStore.subtree(of: tab, in: task.tabs(inPane: tab.paneIndex)).map(\.id))
        let rest = DragReorder.closedUp(spans, without: block, spacing: Self.chipSpacing)
        return DragReorder.steady(held.center(pointer: location).x, keeping: InAppDrag.shared.tabPlacement) { center in
            let gap = DragReorder.gap(
                center: center,
                length: held.size.width,
                among: rest,
                start: spans.first?.span.lowerBound ?? 0,
                spacing: Self.chipSpacing
            )
            let position = DragReorder.position(ofGap: gap, among: rest.map(\.id), held: block, in: tabs.map(\.id))
            return TaskStore.landingIndex(of: tab, toPane: pane, at: position, in: task)
                .map { TabStripPlacement(taskID: task.id, pane: pane, position: $0) }
        }
    }

    private func previewDrop(_ item: SidebarDragItem, at location: CGPoint) -> Bool {
        guard case .tab(let id) = item, let placement = placement(of: id, at: location) else {
            clearPreview()
            return false
        }
        InAppDrag.shared.showTabPlacement(placement)
        return true
    }

    private func clearPreview() {
        InAppDrag.shared.clearTabPlacement(in: task.id, pane: pane)
    }

    /// Moves the dragged tab, from this strip or the other pane's. Only
    /// `orderIndex` and `paneIndex` change — surfaces are keyed by tab id and
    /// untouched by it.
    private func drop(_ item: SidebarDragItem, at location: CGPoint, imageCenter: CGPoint?) -> Bool {
        guard case .tab(let id) = item, let tab = task.tabs.first(where: { $0.id == id }),
              let placement = placement(of: id, at: location)
        else { return false }
        InAppDrag.shared.end()
        let panes = task.paneCount
        TaskStore.moveTab(tab, toPane: placement.pane, at: placement.position, in: task)
        // Closing an emptied pane resizes this strip, so its frames no longer
        // say where the chip lands.
        if task.paneCount == panes, let imageCenter, let place = chipFrames[id] {
            InAppDrag.shared.land(item, from: CGSize(
                width: imageCenter.x - place.midX, height: imageCenter.y - place.midY
            ))
        }
        return true
    }

    /// Splits `tab` and its attached children into a new ungrouped task, as a
    /// sibling of every other top-level task.
    private func moveToNewTask(_ tab: TaskTab) {
        let siblings = TaskStore.listed(allTasks).filter { $0.group == nil }
        TaskStore.splitTabIntoNewTask(tab, in: context, siblings: siblings)
    }
}

private struct TabChip: View {
    let task: WorkTask
    @Environment(\.colorScheme) private var colorScheme

    let tab: TaskTab
    let pane: Int
    let paneCount: Int
    /// Names the pane in the chip's control-server label while split, since
    /// both strips can hold chips of the same title.
    let paneLabel: String?
    let isSelected: Bool

    private var deviceSymbol: String {
        switch tab.deviceTarget {
        case nil: "ipad.landscape.and.iphone"
        case .emulator: "macbook.and.iphone"
        case .physical: "smartphone"
        case .remote: RemoteDeviceModel.FormFactor(modelName: tab.title ?? "").symbol
        case .simulator: SimulatorForm.classify(deviceType: nil, name: tab.title ?? "")?.symbol ?? "iphone"
        }
    }
    /// Showing in its pane, focused or not.
    let isShown: Bool
    let showsAgentProviders: Bool
    /// The theme's resolved foreground, when a theme is tinting the strip.
    /// Nil means default chrome, so text/icons keep the system foreground.
    let themeForeground: Color?
    let select: () -> Void
    let close: () -> Void
    let moveToNewTask: () -> Void

    @State private var isHovering = false
    @State private var isHoveringClose = false
    @State private var isConfirmingStartFresh = false
    @State private var isConfirmingTransportSwitch = false
    @State private var isConfirmingRefresh = false
    @State private var isConfirmingEmulatorShutDown = false
    @State private var isConfirmingEndReservation = false

    private var chipTitle: String {
        TitleStore.shared.chipTitle(for: tab, hasConversation: hasConversation)
    }

    private var backgroundStatus: (status: TaskStatus, symbol: StatusSymbol)? {
        switch StatusEngine.shared.status(forTab: tab.id) {
        case .waitingOnSubagents: (.waitingOnSubagents, .subagents)
        case .waitingOnBackgroundTasks: (.waitingOnBackgroundTasks, .backgroundTasks)
        case .monitoring where !UnreadStore.shared.isUnread(tabID: tab.id): (.monitoring, .monitor)
        default: nil
        }
    }

    private var unseenHelp: String? {
        if BellStore.shared.hasUnseenBell(tabID: tab.id) { return "This terminal rang a bell" }
        if UnreadStore.shared.isUnread(tabID: tab.id), !StatusEngine.shared.status(forTab: tab.id).hidesUnread {
            return "Finished a turn you haven't read"
        }
        return nil
    }

    private var hasConversation: Bool {
        tab.hasConversation
    }

    private var hasUnsavedChanges: Bool {
        tab.fileContent == .markdown && MarkdownDocumentStore.shared.needsSave(tabID: tab.id)
    }

    /// An attached child needs no marker: the strip's underline groups it.
    private var isDetachedChild: Bool {
        TaskStore.isDetachedChild(tab)
    }

    var body: some View {
        HStack(spacing: Spacing.xxs) {
            if isDetachedChild {
                Image(systemName: "arrow.turn.down.right")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help("Started by a session that is elsewhere")
                    .plumeID(AccessibilityID.tabChipChildMarker, label: chipTitle, value: "detached")
            }
            switch tab.kind {
            case .agent:
                if showsAgentProviders {
                    AgentProviderIcon(provider: tab.provider, size: 12)
                        .plumeID(AccessibilityID.tabChipProviderIcon, label: controlLabel, value: tab.provider.displayName)
                } else {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.caption)
                        .accessibilityHidden(true)
                }
            case .terminal:
                Image(systemName: "terminal")
                    .font(.caption)
                    .accessibilityHidden(true)
            case .device:
                Image(systemName: deviceSymbol)
                    .font(.caption)
                    .accessibilityHidden(true)
            case .vm:
                Image(systemName: "desktopcomputer")
                    .font(.caption)
                    .accessibilityHidden(true)
            case .review:
                Image(systemName: tab.reviewTarget == .local ? "plus.forwardslash.minus" : "arrow.triangle.pull")
                    .font(.caption)
                    .accessibilityHidden(true)
            case .issueQueue:
                Image(systemName: "checklist")
                    .font(.caption)
                    .accessibilityHidden(true)
            case .issue:
                IssueTabLabel(tab: tab, identifier: chipTitle, label: controlLabel)
            case .reviewQueue:
                Image(systemName: ReviewQueueTabView.symbol)
                    .font(.caption)
                    .accessibilityHidden(true)
            case .file:
                Image(systemName: FileTabContent.shown(for: tab.markdownPath).symbol)
                    .font(.caption)
                    .accessibilityHidden(true)
            case .web:
                Image(systemName: "globe")
                    .font(.caption)
                    .accessibilityHidden(true)
            }
            if tab.kind != .issue {
                Text(chipTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .font(.callout)
                    .frame(maxWidth: 180, alignment: .leading)
                    .help(tab.kind == .file ? (tab.markdownPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "") : "")
            }

            if hasUnsavedChanges {
                Circle()
                    .fill(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 6, height: 6)
                    .help("Unsaved changes")
                    .transition(.opacity)
                    .plumeID(AccessibilityID.tabChipUnsaved, label: controlLabel)
            }

            if tab.kind == .agent, let backgroundStatus {
                Image(systemName: backgroundStatus.symbol.filled)
                    .font(.caption)
                    .foregroundStyle(ChatRole.activity(for: colorScheme))
                    .help(backgroundStatus.status.label)
                    .plumeID(
                        AccessibilityID.tabChipStatus,
                        label: controlLabel,
                        value: backgroundStatus.status.rawValue
                    )
                    .id(backgroundStatus.status)
                    .transition(.opacity)
            } else if let unseenHelp {
                Circle()
                    .fill(ChatRole.attention(for: colorScheme))
                    .frame(width: 6, height: 6)
                    .help(unseenHelp)
                    .transition(.opacity)
            }

            if !tab.isPinned {
                // Reserve the slot so the chip doesn't resize on hover.
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                }
                .buttonStyle(.plain)
                .opacity(isHovering && InAppDrag.shared.landing?.item != .tab(tab.id) ? 1 : 0)
                .allowsHitTesting(isHovering)
                .plumeHover { isHoveringClose = $0 }
                .help("Close tab")
                .accessibilityLabel("Close tab")
                .plumeID(AccessibilityID.tabChipClose, label: controlLabel, invoke: close)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: hasUnsavedChanges)
        .animation(IconTransition<String, EmptyView>.change, value: backgroundStatus?.status)
        .animation(IconTransition<String, EmptyView>.change, value: unseenHelp != nil)
        .foregroundStyle(themeForeground ?? .primary)
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, Spacing.xxs)
        .background { TabChipWash(kind: TabChipWashKind(isSelected: isSelected, isShown: isShown), cornerRadius: CornerRadius.medium) }
        .contentShape(.rect)
        // A press on the close button would otherwise switch to the tab it closes.
        .onPress { if !isHoveringClose { select() } }
        .plumeHover { isHovering = $0 }
        .plumeID(
            AccessibilityID.tabChip,
            label: controlLabel,
            value: chipValue,
            invoke: select
        )
        .contextMenu {
            if tab.kind == .file {
                if tab.fileContent == .markdown {
                    Button("Save") { FileTabActions.save(tab) }
                        .disabled(!hasUnsavedChanges)
                }
                Button("Reveal in Finder") { FileTabActions.revealInFinder(tab) }
                Divider()
            }
            if tab.isEmulatorTab {
                Button("Shut Down Emulator…") { isConfirmingEmulatorShutDown = true }
                    .disabled(!DeviceSessionManager.shared.canShutDownEmulator(for: tab.id))
                Divider()
            }
            if offersEndReservation {
                Button("End Reservation…") { isConfirmingEndReservation = true }
                    .disabled(!DeviceSessionManager.shared.canEndReservation(for: tab.id))
                Divider()
            }
            if paneCount > 1 {
                if !tab.isPinned {
                    Button("Move to Other Pane") {
                        TaskStore.moveTab(tab, toPane: (pane + 1) % paneCount, in: task)
                    }
                }
                Button("Close Split") { TaskStore.closeSplit(in: task) }
            } else {
                Button("Open in Split") { TaskStore.openInSplit(tab, side: .right, in: task) }
                    .disabled(!TaskStore.canOpenInSplit(tab, in: task))
            }
            if offersMoveNextToParent {
                Button("Move Next to Parent") { TaskStore.moveNextToParent(tab) }
            }
            Divider()
            if offersTransportSwitch || offersRefresh || offersStartFresh {
                if offersTransportSwitch {
                    Button(AgentTabMenu.transportSwitchLabel(for: tab.transport, provider: tab.provider)) {
                        isConfirmingTransportSwitch = true
                    }
                }
                if offersRefresh {
                    Button(AgentTabMenu.refreshLabel, action: requestRefresh)
                }
                if offersStartFresh {
                    Button("Start Fresh Conversation") { isConfirmingStartFresh = true }
                }
                Divider()
            }
            Button("Move to New Task") { moveToNewTask() }
                .disabled(!TaskStore.canMoveToNewTask(tab))
            Divider()
            ReadStateButton(tabIDs: [tab.id], label: controlLabel)
        }
        .background { contextMenuItems }
        .confirmationDialog(
            "Shut down the emulator?",
            isPresented: $isConfirmingEmulatorShutDown
        ) {
            Button("Shut Down", role: .destructive) {
                DeviceSessionManager.shared.shutDownEmulator(for: tab.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This powers off the emulator and ends anything running on it. Closing the tab alone leaves it running.")
        }
        .confirmationDialog(
            "End the reservation?",
            isPresented: $isConfirmingEndReservation
        ) {
            Button("End Reservation", role: .destructive) {
                DeviceSessionManager.shared.endReservation(for: tab.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The device will be disconnected and stop costing money per minute.")
        }
        .confirmationDialog(
            "Start a fresh conversation?",
            isPresented: $isConfirmingStartFresh
        ) {
            Button("Start Fresh", role: .destructive) {
                TaskStore.startFresh(tab)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(StartFreshDialogModifier.message(for: tab.provider))
        }
        .plumeMenuItem(
            AccessibilityID.refreshConversationMenuItem,
            label: controlLabel,
            isPresent: offersRefresh,
            invoke: requestRefresh
        )
        // The dialog's buttons live in a sheet the control server cannot
        // reach, so these stand in for them while it is up.
        .plumeMenuItem(AccessibilityID.refreshConversationConfirm, label: chipTitle, isPresent: isConfirmingRefresh) {
            isConfirmingRefresh = false
            AgentLauncher.refresh(task: task, tab: tab)
        }
        .plumeMenuItem(AccessibilityID.refreshConversationCancel, label: chipTitle, isPresent: isConfirmingRefresh) {
            isConfirmingRefresh = false
        }
        .confirmationDialog(
            "Refresh this conversation?",
            isPresented: $isConfirmingRefresh
        ) {
            Button("Refresh", role: .destructive) { AgentLauncher.refresh(task: task, tab: tab) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The agent is still working. Refreshing ends its process, which stops that work, and starts it again on the same conversation.")
        }
        .confirmationDialog(
            "Switch how this agent runs?",
            isPresented: $isConfirmingTransportSwitch
        ) {
            Button("Switch", role: .destructive) { AgentLauncher.switchTransport(task: task, tab: tab) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This ends the running agent and starts it again on the other transport. \(AppIdentity.displayName) will resume the same conversation if it can.")
        }
    }

    /// Matches the chip's own label, so a driver can tell which tab an item
    /// belongs to.
    private var controlLabel: String {
        paneLabel.map { "\(chipTitle) (\($0))" } ?? chipTitle
    }

    private var offersMoveNextToParent: Bool {
        TaskStore.canMoveNextToParent(tab)
    }

    private var offersEndReservation: Bool {
        tab.isRemoteDeviceTab || DeviceSessionManager.shared.existingSession(for: tab.id)?.isRemote == true
    }

    private var contextMenuItems: some View {
        Color.clear
            .plumeMenuItem(
                AccessibilityID.markdownSaveMenuItem,
                label: controlLabel,
                isPresent: tab.fileContent == .markdown,
                isEnabled: hasUnsavedChanges
            ) { FileTabActions.save(tab) }
            .plumeMenuItem(AccessibilityID.markdownRevealMenuItem, label: controlLabel, isPresent: tab.kind == .file) {
                FileTabActions.revealInFinder(tab)
            }
            .plumeMenuItem(
                AccessibilityID.shutDownEmulatorMenuItem,
                label: controlLabel,
                isPresent: tab.isEmulatorTab,
                isEnabled: DeviceSessionManager.shared.canShutDownEmulator(for: tab.id)
            ) { isConfirmingEmulatorShutDown = true }
            .plumeMenuItem(
                AccessibilityID.endReservationMenuItem,
                label: controlLabel,
                isPresent: offersEndReservation,
                isEnabled: DeviceSessionManager.shared.canEndReservation(for: tab.id)
            ) { isConfirmingEndReservation = true }
            .plumeMenuItem(
                AccessibilityID.tabMoveToOtherPaneMenuItem,
                label: controlLabel,
                isPresent: paneCount > 1 && !tab.isPinned
            ) { TaskStore.moveTab(tab, toPane: (pane + 1) % paneCount, in: task) }
            .plumeMenuItem(AccessibilityID.tabCloseSplitMenuItem, label: controlLabel, isPresent: paneCount > 1) {
                TaskStore.closeSplit(in: task)
            }
            .plumeMenuItem(
                AccessibilityID.tabOpenInSplitMenuItem,
                label: controlLabel,
                isPresent: paneCount <= 1,
                isEnabled: TaskStore.canOpenInSplit(tab, in: task)
            ) { TaskStore.openInSplit(tab, side: .right, in: task) }
            .plumeMenuItem(
                AccessibilityID.tabMoveNextToParentMenuItem,
                label: controlLabel,
                isPresent: offersMoveNextToParent
            ) { TaskStore.moveNextToParent(tab) }
            .plumeMenuItem(
                AccessibilityID.tabSwitchTransportMenuItem,
                label: controlLabel,
                isPresent: offersTransportSwitch
            ) {
                isConfirmingTransportSwitch = true
            }
            .plumeMenuItem(
                AccessibilityID.tabStartFreshMenuItem,
                label: controlLabel,
                isPresent: offersStartFresh
            ) { isConfirmingStartFresh = true }
            .plumeMenuItem(
                AccessibilityID.tabMoveToNewTaskMenuItem,
                label: controlLabel,
                isEnabled: TaskStore.canMoveToNewTask(tab),
                invoke: moveToNewTask
            )
            .plumeReadStateMenuItem(tabIDs: [tab.id], label: controlLabel)
    }

    private var offersTransportSwitch: Bool {
        tab.kind == .agent && tab.provider.supportedTransports.count > 1
    }

    private var offersStartFresh: Bool {
        tab.kind == .agent && !(tab.agentSessionID ?? "").isEmpty
    }

    private var offersRefresh: Bool {
        tab.kind == .agent && AgentTabMenu.offersRefresh(
            provider: tab.provider,
            transport: tab.transport,
            hasConversation: !(tab.agentSessionID ?? "").isEmpty
        )
    }

    private func requestRefresh() {
        let session = AgentSessionManager.shared.existingSession(for: tab.id)
        let interrupts = AgentTabMenu.refreshInterruptsWork(
            status: StatusEngine.shared.status(forTab: tab.id),
            backgroundTaskCount: BackgroundTaskTracker.shared.inFlight(tabID: tab.id).count,
            sessionIsBusy: (session as? HeadlessSession).map { !$0.hasExited && $0.isBusy } ?? (session?.isWorking ?? false)
        )
        if interrupts {
            isConfirmingRefresh = true
        } else {
            AgentLauncher.refresh(task: task, tab: tab)
        }
    }

    private var isInOtherPane: Bool { isShown && !isSelected }

    private var chipValue: String? {
        if isSelected { return "selected" }
        return isInOtherPane ? "shown" : nil
    }
}

private struct IssueTabLabel: View {
    @Environment(IssuesState.self) private var issues: IssuesState?
    let tab: TaskTab
    let identifier: String
    let label: String

    var body: some View {
        let target = AppSettings.shared.labsIssuesEnabled ? tab.issueTarget : nil
        let state = target.flatMap { issues?.tabStatus(for: $0) }
        Group {
            if let state {
                LinearIssueGlyph(stateType: state.type, progress: state.progress, colorHex: state.color, changeKey: target)
                    .help(state.name)
            } else {
                Image(systemName: "circle.dashed")
            }
        }
        .font(.caption)
        .plumeTheme(bodySize: CGFloat(AppSettings.defaultChatFontSize), setsAmbientFont: false)
        .accessibilityHidden(true)
        .plumeID("issue-tab-status-icon", label: label, value: state?.name)
        .task(id: target) {
            if let target { await issues?.loadTabIssueCache(for: target) }
        }
        .onChange(of: state, initial: true) { _, state in
            if let state { TaskStore.rememberIssueTabStatus(state, in: tab) }
        }

        let title = state?.issueTitle
        let fullLabel = title.map { "\(identifier) — \($0)" } ?? identifier
        HStack(spacing: Spacing.xs) {
            Text(identifier).layoutPriority(1)
            if let title {
                Text(title).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .lineLimit(1)
        .frame(maxWidth: 240, alignment: .leading)
        .help(fullLabel)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(fullLabel)
        .plumeID("issue-tab-title", label: label, value: title)
    }
}

/// Shows or hides the chips of the child sessions grouped after a tab.
private struct TabChildrenToggle: View {
    /// The parent's chip title, which labels the toggle for the control server.
    let title: String
    let childCount: Int
    let isCollapsed: Bool
    let toggle: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    /// The strip's tint is the theme's foreground, so the accent is named here.
    private var accent: Color { ChatRole.selection(for: colorScheme) }

    private var help: String {
        guard childCount > 0 else { return "No other child sessions" }
        let sessions = childCount == 1 ? "session" : "sessions"
        return isCollapsed ? "Show \(childCount) child \(sessions)" : "Hide \(childCount) child \(sessions)"
    }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Spacing.xxxs) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 180))
                if isCollapsed, childCount > 0 {
                    Text("\(childCount)")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : HomeSectionReveal.chevron, value: isCollapsed)
            .foregroundStyle(accent)
            .padding(.horizontal, Spacing.xxs)
            .frame(minWidth: 18, minHeight: 22)
            .background(accent.opacity(isHovering ? 0.18 : 0), in: .rect(cornerRadius: CornerRadius.medium))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .plumeHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(help)
        .plumeID(
            AccessibilityID.tabChildrenToggle,
            label: title,
            value: isCollapsed ? "collapsed" : "expanded",
            invoke: toggle
        )
    }
}

/// The bars under each group of a parent tab and its child sessions.
private struct TabStripGroupBars: View {
    struct Bar: Identifiable, Equatable {
        let id: UUID
        let title: String
        let minX: CGFloat
        let maxX: CGFloat
        let y: CGFloat
        let isHighlighted: Bool
    }

    let bars: [Bar]
    let color: Color
    let highlightColor: Color
    let animation: Animation?

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(bars) { bar in
                Capsule()
                    .fill(bar.isHighlighted ? highlightColor : color)
                    .frame(width: max(bar.maxX - bar.minX, 0), height: 2)
                    .plumeID(AccessibilityID.tabGroupBar, label: bar.title, value: bar.isHighlighted ? "highlighted" : nil)
                    .offset(x: bar.minX, y: bar.y)
            }
        }
        // The chips' frames arrive already at their new places, so the bars
        // animate on their own to keep pace with the chips.
        .animation(animation, value: bars)
        .allowsHitTesting(false)
    }
}

private extension View {
    /// A pinned tab's chip starts no drag.
    @ViewBuilder
    func draggableTab(_ tab: TaskTab, frame: @escaping () -> CGRect?) -> some View {
        if tab.isPinned {
            self
        } else {
            draggableItem(.tab(tab.id), frame: frame)
        }
    }
}
