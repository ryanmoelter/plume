import SwiftUI
import UniformTypeIdentifiers

/// The info pane's sections — subagents, background tasks, the plan, and where
/// the conversation runs — shared by every presentation.
///
/// Every icon centers in a column `InfoPaneLayout.iconColumnWidth` wide, so
/// the text beside the icons starts on one edge. A collapsible section's
/// stub is its header's icon, and its bar sits in the pane's padding to the
/// left (`InfoPaneBracketedSection`).
struct InfoPaneContent: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatLinkTabID) private var linkTabID

    let facts: InfoPaneFacts
    let headerButton: InfoPaneHeaderButton?
    let onOpenSubagent: (SubagentTranscript) -> Void
    /// Nil where a task's output can't be shown, as on a Codex tab.
    var onOpenBackgroundTask: ((BackgroundTaskOutputTarget) -> Void)?
    let onOpenPlan: () -> Void
    let onOpenSideChat: () -> Void
    let remoteControlSession: (any AgentSession)?
    let linearActions: InfoPaneLinearActions
    var pullRequestActions: InfoPanePullRequestActions = .none
    var folderActions: InfoPaneFolderActions = .none
    var onSelectTab: (UUID) -> Void = { _ in }
    /// Held by the presentation, which outlives this view as the side pane
    /// opens and closes.
    @Binding var showsCompleted: Bool
    @Binding var showsPinnedLinearIssues: Bool
    @Binding var showsStartedLinearIssues: Bool
    @Binding var showsCreatedLinearIssues: Bool
    @Binding var showsMentionedLinearIssues: Bool
    @Binding var showsPinnedPullRequests: Bool
    @Binding var showsEditedPullRequests: Bool
    @Binding var showsMentionedPullRequests: Bool
    @Binding var showsMentionedLinks: Bool
    @Binding var expandedLinkIssues: Set<String>

    @State private var settings = AppSettings.shared
    @State private var isFolderDropTargeted = false

    var body: some View {
        let linkedWork = linkedWork
        VStack(alignment: .leading, spacing: 0) {
            InfoPaneHeader(button: headerButton) {
                Text("Info")
                    .font(typography.caption.font.weight(.semibold))
                    .emphasis(.secondary)
            }
            .padding(.bottom, InfoPaneLayout.rowVerticalPadding)
            ForEach(facts.sections, id: \.self) { section in
                self.section(section, linkedWork: linkedWork)
            }
            #if DEBUG
            if let headless = remoteControlSession as? HeadlessSession, !headless.toolNames.isEmpty {
                AgentToolsSection(names: headless.toolNames)
            }
            #endif
        }
        // A subagent that stops working drops its activity line, so the rows
        // below move with that row as it closes up.
        .animation(InfoPaneLayout.sectionAnimation, value: facts.workingSubagentIDs)
        // Here rather than on the Links section, so the sections below move
        // with its rows.
        .animation(InfoPaneLayout.sectionAnimation, value: linkedWork?.placement)
        .animation(reduceMotion ? nil : InfoPaneLayout.sectionAnimation, value: facts.turnProgress)
        .font(typography.caption.font)
        .environment(\.infoPaneRowWash, .paneWidth)
        .overlay {
            if isFolderDropTargeted {
                RoundedRectangle(cornerRadius: CornerRadius.medium)
                    .strokeBorder(colors.selection, lineWidth: 2)
                    .padding(-Spacing.xs)
            }
        }
        .onDrop(
            of: [.fileURL],
            delegate: AddFolderDropDelegate(
                isEnabled: facts.canEditFolders,
                isTargeted: $isFolderDropTargeted,
                add: folderActions.add
            )
        )
    }

    /// Nil unless the Links section shows.
    private var linkedWork: InfoPaneLinkedWork? {
        guard facts.sections.contains(.links), let linear = facts.linear else { return nil }
        return InfoPaneLinkedWork(
            linear: linear,
            items: InfoPanePullRequestItem.items(branch: facts.pullRequest, linked: facts.linkedPullRequests),
            stack: facts.stack,
            branchForge: facts.pullRequest?.forge
        )
    }

    @ViewBuilder
    private func section(_ section: InfoPaneSection, linkedWork: InfoPaneLinkedWork?) -> some View {
        switch section {
        case .parentSession: parentSession
        case .childSessions: childSessions
        case .subagents: subagents
        case .workflows: workflows
        case .backgroundTasks: backgroundTasks
        case .progress:
            if let progress = facts.turnProgress { CodexProgressSection(progress: progress) }
        case .plan: plan
        case .artifacts: artifacts
        case .sideChat: sideChat
        case .remoteControl:
            if let remoteControlSession { RemoteControlRow(session: remoteControlSession, childTabIDs: facts.childSessions.map(\.id)) }
        case .folder:
            FoldersSection(
                workingDirectoryName: facts.folder,
                rows: facts.folderRows,
                canEdit: facts.canEditFolders,
                restart: facts.folderRestart,
                actions: folderActions
            )
        case .branch: branch
        case .pullRequests:
            PullRequestsSection(
                items: InfoPanePullRequestItem.items(branch: facts.pullRequest, linked: facts.linkedPullRequests),
                branchForge: facts.pullRequest?.forge,
                stack: facts.stack,
                canPin: facts.canPinPullRequests,
                tabID: facts.tabID,
                actions: pullRequestActions,
                showsPinned: $showsPinnedPullRequests,
                showsEdited: $showsEditedPullRequests,
                showsMentioned: $showsMentionedPullRequests
            )
        case .linearIssues:
            LinearIssuesSection(
                linear: facts.linear,
                actions: linearActions,
                showsPinned: $showsPinnedLinearIssues,
                showsStarted: $showsStartedLinearIssues,
                showsCreated: $showsCreatedLinearIssues,
                showsMentioned: $showsMentionedLinearIssues
            )
        case .links:
            if let linkedWork {
                LinksSection(
                    work: linkedWork,
                    references: facts.linkedPullRequests.map(\.reference),
                    canPinPullRequests: facts.canPinPullRequests,
                    linearActions: linearActions,
                    pullRequestActions: pullRequestActions,
                    showsMentioned: $showsMentionedLinks,
                    expandedIssues: $expandedLinkIssues
                )
            }
        }
    }

    // MARK: Parent session

    @ViewBuilder
    private var parentSession: some View {
        if let parent = facts.parentSession {
            let isExpanded = settings.infoPaneParentSessionExpanded
            InfoPaneBracketedSection(isExpanded: isExpanded) {
                InfoPaneSectionHeader(
                    title: "Parent Session",
                    icon: .symbol("arrow.turn.left.up"),
                    isExpanded: isExpanded,
                    accessibilityID: AccessibilityID.infoPaneParentSessionToggle
                ) {
                    withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneParentSessionExpanded.toggle() }
                } accessory: {
                    InfoPaneHeaderCount(count: 1)
                    if !isExpanded {
                        StatusGlyphs(glyphs: [StatusGlyphs.Glyph(parent)])
                            .layoutPriority(1)
                    }
                }
            } rows: {
                if isExpanded {
                    InfoPaneSessionRow(
                        session: parent,
                        caption: parent.caption,
                        accessibilityID: AccessibilityID.infoPaneParentSessionRow
                    ) { onSelectTab(parent.id) }
                }
            }
        }
    }

    // MARK: Child sessions

    private var childSessions: some View {
        let isExpanded = settings.infoPaneSessionsExpanded
        return InfoPaneBracketedSection(isExpanded: isExpanded) {
            InfoPaneSectionHeader(
                title: "Sessions",
                icon: .symbol("arrow.turn.down.right"),
                isExpanded: isExpanded,
                accessibilityID: AccessibilityID.infoPaneSessionsToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneSessionsExpanded.toggle() }
            } accessory: {
                InfoPaneHeaderCount(count: facts.childSessions.count)
                if !isExpanded, !facts.childSessions.isEmpty {
                    StatusGlyphs(glyphs: facts.childSessions.map(StatusGlyphs.Glyph.init))
                        .layoutPriority(1)
                }
            }
        } rows: {
            if isExpanded {
                ForEach(facts.childSessions) { child in
                    InfoPaneSessionRow(
                        session: child,
                        caption: child.caption,
                        accessibilityID: AccessibilityID.infoPaneChildSessionRow
                    ) { onSelectTab(child.id) }
                }
            }
        }
    }

    // MARK: Subagents

    private var subagents: some View {
        let isExpanded = settings.infoPaneSubagentsExpanded
        return InfoPaneBracketedSection(isExpanded: isExpanded) {
            InfoPaneSectionHeader(
                title: "Subagents",
                icon: .symbol(StatusSymbol.subagents.name),
                isExpanded: isExpanded,
                accessibilityID: AccessibilityID.infoPaneSubagentsToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneSubagentsExpanded.toggle() }
            } accessory: {
                InfoPaneHeaderCount(count: facts.subagentCount)
                if !isExpanded, !facts.liveSubagents.isEmpty {
                    HStack(spacing: Spacing.xxs) {
                        StatusGlyphs(glyphs: facts.allLiveSubagents.map(StatusGlyphs.Glyph.init))
                        NestedTaskGlyphs(tasks: facts.allNestedBackgroundTasks, countEmphasis: .subtle)
                    }
                    .layoutPriority(1)
                }
            }
        } rows: {
            if isExpanded {
                ForEach(facts.liveSubagents) { subagentRow($0) }
                if !facts.completedSubagents.isEmpty {
                    completedSubagents
                }
            }
        }
    }

    private var completedSubagents: some View {
        InfoPaneBracketedSection(isExpanded: showsCompleted, level: .nested) {
            InfoPaneSubgroupHeader(
                title: "Completed",
                count: facts.completedSubagents.count,
                isExpanded: showsCompleted,
                accessibilityID: AccessibilityID.infoPaneCompletedToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { showsCompleted.toggle() }
            }
        } rows: {
            if showsCompleted {
                ForEach(facts.completedSubagents) { subagentRow($0) }
            }
        }
    }

    private func subagentRow(_ subagent: SubagentTranscript) -> AnyView {
        AnyView(
            VStack(alignment: .leading, spacing: 0) {
                InfoPaneSubagentRow(subagent: subagent, tabID: facts.tabID) { onOpenSubagent(subagent) }
                if let children = facts.subagentChildren[subagent.id] {
                    subagentChildren(children, of: subagent)
                }
            }
            .id(subagent.id)
        )
    }

    /// Indented so each child's icon sits under its parent's title.
    private func subagentChildren(_ children: InfoPaneFacts.SubagentChildren, of parent: SubagentTranscript) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children.liveSubagents) { subagentRow($0) }
            ForEach(children.backgroundTasks) { entry in
                backgroundTaskRow(entry, parent: parent)
            }
            ForEach(children.completedSubagents) { subagentRow($0) }
        }
        .padding(.leading, InfoPaneLayout.iconColumnWidth + InfoPaneLayout.columnSpacing)
        .plumeID(AccessibilityID.infoPaneSubagentChildren, label: parent.title)
    }

    // MARK: Workflows

    private var workflows: some View {
        let isExpanded = settings.infoPaneWorkflowsExpanded
        return InfoPaneBracketedSection(isExpanded: isExpanded) {
            InfoPaneSectionHeader(
                title: "Workflows",
                icon: .symbol(StatusSymbol.workflow.name),
                isExpanded: isExpanded,
                accessibilityID: AccessibilityID.infoPaneWorkflowsToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneWorkflowsExpanded.toggle() }
            } accessory: {
                InfoPaneHeaderCount(count: facts.workflows.count)
                if !isExpanded {
                    StatusGlyphs(glyphs: facts.workflows.map(StatusGlyphs.Glyph.init))
                        .layoutPriority(1)
                }
            }
        } rows: {
            if isExpanded {
                ForEach(facts.workflows) { workflowRow($0) }
            }
        }
    }

    private func workflowRow(_ run: WorkflowRun) -> some View {
        InfoPaneWorkflowRunRow(run: run, onOpenAgent: onOpenSubagent, tabID: facts.tabID)
            .id(run.id)
    }

    // MARK: Background tasks

    private var backgroundTasks: some View {
        let isGrouped = facts.backgroundTasks.count > 1
        return Group {
            if !isGrouped, let entry = facts.backgroundTasks.first {
                backgroundTaskRow(entry)
            } else {
                backgroundTaskSection
            }
        }
        .animation(InfoPaneLayout.sectionAnimation, value: isGrouped)
        // Folding a lone task's row under a collapsed header would read as
        // the task vanishing, so a section that just formed opens.
        .onChange(of: isGrouped) { _, isGrouped in
            if isGrouped { settings.infoPaneBackgroundTasksExpanded = true }
        }
    }

    private var backgroundTaskSection: some View {
        let isExpanded = settings.infoPaneBackgroundTasksExpanded
        let count = BackgroundWorkCount(facts.backgroundTasks)
        return InfoPaneBracketedSection(isExpanded: isExpanded) {
            InfoPaneSectionHeader(
                title: facts.isMonitorsOnly ? "Monitors" : "Background Tasks",
                icon: nil,
                isExpanded: isExpanded,
                accessibilityID: AccessibilityID.infoPaneBackgroundTasksToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneBackgroundTasksExpanded.toggle() }
            } accessory: {
                BackgroundWorkCountGlyphs(count: count, countEmphasis: .subtle)
                    .plumeID(AccessibilityID.infoPaneBackgroundTaskCounts, value: count.text)
            }
        } rows: {
            if isExpanded {
                ForEach(facts.backgroundTasks) { entry in
                    backgroundTaskRow(entry)
                }
            }
        }
    }

    /// Opens the task's output when its file is known; otherwise a plain row.
    @ViewBuilder
    private func backgroundTaskRow(_ entry: BackgroundTaskTracker.Entry, parent: SubagentTranscript? = nil) -> some View {
        let open = onOpenBackgroundTask.flatMap { open in
            BackgroundTaskOutputTarget(entry).map { target in { open(target) } }
        }
        let row = HStack(spacing: InfoPaneLayout.columnSpacing) {
            InfoPaneIcon {
                IconTransition(entry.kind.symbol.name, isSymbol: { _ in true }) {
                    Image(systemName: $0)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: InfoPaneLayout.columnSpacing) {
                Text(entry.description ?? entry.kind.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .emphasis(parent == nil ? .primary : .secondary)
                Spacer(minLength: Spacing.xxs)
                ElapsedLabel(since: entry.startedAt)
                    .emphasis(.subtle)
            }
        }
        Group {
            if let open {
                Button(action: open) { row }
                    .buttonStyle(InfoPaneRowButtonStyle())
                    .help("Show this \(entry.kind == .monitor ? "monitor" : "task")’s output")
            } else {
                row
                    .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
                    .help(entry.kind.label)
            }
        }
        .plumeID(
            AccessibilityID.infoPaneBackgroundTask,
            label: entry.description ?? entry.kind.label,
            value: parent.map { "under \($0.title)" },
            invoke: open
        )
    }

    // MARK: Plan

    private var plan: some View {
        Button(action: onOpenPlan) {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon { Image(systemName: StatusSymbol.plan.name) }
                FadeWipeText(facts.planTitle ?? "Plan") {
                    Text($0)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: Spacing.xxs)
                Image(systemName: "chevron.right")
                    .foregroundStyle(colors.selection)
            }
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .help("Open the plan this conversation produced")
        .plumeID(AccessibilityID.infoPanePlanRow)
    }

    // MARK: Artifacts

    private var artifacts: some View {
        let isExpanded = settings.infoPaneArtifactsExpanded
        return InfoPaneGroup(
            isGrouped: facts.artifacts.count > 1,
            expand: { settings.infoPaneArtifactsExpanded = true }
        ) {
            if let artifact = facts.artifacts.first { artifactRow(artifact, showsIcon: true) }
        } grouped: {
            InfoPaneBracketedSection(isExpanded: isExpanded) {
                InfoPaneSectionHeader(
                    title: "Artifacts",
                    icon: .symbol(ArtifactSymbol.outline),
                    count: facts.artifacts.count,
                    isExpanded: isExpanded,
                    accessibilityID: AccessibilityID.infoPaneArtifactsToggle
                ) {
                    withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneArtifactsExpanded.toggle() }
                }
            } rows: {
                if isExpanded {
                    ForEach(facts.artifacts) { artifactRow($0, showsIcon: false) }
                }
            }
        }
    }

    private func artifactRow(_ artifact: ConversationArtifact, showsIcon: Bool) -> some View {
        let title = artifact.title ?? "Untitled artifact"
        return Button {
            ChatLinkOpener.open(.web(artifact.url), besideTab: linkTabID)
        } label: {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon { Image(systemName: ArtifactSymbol.outline) }
                    .opacity(showsIcon ? 1 : 0)
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Spacing.xxs)
                LinkOpenIcon(opensInPlume: ChatLinkOpener.opensInWebTab(artifact.url))
            }
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .help(artifact.url.absoluteString)
        .plumeID(AccessibilityID.infoPaneArtifactRow, label: title, value: artifact.url.absoluteString) {
            ChatLinkOpener.open(.web(artifact.url), besideTab: linkTabID)
        }
    }

    // MARK: Side chat

    private var sideChat: some View {
        Button(action: onOpenSideChat) {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon { Image(systemName: SideQuestionChip.symbol) }
                Text("Side chats")
                Text("\(facts.sideChatCount)")
                    .emphasis(.subtle)
                Spacer(minLength: Spacing.xxs)
                Image(systemName: "chevron.right")
                    .foregroundStyle(colors.selection)
            }
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .help("Open the side chats")
        .plumeID(AccessibilityID.infoPaneSideChatRow)
    }

    // MARK: Where it runs

    @ViewBuilder
    private var branch: some View {
        if let branch = facts.branch {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon {
                    IconTransition(symbol: branch.isWorktree ? "tree" : "arrow.triangle.branch") {
                        Image(systemName: $0)
                    }
                }
                FadeWipeText(branch.name) {
                    Text($0)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: Spacing.xxs)
                Group {
                    if let ahead = branch.ahead, ahead > 0 { Text("↑\(ahead)") }
                    if let behind = branch.behind, behind > 0 { Text("↓\(behind)") }
                    if branch.isDirty {
                        Image(systemName: "circle.fill")
                            .imageScale(.small)
                            .help("Uncommitted changes")
                    }
                }
                .emphasis(.subtle)
            }
            .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
        }
    }
}

struct InfoPaneHeaderButton {
    let systemImage: String
    let help: String
    /// What the control server reads back, so a driver can tell the
    /// button's forms apart.
    let value: String
    let action: () -> Void
}

/// The pane's top row: a title on the leading edge, then the button that
/// collapses, pins or closes it.
struct InfoPaneHeader<Title: View>: View, ThemedView {
    @Environment(\.theme) var theme

    let button: InfoPaneHeaderButton?
    @ViewBuilder let title: Title

    var body: some View {
        HStack(spacing: InfoPaneLayout.columnSpacing) {
            title
            Spacer(minLength: 0)
            if let button {
                Button(action: button.action) {
                    Image(systemName: button.systemImage)
                        .frame(width: InfoPaneLayout.iconColumnWidth)
                }
                .buttonStyle(.plain)
                .emphasis(.secondary)
                .help(button.help)
                .accessibilityLabel(button.help)
                .plumeID(AccessibilityID.infoPaneCollapseButton, value: button.value)
            }
        }
        .font(typography.caption.font)
    }
}

/// The collapsed form: one icon per section with something to say, in a row.
struct InfoPaneCollapsedIcons: View, ThemedView {
    @Environment(\.theme) var theme

    let facts: InfoPaneFacts

    var body: some View {
        let sections = facts.collapsedSections
        HStack(spacing: Spacing.xs) {
            if sections.isEmpty {
                Image(systemName: InfoPaneLayout.symbol)
                    .emphasis(.secondary)
            }
            ForEach(sections, id: \.self) { section in
                icon(for: section)
            }
        }
        .font(typography.caption.font)
    }

    @ViewBuilder
    private func icon(for section: InfoPaneSection) -> some View {
        switch section {
        case .childSessions:
            HStack(spacing: Spacing.xxs) {
                Image(systemName: "arrow.turn.down.right")
                    .emphasis(.secondary)
                    .help("Sessions this conversation started")
                StatusGlyphs(glyphs: facts.childSessions.map(StatusGlyphs.Glyph.init))
            }
        case .subagents:
            HStack(spacing: Spacing.xxs) {
                Image(systemName: StatusSymbol.subagents.name)
                    .emphasis(.secondary)
                StatusGlyphs(glyphs: facts.allLiveSubagents.map(StatusGlyphs.Glyph.init))
                NestedTaskGlyphs(tasks: facts.allNestedBackgroundTasks)
            }
        case .workflows:
            HStack(spacing: Spacing.xxs) {
                Image(systemName: StatusSymbol.workflow.name)
                    .emphasis(.secondary)
                StatusGlyphs(glyphs: facts.workflows.filter { !$0.isFinished }.map(StatusGlyphs.Glyph.init))
            }
        case .backgroundTasks:
            let count = BackgroundWorkCount(facts.backgroundTasks)
            BackgroundWorkCountGlyphs(count: count)
                .emphasis(.secondary)
                .plumeID(AccessibilityID.infoPaneCollapsedBackgroundTaskCounts, value: count.text)
        case .progress:
            Image(systemName: "checklist").emphasis(.secondary).help("Progress")
        case .plan:
            Image(systemName: StatusSymbol.plan.name)
                .emphasis(.secondary)
        case .artifacts:
            HStack(spacing: Spacing.xxxs) {
                Image(systemName: ArtifactSymbol.outline)
                Text("\(facts.artifacts.count)")
            }
            .emphasis(.secondary)
        case .pullRequests: pullRequestIcon
        case .links:
            if (facts.linear?.workingCount ?? 0) > 0 { linearIcon }
            pullRequestIcon
        case .branch:
            Image(systemName: "tree")
                .emphasis(.secondary)
                .help("In a worktree")
        case .linearIssues: linearIcon
        case .remoteControl:
            Image(systemName: StatusSymbol.remoteControl.name)
                .foregroundStyle(colors.attention)
                .help("Remote Control is on")
        case .folder, .sideChat, .parentSession:
            EmptyView()
        }
    }

    @ViewBuilder
    private var pullRequestIcon: some View {
        if let pullRequest = facts.collapsedPullRequest, pullRequest.hasPullRequest {
            PullRequestChip(
                state: pullRequest.state,
                emphasis: .secondary,
                forge: pullRequest.forge,
                checkRollup: { pullRequest.checkRollup ?? $0.checkRollup() },
                showsNumber: false,
                font: typography.caption.font,
                fontSize: typography.caption.size,
                imageScale: .medium
            )
        } else if facts.stack != nil {
            Image(systemName: StackGraphLayout.symbol)
                .emphasis(.secondary)
                .help("This branch is in a stack")
        }
    }

    private var linearIcon: some View {
        HStack(spacing: Spacing.xxxs) {
            LinearLogo()
            Text("\(facts.linear?.workingCount ?? 0)")
        }
        .emphasis(.secondary)
        .help(facts.linear?.workingCount == 1 ? "1 Linear issue" : "\(facts.linear?.workingCount ?? 0) Linear issues")
    }
}

/// One status glyph per subagent or session, capped so a busy session can't
/// push the row past its container.
private struct StatusGlyphs: View, ThemedView {
    @Environment(\.theme) var theme

    struct Glyph: Identifiable {
        let id: String
        let status: TaskStatus
        var isUnread = false
        var showsRestingGlyph = false
        let title: String

        init(_ subagent: SubagentTranscript) {
            id = subagent.id
            status = subagent.status
            title = subagent.title
        }

        init(_ session: InfoPaneFacts.SessionFacts) {
            id = session.id.uuidString
            status = session.status
            isUnread = session.isUnread
            showsRestingGlyph = true
            title = session.title
        }

        init(_ run: WorkflowRun) {
            id = run.id
            status = run.status
            title = run.title
        }
    }

    let glyphs: [Glyph]

    private static let limit = 6

    var body: some View {
        HStack(spacing: Spacing.xxs) {
            ForEach(glyphs.prefix(Self.limit)) { glyph in
                StatusBadge(status: glyph.status, isUnread: glyph.isUnread, scalesDotWithFont: true, showsRestingGlyph: glyph.showsRestingGlyph)
                    .imageScale(.small)
                    .help(glyph.title)
            }
            if glyphs.count > Self.limit {
                Text("+\(glyphs.count - Self.limit)")
                    .emphasis(.subtle)
            }
        }
    }
}

/// Counts of the tasks nested under subagents, by kind, so a folded
/// Subagents section still shows them.
private struct NestedTaskGlyphs: View {
    let tasks: [BackgroundTaskTracker.Entry]
    var countEmphasis: Emphasis?

    var body: some View {
        let count = BackgroundWorkCount(tasks)
        if !count.isEmpty {
            BackgroundWorkCountGlyphs(count: count, countEmphasis: countEmphasis)
                .imageScale(.small)
                .emphasis(.secondary)
                .plumeID(AccessibilityID.infoPaneNestedTaskGlyphs, value: count.text)
        }
    }
}

extension EnvironmentValues {
    /// True while an indent line over the rows is hovered.
    @Entry var infoPaneSuppressesRowWash = false
}

/// A clickable pane row: insets that give its hover wash and click target
/// room, pulled back out so the row's icon and text stay on the pane's
/// columns.
struct InfoPaneRowButtonStyle: ButtonStyle {
    /// True while a control laid over the row is hovered and shows its own
    /// wash instead.
    var suppressesWash = false
    /// Draws the sidebar's selection fill, for the row whose item is open.
    var isSelected = false

    func makeBody(configuration: Configuration) -> some View {
        RowBody(configuration: configuration, suppressesWash: suppressesWash, isSelected: isSelected)
    }

    private struct RowBody: View, ThemedView {
        @Environment(\.theme) var theme
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.infoPaneRowWash) private var wash
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.appearsActive) private var appearsActive
        @Environment(\.infoPaneSuppressesRowWash) private var paneSuppressesWash
        @State private var isHovering = false
        let configuration: ButtonStyleConfiguration
        let suppressesWash: Bool
        let isSelected: Bool

        var body: some View {
            let showsWash = isEnabled && !suppressesWash && !paneSuppressesWash && (isHovering || configuration.isPressed)
            let fill = isSelected
                ? SidebarSelectionFill.wash(for: colorScheme, isActive: appearsActive)
                : showsWash ? colors.surfaceTint : Color.clear
            configuration.label
                .padding(.horizontal, wash.inset)
                .padding(.vertical, wash.verticalInset)
                .contentShape(.rect(cornerRadius: wash.cornerRadius))
                .background(fill, in: .rect(cornerRadius: wash.cornerRadius))
                .plumeHover { isHovering = $0 }
                .padding(.horizontal, -wash.inset)
        }
    }
}

/// A subagent row on the pane's columns. The row insets itself for its hover
/// wash; pulling it back out puts its badge in the pane's icon column.
private struct InfoPaneSubagentRow: View {
    @Environment(\.infoPaneRowWash) private var wash

    let subagent: SubagentTranscript
    let tabID: UUID
    let onOpen: () -> Void

    var body: some View {
        SubagentRow(
            subagent: subagent,
            tabID: tabID,
            columns: .infoPane(wash: wash),
            lineAnimation: InfoPaneLayout.sectionAnimation,
            showsProviderIcon: true,
            onOpen: onOpen
        )
        .padding(.horizontal, -wash.inset)
    }
}

/// A `Workflow` run on the pane's columns, opening each of its agents the way
/// a subagent row does.
private struct InfoPaneWorkflowRunRow: View {
    @Environment(\.infoPaneRowWash) private var wash

    let run: WorkflowRun
    let onOpenAgent: (SubagentTranscript) -> Void
    let tabID: UUID

    var body: some View {
        WorkflowRunRow(
            run: run,
            opener: ChatSubagentOpener(tabID: tabID, subagents: { [] }, open: onOpenAgent),
            columns: .infoPane(wash: wash),
            appliesListPadding: false
        )
    }
}

/// A parent or child session: clicking it selects that tab.
private struct InfoPaneSessionRow: View {
    @Environment(\.infoPaneRowWash) private var wash

    let session: InfoPaneFacts.SessionFacts
    let caption: String
    let accessibilityID: String
    let onSelect: () -> Void

    var body: some View {
        StatusRow(
            title: session.title,
            caption: Text(caption),
            columns: .infoPane(wash: wash),
            changeKey: session.id,
            onOpen: onSelect
        ) {
            StatusBadge(
                status: session.status,
                isUnread: session.isUnread,
                showsElapsed: false,
                scalesDotWithFont: true,
                showsRestingGlyph: true,
                changeKey: session.id
            )
        }
        .padding(.horizontal, -wash.inset)
        .help(session.title)
        .plumeID(accessibilityID, label: session.title, value: session.status.rawValue, invoke: onSelect)
    }
}

extension StatusRowColumns {
    static func infoPane(wash: InfoPaneRowWash) -> StatusRowColumns {
        var columns = StatusRowColumns.infoPane
        columns.leadingWashInset = wash.inset
        columns.trailingWashInset = wash.inset
        columns.washCornerRadius = wash.cornerRadius
        return columns
    }
}

/// How far a clickable row's hover wash and click target reach past its
/// content.
struct InfoPaneRowWash {
    var inset: CGFloat
    var verticalInset = InfoPaneLayout.rowVerticalPadding
    var cornerRadius: CGFloat

    static let rounded = InfoPaneRowWash(inset: SubagentRow.Columns.washInset, cornerRadius: CornerRadius.medium)
    /// Spans the pane edge to edge, across the brackets in its padding, which
    /// draw over the wash. The pane's own corners round it, so it has none.
    static let paneWidth = InfoPaneRowWash(inset: InfoPaneLayout.panePadding, cornerRadius: 0)
}

extension EnvironmentValues {
    @Entry var infoPaneRowWash = InfoPaneRowWash.rounded
}

/// One cell of the pane's icon column.
struct InfoPaneIcon<Icon: View>: View {
    @ViewBuilder let icon: Icon

    var body: some View {
        icon.frame(width: InfoPaneLayout.iconColumnWidth, alignment: .center)
    }
}

struct DisclosureChevron: View {
    let isExpanded: Bool

    var body: some View {
        Image(systemName: "chevron.down")
            .rotationEffect(.degrees(isExpanded ? 0 : 90))
    }
}

extension InfoPaneFacts {
    var isMonitorsOnly: Bool {
        backgroundTasks.allSatisfy { $0.kind == .monitor }
    }

    var workingSubagentIDs: Set<String> {
        Set(allLiveSubagents.filter { $0.status == .working }.map(\.id))
    }
}
