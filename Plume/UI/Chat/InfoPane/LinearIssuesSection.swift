import AppKit
import SwiftUI

/// What the Linear section does to the task. Each closure acts on the tab's
/// task, so the section never sees it.
struct InfoPaneLinearActions {
    let promote: (String) -> Void
    /// Demotes the issue to mentioned.
    let unlink: (String) -> Void
    /// Folds a lingering mentioned issue into the Mentioned section early.
    let moveToMentioned: (String) -> Void
    /// False when the text is not a Linear issue identifier or URL.
    let link: (String) -> Bool

    static let none = InfoPaneLinearActions(
        promote: { _ in }, unlink: { _ in }, moveToMentioned: { _ in }, link: { _ in false }
    )
}

struct LinearIssuesSection: View, ThemedView {
    @Environment(\.theme) var theme

    let linear: InfoPaneFacts.LinearFacts?
    let actions: InfoPaneLinearActions
    @Binding var showsPinned: Bool
    @Binding var showsStarted: Bool
    @Binding var showsCreated: Bool
    @Binding var showsMentioned: Bool

    @Environment(\.infoPaneIsOpen) private var isPaneOpen
    @State private var settings = AppSettings.shared
    @State private var showsLinkPopover = false
    @State private var isHoveringAdd = false
    @State private var showsAllPinned = false
    @State private var showsAllStarted = false
    @State private var showsAllCreated = false

    var body: some View {
        if let linear {
            let isExpanded = settings.infoPaneLinearExpanded && !linear.isEmpty
            let groups = InfoPaneLinearIssueGroups(main: linear.main, mentioned: linear.mentioned)
            InfoPaneBracketedSection(isExpanded: isExpanded, isDisclosable: !linear.isEmpty) {
                header(linear, isExpanded: isExpanded)
            } rows: {
                if isExpanded {
                    if groups.isGrouped {
                        if !groups.pinned.isEmpty {
                            collapsibleGroup(
                                title: "Pinned",
                                groups.pinned,
                                isExpanded: $showsPinned,
                                showsAll: $showsAllPinned,
                                accessibilityID: AccessibilityID.infoPaneLinearPinnedToggle
                            )
                        }
                        if !groups.started.isEmpty {
                            collapsibleGroup(
                                title: "Started",
                                groups.started,
                                isExpanded: $showsStarted,
                                showsAll: $showsAllStarted,
                                accessibilityID: AccessibilityID.infoPaneLinearStartedToggle
                            )
                        }
                        if !groups.created.isEmpty {
                            collapsibleGroup(
                                title: "Created",
                                groups.created,
                                isExpanded: $showsCreated,
                                showsAll: $showsAllCreated,
                                accessibilityID: AccessibilityID.infoPaneLinearCreatedToggle
                            )
                        }
                    } else if let only = groups.working.first {
                        IssueRow(issue: only, showsBubble: false, actions: actions)
                    }
                    ForEach(groups.lingering) {
                        IssueRow(issue: $0, showsBubble: true, actions: actions)
                    }
                    if !groups.mentioned.isEmpty {
                        mentioned(groups.mentioned)
                    }
                }
            }
            .preference(key: InfoPaneHoldsOpenKey.self, value: showsLinkPopover)
            .onChange(of: isPaneOpen) { _, isOpen in
                if !isOpen { showsLinkPopover = false }
            }
        }
    }

    private func header(_ linear: InfoPaneFacts.LinearFacts, isExpanded: Bool) -> some View {
        let hoveringAdd = isHoveringAdd && !linear.isEmpty
        return InfoPaneSectionHeader(
            title: "Linear",
            icon: .linear,
            isExpanded: isExpanded,
            accessibilityID: AccessibilityID.infoPaneLinearToggle,
            accessibilityValue: linear.isEmpty ? "empty" : nil,
            suppressesWash: hoveringAdd,
            reservesTrailingControl: true
        ) {
            if linear.isEmpty {
                showsLinkPopover = true
            } else {
                withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneLinearExpanded.toggle() }
            }
        } accessory: {
            if linear.workingCount > 0 {
                InfoPaneHeaderCount(count: linear.workingCount, accessibilityID: AccessibilityID.infoPaneLinearCount)
            }
        }
        .overlay(alignment: .trailing) {
            Button { showsLinkPopover = true } label: {
                InfoPaneHeaderPlus(isHovering: hoveringAdd)
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.colors.selection)
            .plumeHover { isHoveringAdd = $0 }
            .help("Pin a Linear issue to this conversation")
            .plumeID(AccessibilityID.infoPaneLinearAddButton)
            .padding(-OverlaidControlWash.inset)
            .popover(isPresented: $showsLinkPopover, arrowEdge: .bottom) {
                LinkIssuePopover(actions: actions, isPresented: $showsLinkPopover)
            }
        }
    }

    private func collapsibleGroup(
        title: String,
        _ issues: [InfoPaneFacts.LinearIssueFacts],
        isExpanded: Binding<Bool>,
        showsAll: Binding<Bool>,
        accessibilityID: String
    ) -> some View {
        let cap = LinearIssueCap.layout(total: issues.count, isExpanded: showsAll.wrappedValue)
        return InfoPaneBracketedSection(isExpanded: isExpanded.wrappedValue, level: .nested) {
            InfoPaneSubgroupHeader(
                title: title,
                count: issues.count,
                isExpanded: isExpanded.wrappedValue,
                accessibilityID: accessibilityID
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { isExpanded.wrappedValue.toggle() }
            }
        } rows: {
            if isExpanded.wrappedValue {
                ForEach(issues.prefix(cap.visibleCount)) { IssueRow(issue: $0, showsBubble: false, actions: actions) }
                if let toggleTitle = cap.toggleTitle, let symbol = cap.toggleSymbol {
                    capToggle(title: toggleTitle, symbol: symbol, label: title, showsAll: showsAll)
                }
            }
        }
    }

    private func capToggle(title: String, symbol: String, label: String, showsAll: Binding<Bool>) -> some View {
        Button {
            withAnimation(InfoPaneLayout.sectionAnimation) { showsAll.wrappedValue.toggle() }
        } label: {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon { Image(systemName: symbol) }
                Text(title)
                Spacer(minLength: 0)
            }
            .emphasis(.subtle)
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .plumeID(AccessibilityID.infoPaneLinearCapToggle, label: label, value: showsAll.wrappedValue ? "expanded" : "collapsed")
    }

    private func mentioned(_ issues: [InfoPaneFacts.LinearIssueFacts]) -> some View {
        InfoPaneBracketedSection(isExpanded: showsMentioned, level: .nested) {
            InfoPaneSubgroupHeader(
                title: "Mentioned",
                count: issues.count,
                isExpanded: showsMentioned,
                accessibilityID: AccessibilityID.infoPaneLinearMentionedToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { showsMentioned.toggle() }
            }
        } rows: {
            if showsMentioned {
                ForEach(issues) { IssueRow(issue: $0, showsBubble: false, actions: actions) }
            }
        }
    }
}

/// The working issues split into Pinned, Started, and Created, each its own
/// labeled subsection; a mentioned issue still lingering among them (not yet
/// settled) stays inline, exactly as before the split.
struct InfoPaneLinearIssueGroups: Equatable {
    let pinned: [InfoPaneFacts.LinearIssueFacts]
    let started: [InfoPaneFacts.LinearIssueFacts]
    let created: [InfoPaneFacts.LinearIssueFacts]
    let lingering: [InfoPaneFacts.LinearIssueFacts]
    let mentioned: [InfoPaneFacts.LinearIssueFacts]

    init(main: [InfoPaneFacts.LinearIssueFacts], mentioned: [InfoPaneFacts.LinearIssueFacts]) {
        let working = main.filter { $0.role == .working }
        lingering = main.filter { $0.role != .working }
        pinned = working.filter { $0.category == .pinned }
        started = working.filter { $0.category == .started }
        created = working.filter { $0.category == .created }
        self.mentioned = mentioned
    }

    var working: [InfoPaneFacts.LinearIssueFacts] { pinned + started + created }

    /// A lone row has no header of its own for Pinned, Started, or Created.
    /// A lone Mentioned issue still gets a labeled section, the precedent
    /// the pull requests section set.
    var isGrouped: Bool {
        let total = pinned.count + started.count + created.count + mentioned.count
        return total > 1 || (total == 1 && mentioned.count == 1)
    }
}

private enum LinearIssueCategory {
    case pinned, started, created
}

private extension InfoPaneFacts.LinearIssueFacts {
    var category: LinearIssueCategory? {
        guard role == .working else { return nil }
        if !sources.isDisjoint(with: [.manual, .promoted, .branch, .pullRequest]) { return .pinned }
        if sources.contains(.agentStarted) { return .started }
        if createdByAgent { return .created }
        return nil
    }
}

/// Clicking opens the issue where its project's setting says. The open mark
/// sits atop the trailing edge, with the actions menu below it. A mentioned
/// issue opens its menu instead, so the menu takes the open mark's place. A
/// working issue with no URL yet also opens its menu, and shows no mark.
struct IssueRow: View, ThemedView {
    @Environment(\.openIssueTab) private var openIssueTab
    @Environment(\.openSettings) private var openSettings
    @Environment(\.chatLinkDirectory) private var linkDirectory
    @Environment(\.theme) var theme

    let issue: InfoPaneFacts.LinearIssueFacts
    /// Marks a mentioned issue lingering among the working ones.
    let showsBubble: Bool
    let actions: InfoPaneLinearActions
    /// Draws its mark under the status glyph.
    var requestForge: ForgeKind?
    /// Pull requests for this issue that no row beneath it shows.
    var otherRequests: [String] = []
    /// The collapse line's key while its pull requests show as rows
    /// beneath it.
    var lineBelowKey: String?
    /// Where it sits in the stack, when it heads branches there.
    var graphRow: InfoPaneFacts.StackFacts.GraphRow?
    /// Nests it under a flipped pull request.
    var indent: CGFloat = 0

    @Environment(\.infoPaneRowsMovedAt) private var rowsMovedAt
    @State private var isHoveringMenu = false
    @State private var titleHeight: CGFloat?

    private var menuIsPrimary: Bool { issue.role == .mentioned }

    var body: some View {
        Button(action: activate) {
            HStack(alignment: .top, spacing: InfoPaneLayout.columnSpacing) {
                if let graphRow { StackNode(graphRow: graphRow) { icon } } else { InfoPaneIcon { icon } }
                VStack(alignment: .leading, spacing: Spacing.xxxs) {
                    FadeWipeText(issue.title ?? issue.identifier) {
                        Text($0)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .emphasis(showsBubble || issue.role == .mentioned ? .secondary : .primary)
                    }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { titleHeight = $0 }
                    detailLine
                }
                Spacer(minLength: Spacing.xxs)
                LinkOpenIcon()
                    .frame(width: InfoPaneLayout.iconColumnWidth)
                    .opacity(opensIssue ? 1 : 0)
            }
            .overlay(alignment: .topLeading) { lineToChildren }
            .padding(.leading, indent)
        }
        .buttonStyle(InfoPaneRowButtonStyle(suppressesWash: isHoveringMenu))
        .contextMenu { menuItems }
        .help(issue.title.map { "\(issue.identifier) \($0)" } ?? issue.identifier)
        .plumeID(
            AccessibilityID.infoPaneLinearIssueRow,
            label: issue.identifier,
            value: issue.statusWord ?? issue.stateName,
            invoke: activate
        )
        .overlay(alignment: menuIsPrimary ? .topTrailing : .bottomTrailing) { actionsMenu }
    }

    @ViewBuilder
    private var lineToChildren: some View {
        if let lineBelowKey {
            ChildrenLine(key: lineBelowKey) { icon }
                .padding(.bottom, -InfoPaneLayout.rowVerticalPadding)
        }
    }

    private var opensIssue: Bool { issue.role == .working && issue.url != nil }

    @ViewBuilder
    private var icon: some View {
        if showsBubble {
            Image(systemName: "questionmark.bubble").emphasis(.secondary)
        } else if let type = issue.stateType {
            LinearIssueGlyph(stateType: type, progress: issue.startedProgress, colorHex: issue.stateColor, changeKey: issue.id)
                .modifier(ForgeMarkBelow(forge: requestForge))
        } else {
            Image(systemName: "circle.dotted")
                .emphasis(.subtle)
                .modifier(ForgeMarkBelow(forge: requestForge))
        }
    }

    /// Always drawn, so the actions menu has a second line to sit on.
    private var detailLine: some View {
        let parts = [issue.title != nil ? issue.identifier : nil] + detailParts
        let detail = parts.compactMap { $0 }.joined(separator: " · ")
        return Text(detail.isEmpty ? issue.identifier : detail)
            .lineLimit(1)
            .truncationMode(.tail)
            .emphasis(.subtle)
    }

    private var detailParts: [String] {
        [issue.statusWord, issue.stateName].compactMap(\.self)
            + otherRequests
            + [issue.assignee, issue.attribution].compactMap(\.self)
    }

    private func activate() {
        guard RowsMovedGuard.allowsActivation(rowsMovedAt: rowsMovedAt) else { return }
        if issue.role == .working, let url = issue.url {
            ChatLinkOpener.open(.web(url), directory: linkDirectory)
        } else {
            RowMenu.popUp(menuEntries)
        }
    }

    private var actionsMenu: some View {
        Menu { menuItems } label: {
            // On the title's line when it stands in for the open mark.
            RowMenuLabel(lineHeight: menuIsPrimary ? titleHeight : nil, isHovering: isHoveringMenu)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(AnyShapeStyle.role(theme.colors.selection, when: menuIsPrimary, otherwise: .subtle))
        .plumeHover { isHoveringMenu = $0 }
        .padding(-OverlaidControlWash.inset)
        .padding(menuIsPrimary ? .top : .bottom, InfoPaneLayout.rowVerticalPadding)
        .help("Linear issue actions")
        .plumeID(AccessibilityID.infoPaneLinearRowMenu, label: issue.identifier)
        .background { menuItemRegistrations }
    }

    private var menuItems: some View { RowMenuItems(entries: menuEntries) }

    private var menuItemRegistrations: some View {
        RowMenuItemRegistrations(entries: menuEntries, label: issue.identifier)
    }

    private var menuEntries: [RowMenu.Entry] {
        Self.menuEntries(issue: issue, showsBubble: showsBubble, actions: actions, openIssueTab: openIssueTab, openSettings: openSettings)
    }

    static func menuEntries(
        issue: InfoPaneFacts.LinearIssueFacts,
        showsBubble: Bool,
        actions: InfoPaneLinearActions,
        openIssueTab: ((IssueTabTarget) -> Void)?,
        openSettings: OpenSettingsAction,
        labEnabled: Bool = AppSettings.shared.labsIssuesEnabled
    ) -> [RowMenu.Entry] {
        let identifier = issue.identifier
        var entries: [RowMenu.Entry] = []
        if issue.role == .mentioned {
            entries.append(.action("Pin to Conversation", AccessibilityID.infoPaneLinearLinkToConversationButton, isEnabled: true) {
                actions.promote(identifier)
            })
            entries.append(.divider)
        }
        if labEnabled, let openIssueTab, let url = issue.url,
           let target = LinearStore.shared.issueTabTarget(identifier: identifier, url: url) {
            entries.append(.action("Open in Plume", "info-pane-linear-open-tab", isEnabled: true) {
                openIssueTab(target)
            })
        }
        entries.append(.action("Open in Linear", AccessibilityID.infoPaneLinearOpenButton, isEnabled: issue.url != nil) {
            if let url = issue.url { NSWorkspace.shared.open(url) }
        })
        entries.append(.action("Copy Identifier", AccessibilityID.infoPaneLinearCopyButton, isEnabled: true) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(identifier, forType: .string)
        })
        entries.append(.action("Copy Link", AccessibilityID.infoPaneLinearCopyLinkButton, isEnabled: issue.url != nil) {
            guard let url = issue.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        })
        if labEnabled {
            entries.append(.action("Always Open Issues In…", AccessibilityID.infoPaneLinearAlwaysOpenInButton, isEnabled: true) {
                UserDefaults.standard.set(SettingsPane.projects.rawValue, forKey: SettingsPane.selectionKey)
                openSettings()
            })
        }
        if issue.role == .working {
            entries.append(.divider)
            entries.append(.action("Unpin from Conversation", AccessibilityID.infoPaneLinearUnlinkButton, isEnabled: !issue.sources.contains(.pullRequest)) {
                actions.unlink(identifier)
            })
        } else if showsBubble {
            entries.append(.divider)
            entries.append(.action("Move to Mentioned", AccessibilityID.infoPaneLinearMoveToMentionedButton, isEnabled: true) {
                actions.moveToMentioned(identifier)
            })
        }
        return entries
    }
}

/// Keeps a row's content clear of the control laid over its trailing edge.
struct OverlaidControlSpace: View {
    var body: some View {
        Color.clear.frame(width: InfoPaneLayout.iconColumnWidth, height: 1)
    }
}

/// The hover wash of a control laid over a row, which replaces the row's own.
/// It goes inside the control's label, so the control's bounds, and so what
/// a click and the hover reach, are the washed rect. The control then takes
/// back the room with `.padding(-inset)`, so it lays out at its glyph's size.
struct OverlaidControlWash: ViewModifier, ThemedView {
    static let inset: CGFloat = 3

    @Environment(\.theme) var theme
    let isHovering: Bool

    func body(content: Content) -> some View {
        content
            .padding(Self.inset)
            .contentShape(.rect)
            .background(isHovering ? colors.surfaceTint : Color.clear, in: .rect(cornerRadius: CornerRadius.small))
    }
}

private struct LinkIssuePopover: View, ThemedView {
    @Environment(\.theme) var theme

    let actions: InfoPaneLinearActions
    @Binding var isPresented: Bool

    @State private var text = ""
    @State private var showsError = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                TextField("PLUME-123 or issue URL", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit(link)
                    .frame(width: 220)
                    .plumeID(AccessibilityID.infoPaneLinearLinkField, value: text, setValue: { text = $0 })
                Button("Pin", action: link)
                    .tint(theme.colors.selection)
                    .plumeID(AccessibilityID.infoPaneLinearLinkButton, invoke: link)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if showsError {
                Text("Not a Linear issue identifier")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.s)
        .onAppear { fieldFocused = true }
        .onChange(of: text) { showsError = false }
    }

    private func link() {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if actions.link(text) {
            text = ""
            showsError = false
            isPresented = false
        } else {
            showsError = true
        }
    }
}
