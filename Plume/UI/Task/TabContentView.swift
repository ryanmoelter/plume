import AppKit
import GhosttyTerminal
import SwiftData
import SwiftUI

/// Hosts every tab's terminal at once, showing each pane's selected tab.
///
/// Keeping off-screen tabs mounted (rather than unmounting them) is what
/// keeps their processes alive across tab switches. Panes are placed by
/// frame and padding within one `ForEach`, so a tab moving between panes, or
/// a split opening or closing, never moves a tab's view to another container.
struct TabContentView: View {
    @Bindable var task: WorkTask
    let panes: [[TaskTab]]
    let shown: [UUID]
    /// Follows a divider drag; only on-screen tabs take it, since every
    /// resize of a terminal is a SIGWINCH and a redraw.
    let layout: SplitLayout
    let committedLayout: SplitLayout
    let dividerDrag: SplitDividerDrag?
    var opening: SplitOpening.Frame?
    var showsFocusBar = true
    var onDividerDragBegan: () -> Void = {}
    @Environment(\.colorScheme) private var colorScheme

    /// The side the drop highlight is on, kept while it fades out.
    @State private var dropSide = TaskStore.SplitSide.right
    @State private var showsDropHighlight = false
    @State private var drag = InAppDrag.shared

    nonisolated static let coordinateSpace = "tabContent"

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if task.tabs.isEmpty {
                    ContentUnavailableView {
                        Label("No Tabs", systemImage: "square.on.square")
                    } description: {
                        Text("Use the + button above to add an agent, terminal or device tab.")
                    }
                    .themeTint(colorScheme: colorScheme)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
                ForEach(panes.flatMap { $0 }) { tab in
                    pane(for: tab, size: proxy.size)
                }
                if let dividerX = layout.dividerX {
                    SplitDivider(x: dividerX) { start in
                        onDividerDragBegan()
                        dividerDrag?.begin(taskID: task.id, atDividerX: start)
                    } onChanged: { x, velocity in
                        dividerDrag?.move(toDividerX: x, velocity: velocity, in: layout)
                    } onEnded: {
                        dividerDrag?.end(in: task, layout: layout)
                    } onCancelled: {
                        dividerDrag?.cancel()
                    } onReset: {
                        dividerDrag?.resetToEven(in: task)
                    }
                    .frame(height: proxy.size.height)
                    .offset(x: dividerX - SplitDivider.hitWidth / 2)
                }
                dropHighlight(side: dropSide, size: proxy.size)
                    .animation(DragMotion.reveal) { $0.opacity(showsDropHighlight ? 1 : 0) }
                // A terminal takes text drops and would paste the item's
                // payload, so this area sits above every pane for the length
                // of any in-app drag, one it refuses included.
                if drag.item != nil {
                    InAppDropArea(update: previewSplit, exit: clearSplitPreview, drop: dropInSplit)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
        }
        .coordinateSpace(.named(Self.coordinateSpace))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: draggedTab == nil) { _, notDragging in
            if notDragging { showsDropHighlight = false }
        }
    }

    private var draggedTab: TaskTab? {
        guard case .tab(let id) = drag.item else { return nil }
        return task.tabs.first { $0.id == id }
    }

    /// The live divider can be hidden or still moving into place.
    func dropSide(at x: CGFloat) -> TaskStore.SplitSide {
        committedLayout.side(forX: x)
    }

    /// Previews where the tab would show: a new pane beside this one, or the
    /// end of the strip of the pane under it.
    private func previewSplit(_ item: SidebarDragItem, at location: CGPoint) -> Bool {
        let side = dropSide(at: location.x)
        guard let draggedTab, TaskStore.canOpenInSplit(draggedTab, side: side, in: task) else {
            clearSplitPreview()
            return false
        }
        withAnimation(showsDropHighlight ? DragMotion.reflow : nil) { dropSide = side }
        showsDropHighlight = true
        guard task.isSplit else {
            drag.showSplit(of: task.id)
            return true
        }
        let pane = side == .left ? 0 : task.paneCount - 1
        if pane != draggedTab.paneIndex,
           let position = TaskStore.landingIndex(of: draggedTab, toPane: pane, at: nil, in: task) {
            drag.showTabPlacement(TabStripPlacement(taskID: task.id, pane: pane, position: position))
        } else {
            clearStripPreview()
        }
        return true
    }

    private func clearSplitPreview() {
        showsDropHighlight = false
        drag.showSplit(of: nil)
        clearStripPreview()
    }

    private func clearStripPreview() {
        for pane in 0..<task.paneCount { drag.clearTabPlacement(in: task.id, pane: pane) }
    }

    private func dropInSplit(_ item: SidebarDragItem, at location: CGPoint, imageCenter: CGPoint?) -> Bool {
        let side = dropSide(at: location.x)
        guard case .tab(let id) = item, let tab = task.tabs.first(where: { $0.id == id }),
              TaskStore.canOpenInSplit(tab, side: side, in: task)
        else { return false }
        showsDropHighlight = false
        // A new split resizes every chip at once, so only a chip joining an
        // existing strip fades in.
        withAnimation(task.isSplit ? DragMotion.reveal : nil) { drag.end() }
        TaskStore.openInSplit(tab, side: side, in: task)
        return true
    }

    /// Off-screen tabs keep their pane's committed frame, the size they next
    /// show at.
    private func pane(for tab: TaskTab, size: CGSize) -> some View {
        let isVisible = TabVisibility.isOnScreen(tabID: tab.id, paneTabIDs: shown)
        let placement = (isVisible ? layout : committedLayout).pane(tab.paneIndex)
        let isFocused = isVisible && TabVisibility.isFocused(tabID: tab.id, selectedTabID: task.selectedTabID)
        let isUnfocusedPane = layout.isSplit && isVisible && !isFocused
        let step = isVisible ? openingStep(forPane: tab.paneIndex) : nil
        let takesFinalWidth = SplitOpening.takesFinalWidthAtOnce(kind: tab.kind, transport: tab.transport)
        let width = step != nil && takesFinalWidth ? step?.finalWidth : placement?.width
        return tabContent(for: tab, isVisible: isVisible, isFocused: isFocused)
            .environment(\.splitOpeningStep, step)
            .modifier(TabEntranceOffset(tabID: tab.id))
            .frame(width: width ?? size.width, height: size.height)
            .clipped()
            .paneAnchored()
            .overlay(alignment: .top) {
                if layout.isSplit, isFocused, showsFocusBar {
                    Rectangle()
                        .fill(.tint.opacity(PaneFocusBar.opacity))
                        .frame(height: PaneFocusBar.height)
                        .allowsHitTesting(false)
                }
            }
            .background {
                if isUnfocusedPane {
                    PaneClickProbe(gripXRange: gripXRange(for: placement)) {
                        TaskStore.selectTab(tab, in: task)
                    }
                }
            }
            // Without its own element, the pane's identifier replaces every child's.
            .accessibilityElement(children: .contain)
            .plumeID(
                AccessibilityID.tabPane,
                label: tab.displayTitle,
                value: isFocused ? "focused" : nil
            )
            .padding(.leading, placement?.x ?? 0)
            .opacity(isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
            .plumeControlsHidden(!isVisible)
    }

    private func openingStep(forPane pane: Int) -> SplitOpeningStep? {
        guard let opening, opening.narrowingPane == pane,
              let final = committedLayout.pane(pane)?.width
        else { return nil }
        return SplitOpeningStep(startWidth: committedLayout.width, finalWidth: final, progress: opening.progress)
    }

    private func gripXRange(for placement: SplitLayout.Pane?) -> ClosedRange<CGFloat>? {
        guard let placement, let dividerX = layout.dividerX else { return nil }
        let center = dividerX - placement.x
        return (center - SplitDivider.hitWidth / 2)...(center + SplitDivider.hitWidth / 2)
    }

    private func dropHighlight(side: TaskStore.SplitSide, size: CGSize) -> some View {
        let split = committedLayout.dropBoundary
        let x = side == .left ? 0 : split
        let width = side == .left ? split : size.width - split
        return RoundedRectangle(cornerRadius: CornerRadius.medium)
            .strokeBorder(.tint, lineWidth: 2)
            .background(.tint.opacity(0.15), in: .rect(cornerRadius: CornerRadius.medium))
            .padding(Spacing.xxs)
            .frame(width: width, height: size.height)
            .offset(x: x)
            .allowsHitTesting(false)
    }

    /// Only `AgentLauncher` may create an agent tab's surface, since it alone
    /// knows the `claude` command. Creating one here would win the race and
    /// leave the tab running a bare shell.
    @ViewBuilder
    private func tabContent(for tab: TaskTab, isVisible: Bool, isFocused: Bool) -> some View {
        switch tab.kind {
        case .agent:
            AgentTabContent(task: task, tab: tab, isVisible: isVisible, isFocused: isFocused)
        case .terminal:
            TerminalTabHost(task: task, tab: tab, isVisible: isVisible, isFocused: isFocused)
        case .device:
            DeviceTabHost(tab: tab, isVisible: isVisible)
        case .vm:
            VMTabHost(tab: tab, isVisible: isVisible)
        case .review:
            // Holds no process, so a hidden one costs nothing unmounted.
            if !isVisible {
                Color.clear
            } else if AppSettings.shared.labsReviewEnabled {
                ReviewTabView(task: task, tab: tab, isFocused: isFocused)
            } else {
                ReviewLabOffPlaceholder()
            }
        case .issueQueue, .issue:
            if !isVisible {
                Color.clear
            } else if AppSettings.shared.labsIssuesEnabled {
                IssueTabHost(task: task, tab: tab)
            } else {
                ContentUnavailableView("Issues is off", systemImage: "checklist",
                                       description: Text("Turn on Issues in Settings → Labs to view this tab."))
            }
        case .reviewQueue:
            // Unmounted while hidden, which also stops it polling.
            if !isVisible {
                Color.clear
            } else if AppSettings.shared.labsReviewEnabled {
                ReviewQueueTabView(task: task)
            } else {
                ReviewLabOffPlaceholder()
            }
        case .file:
            // The document or media outlives its view, so a hidden tab unmounts.
            if !isVisible {
                Color.clear
            } else if tab.fileContent == .markdown {
                MarkdownEditorTabView(task: task, tab: tab, isVisible: isVisible, isFocused: isFocused)
            } else {
                FileMediaTabView(tab: tab, isVisible: isVisible, isFocused: isFocused)
            }
        case .web:
            // The page keeps its web view, so a hidden tab unmounts.
            if isVisible {
                WebTabView(tab: tab, isVisible: isVisible, isFocused: isFocused)
            } else {
                Color.clear
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var startIssueSession: ((LinearIssue) -> Void)?
    @Entry var openIssueTab: ((IssueTabTarget) -> Void)?
}

private struct IssueTabHost: View {
    let task: WorkTask
    let tab: TaskTab
    @Environment(IssuesState.self) private var state
    @Environment(\.startIssueSession) private var startSession
    @Environment(\.openIssueTab) private var openTab

    var body: some View {
        if tab.kind == .issueQueue {
            IssuesView(state: state, selectedIssue: shownIssue, openIssue: open)
        } else if let target = tab.issueTarget {
            IssueTabView(
                state: state, target: target, directory: TabDirectoryStore.shared.directory(for: tab),
                startSession: { startSession?($0) }, openIssue: open
            )
        } else {
            ContentUnavailableView("Issue unavailable", systemImage: "checklist")
        }
    }

    private var shownIssue: IssueTabTarget? {
        let shown = task.paneTabIDs
        return task.liveTabs.first { $0.kind == .issue && shown.contains($0.id) }?.issueTarget
    }

    private func open(_ account: LinearAccount, _ row: LinearBrowserIssue) {
        openTab?(state.tabTarget(for: row, in: account))
    }
}

/// The line between two panes, with a wider invisible grip to drag it by.
private struct SplitDivider: View {
    static let hitWidth: CGFloat = 9

    let x: CGFloat
    /// Where the divider is drawn when the drag starts.
    let onBegan: (CGFloat) -> Void
    /// The divider's position and the pointer's velocity, in points per second.
    let onChanged: (CGFloat, CGFloat) -> Void
    let onEnded: () -> Void
    let onCancelled: () -> Void
    let onReset: () -> Void

    @State private var isHovering = false
    @State private var dragStartX: CGFloat?
    @GestureState private var isDragging = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.separator)
                .frame(width: SplitLayout.dividerWidth)
        }
        .frame(width: Self.hitWidth)
        .contentShape(.rect)
        .gesture(
            // Past a double-click's wobble, so a reset never starts a drag.
            // Measured in the content's space, not the divider's own: the
            // divider moves with the drag, so a local translation feeds back.
            DragGesture(minimumDistance: 3, coordinateSpace: .named(TabContentView.coordinateSpace))
                .updating($isDragging) { _, dragging, _ in dragging = true }
                .onChanged { value in
                    if dragStartX == nil {
                        SplitDividerCursor.shared.set(.drag, held: true)
                        onBegan(x)
                    }
                    let start = dragStartX ?? x
                    dragStartX = start
                    onChanged(start + value.translation.width, value.velocity.width)
                }
                .onEnded { _ in
                    dragStartX = nil
                    SplitDividerCursor.shared.set(.drag, held: false)
                    onEnded()
                }
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded(onReset))
        // A cancelled gesture resets its state without calling onEnded.
        .onChange(of: isDragging) { _, dragging in
            guard !dragging, dragStartX != nil else { return }
            dragStartX = nil
            SplitDividerCursor.shared.set(.drag, held: false)
            onCancelled()
        }
        .plumeHover { hovering in
            guard hovering != isHovering else { return }
            isHovering = hovering
            SplitDividerCursor.shared.set(.hover, held: hovering)
        }
        .onDisappear {
            if isHovering { SplitDividerCursor.shared.set(.hover, held: false) }
            if dragStartX != nil {
                dragStartX = nil
                SplitDividerCursor.shared.set(.drag, held: false)
                onCancelled()
            }
        }
        .plumeID(AccessibilityID.splitDivider, invoke: onReset)
    }
}

/// An agent tab, showing whichever view its transport implies: a headless
/// tab has no PTY and always renders chat; a terminal tab always renders the
/// terminal.
private struct AgentTabContent: View {
    @Bindable var task: WorkTask
    let tab: TaskTab
    let isVisible: Bool
    let isFocused: Bool

    var body: some View {
        switch tab.transport {
        case .headless:
            HeadlessAgentTabContent(task: task, tab: tab, isVisible: isVisible, isFocused: isFocused)
        case .terminal:
            if let session = SurfaceManager.shared.existingSession(for: tab.id) {
                TerminalTabView(session: session, tabID: tab.id, isVisible: isVisible, isFocused: isFocused)
            } else if let sessionID = tab.agentSessionID, !sessionID.isEmpty {
                AutoResumingAgentTabView(task: task, tab: tab, isSelected: isVisible, isFocused: isFocused)
            } else {
                AgentFirstMessageView(task: task, tab: tab, isVisible: isVisible, isFocused: isFocused)
            }
        }
    }
}

/// A headless agent tab: always chat, auto-resuming its session the first
/// time it becomes visible — mirrors `AutoResumingAgentTabView`'s timing, but
/// against `AgentSessionManager` instead of `SurfaceManager`.
private struct HeadlessAgentTabContent: View {
    @Bindable var task: WorkTask
    let tab: TaskTab
    let isVisible: Bool
    let isFocused: Bool

    @State private var hasResumed = false
    @State private var settings = AppSettings.shared

    /// Only on-screen tabs build their chat. Nothing here owns a process —
    /// `AgentSessionManager` does — so unmounting costs a rebuild on the
    /// way back, where staying mounted costs a live `ScrollView` per hidden
    /// tab, each still laying out against a zero-height viewport.
    var body: some View {
        Group {
            if isVisible {
                ChatTabView(task: task, tab: tab, isVisible: isVisible, isFocused: isFocused)
                    .plumeTheme(bodySize: CGFloat(settings.chatFontSize))
            } else {
                Color.clear
            }
        }
        .onChange(of: isVisible, initial: true) { _, visible in
            guard visible else { return }
            resumeIfNeeded()
        }
        // Picking a conversation to resume sets the ID on a tab that is
        // already visible, so visibility alone would never fire again.
        .onChange(of: tab.agentSessionID) { _, _ in
            guard isVisible else { return }
            resumeIfNeeded()
        }
        .onChange(of: OrphanedAgentReaper.shared.hasFinished) { _, _ in
            guard isVisible else { return }
            resumeIfNeeded()
        }
    }

    private func resumeIfNeeded() {
        guard !hasResumed else { return }
        let reaper = OrphanedAgentReaper.shared
        reaper.start()
        guard reaper.hasFinished else { return }
        guard let directory = TabDirectoryStore.shared.directory(for: tab), canResume else { return }
        guard !FileManager.default.fileExists(atPath: directory) else { return resume() }
        // With no folder left, the launch starts nothing and reports which one is missing.
        let sessionID = tab.agentSessionID
        Task {
            guard await AgentLauncher.hasNoFolderToResumeFrom(tab),
                  !tab.isDeleted, tab.task != nil, tab.agentSessionID == sessionID,
                  !hasResumed, canResume
            else { return }
            resume()
        }
    }

    private func resume() {
        hasResumed = true
        AgentLauncher.launch(message: nil, task: task, tab: tab, resumeSessionID: tab.agentSessionID, isOpening: true)
    }

    /// Whether anything but a missing folder stops a resume.
    private var canResume: Bool {
        AgentAutoResume.shouldResume(
            agentSessionID: tab.agentSessionID,
            workingDirectoryPath: TabDirectoryStore.shared.directory(for: tab),
            hasExistingSurfaceSession: AgentSessionManager.shared.existingSession(for: tab.id) != nil,
            isSessionWrittenElsewhere: isSessionWrittenElsewhere(),
            directoryExists: { _ in true }
        )
    }

    /// True when an agent orphaned by a previous run is still appending to
    /// this tab's transcript. Resuming on top of one forks the transcript and
    /// leaves both sides blind to the other's turns.
    private func isSessionWrittenElsewhere() -> Bool {
        switch tab.provider {
        case .codex:
            return AgentSessionManager.shared.isCodexThreadOwnedElsewhere(tab.agentSessionID, by: tab.id)
        case .antigravity:
            return false
        case .claudeCode:
            break
        }
        guard
            let sessionID = tab.agentSessionID,
            let workingDirectory = TabDirectoryStore.shared.directory(for: tab)
        else { return false }

        let transcript = SessionJSONLReader.transcriptPath(
            workingDirectory: workingDirectory,
            sessionID: sessionID
        )
        let modified = try? FileManager.default
            .attributesOfItem(atPath: transcript)[.modificationDate] as? Date

        return OrphanedSessionDetector.isWrittenElsewhere(
            transcriptModifiedAt: modified ?? nil,
            now: Date(),
            candidatePIDs: ClaudeProcessScanner.plumeLaunchedProcessIDs(),
            ownedPIDs: AgentSessionManager.shared.ownedProcessIdentifiers
        )
    }
}

/// Owns one terminal tab's session, so the surface lookup and the title
/// reporting happen outside `body`.
///
/// Both write shared state — `SurfaceManager`'s task association and
/// `TitleStore`'s titles — and a write to `@Observable` state during a body
/// evaluation invalidates the very view being rendered, which spins the
/// render loop.
private struct TerminalTabHost: View {
    let task: WorkTask
    let tab: TaskTab
    let isVisible: Bool
    let isFocused: Bool

    @State private var session: TerminalSession?

    var body: some View {
        Group {
            if let session {
                TerminalTabView(session: session, tabID: tab.id, isVisible: isVisible, isFocused: isFocused)
                    .onChange(of: session.title, initial: true) { _, title in
                        // A shell tab's own escape-sequence title is as
                        // authoritative as a source gets, so it ranks the
                        // same as a control-plane reply.
                        TitleStore.shared.setTitle(title, forTab: tab.id, source: .reply)
                    }
                    .onChange(of: session.workingDirectory, initial: true) { _, directory in
                        TabDirectoryStore.shared.setDirectory(directory, forTab: tab)
                    }
            } else {
                Color.clear
            }
        }
        .task {
            guard session == nil else { return }
            // Options are read once at creation, so this places a new tab and
            // never moves a live one.
            // A tab opened to run a command already has its surface.
            if let existing = SurfaceManager.shared.existingSession(for: tab.id) {
                session = existing
                return
            }
            guard TerminalHistoryStore.recordsHistory(kind: tab.kind) else {
                session = SurfaceManager.shared.session(for: tab.id, options: shellOptions(replaying: nil))
                return
            }
            let closeCount = SurfaceManager.shared.closeCount(for: tab.id)
            var replay: TerminalReplay?
            // Recording would replace saved output that never reached the screen.
            var recordsHistory = true
            do {
                replay = try await TerminalHistoryStore.shared.makeReplay(for: tab.id)
            } catch {
                recordsHistory = false
            }
            // The wait lets another mount of this tab get here first, or the
            // tab close or its task archive.
            if let existing = SurfaceManager.shared.existingSession(for: tab.id) {
                session = existing
            } else if !Task.isCancelled, SurfaceManager.shared.closeCount(for: tab.id) == closeCount,
                      TerminalHistoryStore.canStartShell(in: tab) {
                let created = SurfaceManager.shared.session(for: tab.id, options: shellOptions(replaying: replay))
                created.recordsHistory = recordsHistory
                created.replay = replay
                session = created
                return
            }
            replay?.discard()
        }
    }

    private func shellOptions(replaying replay: TerminalReplay?) -> TerminalSurfaceOptions {
        var environment = LoginShellCommand.plumeEnvironment(taskID: task.id, tabID: tab.id)
        var command = LoginShellCommand.loginShell()
        if let replay {
            environment[LoginShellCommand.restoreHistoryEnvironmentKey] = replay.copy.path
            command = LoginShellCommand.replayingLoginShell(integration: GhosttyRuntime.shared.shellIntegration)
        }
        return TerminalSurfaceOptions(
            workingDirectory: TabDirectoryStore.shared.startingDirectory(for: tab, in: task),
            envVars: environment,
            command: command
        )
    }
}
