import AppKit
import SwiftUI

/// What the pull request section does to the task. Each closure acts on the
/// tab's task, so the section never sees it.
struct InfoPanePullRequestActions {
    let pin: (PullRequestReference) -> Void
    let unpin: (PullRequestReference) -> Void
    let pinInput: (String) -> Bool

    static let none = InfoPanePullRequestActions(pin: { _ in }, unpin: { _ in }, pinInput: { _ in false })
}

/// One row of the pull request section, whichever way the pull request
/// reached the task.
struct InfoPanePullRequestItem: Equatable, Identifiable {
    enum Role: String {
        /// The pull request of the branch the conversation runs on.
        case branch
        case pinned
        case mentioned
    }

    let id: String
    let role: Role
    let number: Int
    /// Nil until the forge has answered, and when it cannot.
    let summary: PullRequestSummary?
    let url: URL?
    /// Nil for the branch's own, which is never pinned.
    let reference: PullRequestReference?
    let forge: ForgeKind?
    /// What the title reads before the forge has answered.
    let placeholderTitle: String
    var headBranch: String?
    /// The checkout's own, which a chip draws stronger.
    var isCurrent = false

    var title: String { summary?.title ?? placeholderTitle }
    var numberLabel: String { (forge ?? .github).requestNumberLabel(number) }

    /// The branch's own first, then pinned, then mentioned.
    static func items(
        branch: InfoPaneFacts.PullRequestFacts?,
        linked: [InfoPaneFacts.LinkedPullRequestFacts]
    ) -> [InfoPanePullRequestItem] {
        items(branches: branch.map { [(id: "branch", facts: $0)] } ?? [], linked: linked)
    }

    /// `branches` are each checkout's own, by an id unique among them.
    static func items(
        branches: [(id: String, facts: InfoPaneFacts.PullRequestFacts)],
        linked: [InfoPaneFacts.LinkedPullRequestFacts]
    ) -> [InfoPanePullRequestItem] {
        var items = branches.compactMap { InfoPanePullRequestItem(branch: $0.facts, id: $0.id) }
        for role in [Role.pinned, .mentioned] {
            let inRole = linked.filter { Role($0.role) == role }
            let summaries = inRole.map { $0.pullRequest.map(PullRequestSummary.init) }
            for (linked, summary) in PullRequestStatusOrder.sorted(Array(zip(inRole, summaries)), summary: { $0.1 }) {
                let reference = linked.reference
                items.append(InfoPanePullRequestItem(
                    id: reference.id,
                    role: role,
                    number: reference.number,
                    summary: summary,
                    url: URL(string: reference.url),
                    reference: reference,
                    forge: reference.forge,
                    placeholderTitle: "\(reference.owner)/\(reference.repo)",
                    headBranch: linked.pullRequest?.headBranch
                ))
            }
        }
        return items
    }
}

extension InfoPanePullRequestItem {
    /// Nil while the branch has no pull request.
    init?(branch: InfoPaneFacts.PullRequestFacts, id: String) {
        guard let summary = branch.summary else { return nil }
        self.init(
            id: id,
            role: .branch,
            number: summary.number,
            summary: summary,
            url: branch.url,
            reference: nil,
            forge: branch.forge,
            placeholderTitle: (branch.forge ?? summary.forge).requestNumberLabel(summary.number),
            headBranch: branch.headBranch
        )
    }

    /// A stack branch's pull request; nil for a branch with none.
    init?(stackRow row: InfoPaneFacts.StackFacts.Row, stack: InfoPaneFacts.StackFacts) {
        guard let pullRequest = row.pullRequest else { return nil }
        self.init(
            id: "branch:\(row.name)",
            role: .branch,
            number: pullRequest.number,
            summary: PullRequestSummary(pullRequest, ignoredChecks: stack.ignoredChecks),
            url: row.url,
            reference: nil,
            forge: stack.forge,
            placeholderTitle: stack.forge.requestNumberLabel(pullRequest.number),
            headBranch: row.name
        )
    }
}

/// The section's rows split into Stack, Pinned, Edited (the branch's own),
/// and Mentioned, each its own labeled subsection. A branch in a stack shows
/// its own pull request as the stack's current row, so Stack replaces Edited.
struct InfoPanePullRequestGroups: Equatable {
    let stack: InfoPaneFacts.StackFacts?
    /// The branch's own, whose checks follow its row wherever it is drawn.
    let branch: InfoPanePullRequestItem?
    let pinned: [InfoPanePullRequestItem]
    let edited: [InfoPanePullRequestItem]
    /// Leaves out any the stack already shows.
    let mentioned: [InfoPanePullRequestItem]

    init(_ items: [InfoPanePullRequestItem], stack: InfoPaneFacts.StackFacts? = nil) {
        self.stack = stack
        let stackURLs = stack?.pullRequestURLs ?? []
        func inStack(_ item: InfoPanePullRequestItem) -> Bool {
            guard let reference = item.reference else { return false }
            return stackURLs.contains { reference.matches(url: $0) }
        }
        branch = items.first { $0.role == .branch }
        pinned = items.filter { $0.role == .pinned }
        edited = stack == nil ? items.filter { $0.role == .branch } : []
        mentioned = items.filter { $0.role == .mentioned && !inStack($0) }
        pinnedOutsideStackCount = pinned.count { !inStack($0) }
    }

    private let pinnedOutsideStackCount: Int

    /// A lone row has no header to hold a subsection label, for either
    /// pinned or edited. A lone mentioned pull request still forms its own
    /// labeled group, the precedent this keeps, and so does a stack.
    var isGrouped: Bool {
        let total = pinned.count + edited.count + mentioned.count
        return stack != nil || total > 1 || (total == 1 && mentioned.count == 1)
    }

    /// What the tab owns or the user added: each pull request in the stack,
    /// or the branch's own, plus pinned ones. Mentioned ones never count.
    /// Nil rather than zero, so an empty count draws nothing.
    var headerCount: Int? {
        let owned = stack.map { $0.pullRequestURLs.count + pinnedOutsideStackCount } ?? edited.count + pinned.count
        return owned > 0 ? owned : nil
    }

    var isEmpty: Bool { stack == nil && pinned.isEmpty && edited.isEmpty && mentioned.isEmpty }
}

/// Open, then draft, then unknown, then closed, then merged.
enum PullRequestStatusOrder {
    static func rank(_ summary: PullRequestSummary?) -> Int {
        guard let summary else { return 2 }
        switch summary.state {
        case .open: return summary.isDraft ? 1 : 0
        case .closed: return 3
        case .merged: return 4
        }
    }

    static func sorted<Element>(_ elements: [Element], summary: (Element) -> PullRequestSummary?) -> [Element] {
        elements.enumerated()
            .map { (offset: $0.offset, element: $0.element, rank: rank(summary($0.element))) }
            .sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.offset < $1.offset }
            .map(\.element)
    }
}

private extension InfoPanePullRequestItem.Role {
    init(_ role: LinkedPullRequestRole) {
        switch role {
        case .pinned: self = .pinned
        case .mentioned: self = .mentioned
        }
    }
}

/// The branch's stack or its own pull request, then pull requests pinned to
/// the task, then ones the conversation names.
struct PullRequestsSection: View, ThemedView {
    @Environment(\.theme) var theme

    let items: [InfoPanePullRequestItem]
    var branchForge: ForgeKind? = nil
    var stack: InfoPaneFacts.StackFacts? = nil
    /// False while PR status is off, which shows a stack but no pins.
    var canPin = true
    let tabID: UUID
    let actions: InfoPanePullRequestActions
    @Binding var showsPinned: Bool
    @Binding var showsEdited: Bool
    @Binding var showsMentioned: Bool

    @Environment(\.infoPaneIsOpen) private var isPaneOpen
    @State private var settings = AppSettings.shared
    @State private var showsPinPopover = false
    @State private var isHoveringAdd = false
    /// The item whose check list popover is showing.
    @State private var checksPopoverItemID: String?

    private var sectionForge: ForgeKind? {
        Self.sectionForge(itemForges: items.compactMap(\.forge), branchForge: branchForge, stackForge: stack?.forge)
    }

    /// Nil, for the neutral title, when the rows span more than one forge.
    static func sectionForge(itemForges: [ForgeKind], branchForge: ForgeKind?, stackForge: ForgeKind?) -> ForgeKind? {
        let forges = Set(itemForges + [stackForge].compactMap(\.self))
        return forges.isEmpty ? branchForge : forges.count == 1 ? forges.first : nil
    }

    private var sectionTitle: String {
        switch sectionForge {
        case .github: "Pull requests"
        case .gitlab: "Merge requests"
        default: "Pull/Merge requests"
        }
    }

    private var linkedReferences: [PullRequestReference] { items.compactMap(\.reference) }

    private var groups: InfoPanePullRequestGroups { InfoPanePullRequestGroups(items, stack: stack) }

    var body: some View {
        InfoPaneGroup(
            isGrouped: groups.isGrouped,
            expand: { settings.infoPaneLinkedPullRequestsExpanded = true }
        ) {
            if let only = items.first {
                row(only, isLone: true)
            } else {
                header(groups, isExpanded: false) { showsPinPopover = true }
            }
        } grouped: {
            grouped
        }
        .popover(isPresented: $showsPinPopover, arrowEdge: .bottom) {
            PinPullRequestPopover(actions: actions, isPresented: $showsPinPopover)
        }
        .preference(key: InfoPaneHoldsOpenKey.self, value: showsPinPopover || checksPopoverItemID != nil)
        .onChange(of: isPaneOpen) { _, isOpen in
            if !isOpen {
                showsPinPopover = false
                checksPopoverItemID = nil
            }
        }
        .task(id: linkedReferences) {
            LinkedPullRequestStore.shared.refresh(linkedReferences)
        }
    }

    private var grouped: some View {
        let isExpanded = settings.infoPaneLinkedPullRequestsExpanded
        let groups = self.groups
        return InfoPaneBracketedSection(isExpanded: isExpanded) {
            header(groups, isExpanded: isExpanded) {
                withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneLinkedPullRequestsExpanded.toggle() }
            }
        } rows: {
            if isExpanded {
                if let stack = groups.stack {
                    PullRequestStackGroup(
                        stack: stack,
                        branchItem: groups.branch,
                        checksPopoverItemID: $checksPopoverItemID
                    )
                }
                if !groups.pinned.isEmpty {
                    collapsibleGroup(
                        title: "Pinned",
                        groups.pinned,
                        isExpanded: $showsPinned,
                        accessibilityID: AccessibilityID.infoPaneLinkedPullRequestsPinnedToggle
                    )
                }
                if !groups.edited.isEmpty {
                    collapsibleGroup(
                        title: "Edited",
                        groups.edited,
                        isExpanded: $showsEdited,
                        accessibilityID: AccessibilityID.infoPaneLinkedPullRequestsEditedToggle
                    )
                }
                if !groups.mentioned.isEmpty {
                    collapsibleGroup(
                        title: "Mentioned",
                        groups.mentioned,
                        isExpanded: $showsMentioned,
                        accessibilityID: AccessibilityID.infoPaneLinkedPullRequestsMentionedToggle
                    )
                }
            }
        }
    }

    /// A labeled subsection anyone can collapse — Pinned, Edited, and
    /// Mentioned all share this.
    private func collapsibleGroup(
        title: String,
        _ items: [InfoPanePullRequestItem],
        isExpanded: Binding<Bool>,
        accessibilityID: String
    ) -> some View {
        InfoPaneBracketedSection(isExpanded: isExpanded.wrappedValue, level: .nested) {
            InfoPaneSubgroupHeader(
                title: title,
                count: items.count,
                isExpanded: isExpanded.wrappedValue,
                accessibilityID: accessibilityID
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { isExpanded.wrappedValue.toggle() }
            }
        } rows: {
            if isExpanded.wrappedValue {
                ForEach(items) { row($0) }
            }
        }
    }

    private func row(_ item: InfoPanePullRequestItem, isLone: Bool = false) -> some View {
        PullRequestItemRows(
            item: item,
            isLone: isLone,
            actions: actions,
            pinAnother: isLone ? { showsPinPopover = true } : nil,
            checksPopoverItemID: $checksPopoverItemID
        )
    }

    private func header(_ groups: InfoPanePullRequestGroups, isExpanded: Bool, action: @escaping () -> Void) -> some View {
        let restackCount = groups.stack?.needsRestackCount ?? 0
        return InfoPaneSectionHeader(
            title: sectionTitle,
            icon: sectionForge.flatMap(\.markImageName).map(InfoPaneSectionIcon.brand) ?? .symbol("arrow.triangle.pull"),
            isExpanded: isExpanded,
            accessibilityID: AccessibilityID.infoPaneLinkedPullRequestsToggle,
            accessibilityValue: groups.isEmpty ? "empty" : nil,
            suppressesWash: isHoveringAdd,
            reservesTrailingControl: canPin,
            action: action
        ) {
            if groups.isGrouped {
                InfoPaneHeaderCount(count: groups.headerCount, accessibilityID: AccessibilityID.infoPaneLinkedPullRequestsCount)
            }
            if !isExpanded, restackCount > 0 {
                Image(systemName: StackGraphLayout.restackSymbol)
                    .emphasis(.subtle)
                    .help(StackGraphLayout.restackHelp(count: restackCount))
            }
        }
        .overlay(alignment: .trailing) {
            if canPin { addButton }
        }
    }

    private var addButton: some View {
        Button { showsPinPopover = true } label: {
            InfoPaneHeaderPlus(isHovering: isHoveringAdd)
        }
        .buttonStyle(.plain)
        .foregroundStyle(colors.selection)
        .plumeHover { isHoveringAdd = $0 }
        .help("Pin a pull or merge request")
        .plumeID(AccessibilityID.infoPaneLinkedPullRequestAddButton)
        .padding(-OverlaidControlWash.inset)
    }

}

/// A pull request's row and, while it is open, its checks.
struct PullRequestItemRows: View {
    let item: InfoPanePullRequestItem
    var isLone = false
    /// No issue above it, so the forge's mark leads.
    var leadsWithForge = false
    var indent: CGFloat = 0
    /// Collapsed chips show under these rows.
    var aboveChips = false
    let actions: InfoPanePullRequestActions
    var pinAnother: (() -> Void)?
    /// The item whose check list popover is showing.
    @Binding var checksPopoverItemID: String?

    var body: some View {
        PullRequestRow(item: item, leadsWithForge: isLone || leadsWithForge, indent: indent, actions: actions, pinAnother: pinAnother)
        if let summary = item.summary, summary.state == .open, !summary.checkContexts.isEmpty {
            PullRequestChecksRow(
                item: item,
                summary: summary,
                indent: indent,
                aboveChips: aboveChips,
                showsPopover: Binding(
                    get: { checksPopoverItemID == item.id },
                    set: { shows in
                        if shows {
                            checksPopoverItemID = item.id
                        } else if checksPopoverItemID == item.id {
                            checksPopoverItemID = nil
                        }
                    }
                )
            )
        }
    }
}

/// The open and copy actions every pull request row's menu offers.
enum PullRequestMenuEntries {
    nonisolated static func forgeName(_ forge: ForgeKind?) -> String {
        forge == .gitlab ? "GitLab" : "GitHub"
    }

    /// Plume's review opens GitHub pull requests only. A row with no
    /// reference, such as the branch's own, is parsed from its URL.
    static func plumeReference(url: URL?, reference: PullRequestReference?, forge: ForgeKind?) -> PullRequestReference? {
        guard forge != .gitlab else { return nil }
        if let reference { return reference.forge == .github ? reference : nil }
        return url.flatMap { PullRequestReference(parsing: $0.absoluteString) }
    }

    /// The branch's own pull request keeps a pinned one's menu, with Unpin
    /// greyed out since the branch, not a pin, puts it here.
    static func row(
        _ item: InfoPanePullRequestItem,
        actions: InfoPanePullRequestActions,
        directory: URL?,
        openSettings: OpenSettingsAction
    ) -> [RowMenu.Entry] {
        let reference = item.reference
        var entries: [RowMenu.Entry] = []
        if item.role == .mentioned, let reference {
            entries.append(.action("Pin to Conversation", AccessibilityID.infoPaneLinkedPullRequestPinButton, isEnabled: true) {
                actions.pin(reference)
            })
            entries.append(.divider)
        }
        entries += opening(
            url: item.url,
            reference: reference,
            forge: item.forge,
            directory: directory,
            openSettings: openSettings
        )
        if item.role != .mentioned {
            entries.append(.divider)
            entries.append(.action("Unpin from Conversation", AccessibilityID.infoPaneLinkedPullRequestUnpinButton, isEnabled: reference != nil) {
                if let reference { actions.unpin(reference) }
            })
        }
        return entries
    }

    static func opening(
        url: URL?,
        reference: PullRequestReference?,
        forge: ForgeKind?,
        directory: URL?,
        openSettings: OpenSettingsAction
    ) -> [RowMenu.Entry] {
        let plumeReference = plumeReference(url: url, reference: reference, forge: forge)
        let showsPlume = plumeReference != nil && AppSettings.shared.labsReviewEnabled
        var entries: [RowMenu.Entry] = []
        if let plumeReference, showsPlume {
            entries.append(.action("Open in Plume", AccessibilityID.infoPaneLinkedPullRequestOpenInPlumeButton, isEnabled: PullRequestOpening.shared.isAvailable) {
                PullRequestOpening.shared.open(plumeReference)
            })
        }
        entries.append(.action("Open on \(forgeName(forge))", AccessibilityID.infoPaneLinkedPullRequestOpenButton, isEnabled: url != nil) {
            if let url { ChatLinkOpener.open(.web(url), directory: directory, allowsPlume: false) }
        })
        entries.append(.action("Copy URL", AccessibilityID.infoPaneLinkedPullRequestCopyButton, isEnabled: url != nil) {
            guard let url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        })
        if showsPlume {
            entries.append(.action("Always Open PRs In…", AccessibilityID.infoPaneLinkedPullRequestAlwaysOpenInButton, isEnabled: true) {
                UserDefaults.standard.set(SettingsPane.projects.rawValue, forKey: SettingsPane.selectionKey)
                openSettings()
            })
        }
        return entries
    }
}

/// A pull request's lines under its title: its status, then its branch on
/// a line of its own when known.
struct PullRequestDetailLines: View {
    let lines: [String]
    /// Follows the status, for a row with no checks row of its own.
    var statusGlyph: PullRequestGlyph?

    var body: some View {
        ForEach(Array(lines.enumerated()), id: \.offset) { offset, line in
            HStack(spacing: Spacing.xxs) {
                Text(line)
                    .lineLimit(1)
                    // A branch name's ends tell branches apart.
                    .truncationMode(offset == 0 ? .tail : .middle)
                    .emphasis(.subtle)
                if offset == 0, let statusGlyph {
                    PullRequestGlyphImage(glyph: statusGlyph)
                        .imageScale(.small)
                }
            }
        }
    }

    /// A stack branch's checks, which only the current branch gives a row.
    static func checksGlyph(for row: InfoPaneFacts.StackFacts.Row, ignoredChecks: Set<String>) -> PullRequestGlyph? {
        guard !row.isCurrent, let pullRequest = row.pullRequest, pullRequest.state == .open else { return nil }
        return PullRequestChipContent.checkGlyph(PullRequestSummary(pullRequest, ignoredChecks: ignoredChecks).checkRollup)
    }

    static func lines(status: String, branch: String?) -> [String] {
        [status] + [branch].compactMap { $0?.isEmpty == false ? $0 : nil }
    }

    /// Nil for a branch with no pull request. A pull request with no title
    /// already shows the branch as its title.
    static func lines(for row: InfoPaneFacts.StackFacts.Row) -> [String]? {
        guard let pullRequest = row.pullRequest else { return nil }
        return lines(
            status: PullRequestRowContent.detail(PullRequestSummary(pullRequest)),
            branch: pullRequest.title == nil ? nil : row.name
        )
    }
}

/// Clicking opens the pull request. The open mark tops the trailing edge
/// and the actions menu sits under it. A mentioned one opens its menu
/// instead, so the menu takes the open mark's place, and it reads dimmer
/// than the rest.
private struct PullRequestRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.chatLinkDirectory) private var linkDirectory
    @Environment(\.openSettings) private var openSettings

    let item: InfoPanePullRequestItem
    /// A row with no issue or header above it, which names its forge in
    /// the icon column and moves its status beside the title.
    let leadsWithForge: Bool
    let indent: CGFloat
    let actions: InfoPanePullRequestActions
    /// Set on a lone row, which has no header to carry the pin button.
    var pinAnother: (() -> Void)?

    @Environment(\.infoPaneRowsMovedAt) private var rowsMovedAt
    @State private var isHoveringMenu = false
    @State private var titleHeight: CGFloat?

    private var label: String { item.numberLabel }

    private var menuIsPrimary: Bool { item.role == .mentioned }

    var body: some View {
        Button(action: activate) {
            HStack(alignment: .top, spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon {
                    if leadsWithForge { forgeMark } else { leadingGlyph }
                }
                VStack(alignment: .leading, spacing: Spacing.xxxs) {
                    HStack(spacing: Spacing.xxs) {
                        if leadsWithForge { leadingGlyph }
                        FadeWipeText(item.title) {
                            Text($0)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .emphasis(titleEmphasis)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { titleHeight = $0 }
                    PullRequestDetailLines(lines: PullRequestDetailLines.lines(
                        status: item.summary.map(PullRequestRowContent.detail) ?? label,
                        branch: item.headBranch
                    ))
                }
                Spacer(minLength: Spacing.xxs)
                LinkOpenIcon()
                    .frame(width: InfoPaneLayout.iconColumnWidth)
                    .opacity(opensPullRequest ? 1 : 0)
            }
            .padding(.leading, indent)
        }
        .buttonStyle(InfoPaneRowButtonStyle(suppressesWash: isHoveringMenu))
        .contextMenu { menuItems }
        .help(help)
        .plumeID(
            item.role == .branch
                ? AccessibilityID.infoPanePullRequestRow
                : AccessibilityID.infoPaneLinkedPullRequestRow,
            label: label,
            value: "\(item.role.rawValue) \(item.url?.absoluteString ?? "")",
            invoke: activate
        )
        .overlay(alignment: menuIsPrimary ? .topTrailing : .bottomTrailing) { actionsMenu }
    }

    private var opensPullRequest: Bool { !menuIsPrimary && item.url != nil }

    private func activate() {
        guard RowsMovedGuard.allowsActivation(rowsMovedAt: rowsMovedAt) else { return }
        if menuIsPrimary {
            RowMenu.popUp(menuEntries)
        } else {
            open()
        }
    }

    @ViewBuilder
    private var leadingGlyph: some View {
        if let summary = item.summary {
            PullRequestGlyphImage(glyph: PullRequestRowContent.leadingWithoutChecks(summary))
        } else {
            Image(systemName: "arrow.triangle.pull")
                .emphasis(.subtle)
        }
    }

    @ViewBuilder
    private var forgeMark: some View {
        if let forge = item.forge, forge.markImageName != nil {
            ForgeMarkCell(forge: forge)
                .emphasis(titleEmphasis)
        } else {
            Image(systemName: "arrow.triangle.pull")
                .emphasis(titleEmphasis)
        }
    }

    private var titleEmphasis: Emphasis { item.role == .mentioned ? .secondary : .primary }

    private var help: String {
        PullRequestRowContent.tooltip(item.summary, number: item.number, forgeName: PullRequestMenuEntries.forgeName(item.forge))
    }

    private func open() {
        if let url = item.url { ChatLinkOpener.open(.web(url), directory: linkDirectory) }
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
        .foregroundStyle(AnyShapeStyle.role(colors.selection, when: menuIsPrimary, otherwise: .subtle))
        .plumeHover { isHoveringMenu = $0 }
        .padding(-OverlaidControlWash.inset)
        .padding(menuIsPrimary ? .top : .bottom, InfoPaneLayout.rowVerticalPadding)
        .help("\((item.forge ?? .github).requestNoun.capitalized) Actions")
        .plumeID(AccessibilityID.infoPaneLinkedPullRequestRowMenu, label: label)
        .background { RowMenuItemRegistrations(entries: menuEntries, label: label) }
    }

    private var menuItems: some View { RowMenuItems(entries: menuEntries) }

    private var menuEntries: [RowMenu.Entry] {
        var entries = PullRequestMenuEntries.row(item, actions: actions, directory: linkDirectory, openSettings: openSettings)
        if let pinAnother {
            entries.append(.divider)
            entries.append(.action("Pin Another Request…", AccessibilityID.infoPaneLinkedPullRequestPinAnotherButton, isEnabled: true) {
                // After the menu closes, so the popover has an anchor to present from.
                Task { @MainActor in pinAnother() }
            })
        }
        return entries
    }
}

/// A pull request's checks under its row, folded to the rollup. Clicking
/// lists them one per line in a popover.
struct PullRequestChecksRow: View, ThemedView {
    @Environment(\.theme) var theme

    let item: InfoPanePullRequestItem
    let summary: PullRequestSummary
    var indent: CGFloat = 0
    var aboveChips = false
    @Binding var showsPopover: Bool

    private var label: String { item.numberLabel }

    var body: some View {
        let entries = CheckListContent.entries(summary.checkContexts, ignored: summary.ignoredChecks)
        Button { showsPopover.toggle() } label: {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon {
                    if let rollup = PullRequestChipContent.checkGlyph(summary.checkRollup) {
                        PullRequestGlyphImage(glyph: rollup)
                    } else {
                        Image(systemName: "checklist").hidden()
                    }
                }
                Text(CheckListContent.summary(entries))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .emphasis(.subtle)
                Spacer(minLength: Spacing.xxs)
                Image(systemName: "info.circle")
                    .foregroundStyle(colors.selection)
                    .frame(width: InfoPaneLayout.iconColumnWidth)
            }
            .emphasis(.secondary)
            .padding(.leading, indent + InfoPaneLayout.checksIndent(aboveChips: aboveChips))
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .help("Show every check")
        .plumeID(
            AccessibilityID.infoPanePullRequestChecksToggle,
            label: label,
            value: showsPopover ? "open" : "closed",
            invoke: { showsPopover.toggle() }
        )
        .popover(isPresented: $showsPopover, arrowEdge: .bottom) {
            PullRequestChecksPopover(title: "Checks on \(label)", entries: entries)
        }
    }
}

private struct PullRequestChecksPopover: View, ThemedView {
    @Environment(\.theme) var theme

    let title: String
    let entries: [CheckListEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                Text(title)
                    .emphasis(.primary)
                Text(CheckListContent.summary(entries))
                    .emphasis(.subtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                        checkLine(entry)
                    }
                }
                // Room inside the scroll view's clip for each row's hover wash.
                .padding(.horizontal, SubagentRow.Columns.washInset)
            }
            .padding(.horizontal, -SubagentRow.Columns.washInset)
            .environment(\.infoPaneRowWash, .rounded)
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.s)
        .frame(width: 320, alignment: .leading)
    }

    /// Clicking opens the check's own page, when the forge gave one.
    private func checkLine(_ entry: CheckListEntry) -> some View {
        let glyph = CheckListContent.glyph(for: entry)
        let value = entry.isIgnored ? "\(glyph.label) ignored" : glyph.label
        let content = HStack(spacing: Spacing.xs) {
            PullRequestGlyphImage(glyph: glyph)
            Text(entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .emphasis(entry.isIgnored ? .subtle : .primary)
            if entry.isIgnored {
                Image(systemName: "eye.slash")
                    .emphasis(.subtle)
                    .help("Ignored while pending, in Settings ▸ Projects")
            }
            Spacer(minLength: 0)
            if entry.url != nil { LinkOpenIcon() }
        }
        return Group {
            if let url = entry.url {
                let open = { ChatLinkOpener.open(.web(url)) }
                Button(action: open) { content }
                    .buttonStyle(InfoPaneRowButtonStyle())
                    .help(url.absoluteString)
                    .plumeID(AccessibilityID.infoPanePullRequestCheck, label: entry.name, value: value, invoke: open)
            } else {
                content
                    .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
                    .plumeID(AccessibilityID.infoPanePullRequestCheck, label: entry.name, value: value)
                    .disabled(true)
            }
        }
    }
}

private struct PinPullRequestPopover: View, ThemedView {
    @Environment(\.theme) var theme

    let actions: InfoPanePullRequestActions
    @Binding var isPresented: Bool

    @State private var text = ""
    @State private var showsError = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                TextField("Pull or merge request URL", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit(pin)
                    .frame(width: 260)
                    .plumeID(AccessibilityID.infoPaneLinkedPullRequestPinField, value: text, setValue: { text = $0 })
                Button("Pin", action: pin)
                    .tint(colors.selection)
                    .plumeID(AccessibilityID.infoPaneLinkedPullRequestPinSubmit, invoke: pin)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if showsError {
                Text("Enter a request URL, owner/repo#123, or group/project!123.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.s)
        .onAppear { fieldFocused = true }
        .onChange(of: text) { showsError = false }
    }

    private func pin() {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if actions.pinInput(text) {
            text = ""
            showsError = false
            isPresented = false
        } else {
            showsError = true
        }
    }
}
