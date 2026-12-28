import Foundation
import SwiftUI

/// The branch's stack under its Linear issues, then other issues with their
/// pull requests, pull requests no issue claims, and what the conversation
/// only mentions. An issue's pull requests are chips until it is expanded,
/// and so are a flipped pull request's issues. Beside a stack, the rest sits
/// in its own Other subsection.
struct LinksSection: View, ThemedView {
    @Environment(\.theme) var theme

    let work: InfoPaneLinkedWork
    /// Every pinned or mentioned pull request, whose status the section keeps
    /// fresh.
    let references: [PullRequestReference]
    /// False while PR status is off, which shows a stack but no pins.
    let canPinPullRequests: Bool
    let linearActions: InfoPaneLinearActions
    let pullRequestActions: InfoPanePullRequestActions
    @Binding var showsMentioned: Bool
    /// Issues showing their pull requests as full rows.
    @Binding var expandedIssues: Set<String>

    static let title = "Work"
    static let onlyStackTitle = "Stack"

    @Environment(\.chatLinkDirectory) private var linkDirectory
    @Environment(\.openSettings) private var openSettings
    @Environment(\.infoPaneIsOpen) private var isPaneOpen
    @State private var settings = AppSettings.shared
    @State private var showsAll = false
    @State private var showsPinPopover = false
    @State private var isHoveringAdd = false
    /// The item whose check list popover is showing.
    @State private var checksPopoverItemID: String?
    @State private var lineHover = CollapseLineHover()
    @State private var rowsMovedAt: Date?

    private var isExpanded: Bool { settings.infoPaneLinksExpanded && !work.isEmpty }

    var body: some View {
        let rows = work.rows(showsAll: showsAll, expanded: expandedIssues)
        InfoPaneBracketedSection(isExpanded: isExpanded, isDisclosable: !work.isEmpty) {
            header
        } rows: {
            if isExpanded {
                if let stack = work.stack {
                    PullRequestStackGroup(
                        stack: stack,
                        branchItem: work.branchItem,
                        issues: stackIssues,
                        showsHeader: !work.isOnlyStack,
                        checksPopoverItemID: $checksPopoverItemID
                    )
                }
                if work.showsOtherGroup {
                    other(rows)
                } else {
                    // One flat list, so a pull request that gains or loses its
                    // issue slides between places rather than fading out and in.
                    ForEach(rows) { row($0) }
                }
                if work.mentionedCount > 0 { mentioned }
            }
        }
        .environment(\.collapseLineHover, lineHover)
        .environment(\.infoPaneRowsMovedAt, rowsMovedAt)
        .coordinateSpace(CollapseLineHighlight.space)
        .preference(key: InfoPaneHoldsOpenKey.self, value: showsPinPopover || checksPopoverItemID != nil)
        .onChange(of: isPaneOpen) { _, isOpen in
            if !isOpen {
                showsPinPopover = false
                checksPopoverItemID = nil
            }
        }
        .task(id: references) {
            LinkedPullRequestStore.shared.refresh(references)
        }
    }

    /// A group, so a row that changes places moves as one piece.
    private func row(_ row: InfoPaneLinkedWork.Row) -> some View {
        rowContent(row).geometryGroup()
    }

    @ViewBuilder
    private func rowContent(_ row: InfoPaneLinkedWork.Row) -> some View {
        switch row {
        case .issue(let linked, let isLingering, let isExpanded):
            IssueRow(
                issue: linked.issue,
                showsBubble: isLingering,
                actions: linearActions,
                requestForge: linked.forge,
                otherRequests: linked.otherRequests,
                lineBelowKey: isExpanded ? linked.id : nil
            )
        case .chips(let linked):
            LinkedRequestChips(chips: linked.pullRequests.map(chip)) { toggleIssue(linked.id) }
        case .pullRequest(let item, let issueID, let isLast):
            requestRows(item, indent: issueID == nil ? 0 : InfoPaneLayout.nestedIndent, leadsWithForge: issueID == nil)
                .environment(\.infoPaneSuppressesRowWash, issueID.map(lineHover.suppressesWash(for:)) ?? false)
                .overlay(alignment: .leading) {
                    if let issueID {
                        IssueIndentLine(key: issueID) { toggleIssue(issueID) }
                    }
                }
                .padding(.bottom, isLast ? InfoPaneLayout.expandedIssueSpacing : 0)
        case .flipped(let request, let isExpanded):
            requestRows(request.item, indent: 0, leadsWithForge: true, aboveChips: !isExpanded)
                .environment(\.infoPaneSuppressesRowWash, isExpanded && lineHover.suppressesWash(for: request.expansionKey))
                .overlay(alignment: .topLeading) {
                    if isExpanded {
                        ChildrenLine(
                            key: request.expansionKey,
                            label: request.item.numberLabel,
                            collapse: { toggleIssue(request.expansionKey) }
                        ) { RequestForgeMark(forge: request.item.forge) }
                            .padding(.top, InfoPaneLayout.rowVerticalPadding)
                    }
                }
        case .issueChips(let request):
            LinkedIssueChips(
                issues: request.issues,
                requestLabel: request.item.numberLabel,
                showsBubble: request.isLingering,
                actions: linearActions
            ) { toggleIssue(request.expansionKey) }
        case .flippedIssue(let linked, let request, let isLast):
            IssueRow(
                issue: linked.issue,
                showsBubble: request.isLingering,
                actions: linearActions,
                otherRequests: linked.otherRequests,
                indent: InfoPaneLayout.nestedIndent
            )
            .environment(\.infoPaneSuppressesRowWash, lineHover.suppressesWash(for: request.expansionKey))
            .overlay(alignment: .leading) {
                IssueIndentLine(key: request.expansionKey, label: request.item.numberLabel) { toggleIssue(request.expansionKey) }
            }
            .padding(.bottom, isLast ? InfoPaneLayout.expandedIssueSpacing : 0)
        case .capToggle(let cap):
            capToggle(cap)
        }
    }

    private func requestRows(
        _ item: InfoPanePullRequestItem, indent: CGFloat, leadsWithForge: Bool = false, aboveChips: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            PullRequestItemRows(
                item: item,
                leadsWithForge: leadsWithForge,
                indent: indent,
                aboveChips: aboveChips,
                actions: pullRequestActions,
                checksPopoverItemID: $checksPopoverItemID
            )
        }
    }

    private func chip(_ item: InfoPanePullRequestItem) -> LinkedRequestChip.Model {
        LinkedRequestChip.Model(item, menuEntries: PullRequestMenuEntries.row(
            item, actions: pullRequestActions, directory: linkDirectory, openSettings: openSettings
        ))
    }

    /// `key` is an issue's identifier or a flipped pull request's
    /// expansion key.
    private func toggleIssue(_ key: String) {
        guard RowsMovedGuard.allowsActivation(rowsMovedAt: rowsMovedAt) else { return }
        rowsMovedAt = Date()
        lineHover.collapse(key, animation: InfoPaneLayout.sectionAnimation) {
            expandedIssues.formSymmetricDifference([key])
        }
    }

    private var stackIssues: StackIssues {
        StackIssues(
            issues: work.stackIssues,
            issueIDs: work.stackIssueIDs,
            flipped: work.stackFlipped,
            pins: work.stackPins,
            unpin: pullRequestActions.unpin,
            expanded: expandedIssues,
            linearActions: linearActions,
            chip: chip,
            requestRows: { AnyView(requestRows($0, indent: $1)) },
            toggle: toggleIssue
        )
    }

    private var header: some View {
        let restackCount = work.stack?.needsRestackCount ?? 0
        let hoveringAdd = isHoveringAdd && !work.isEmpty
        return InfoPaneSectionHeader(
            title: work.isOnlyStack ? Self.onlyStackTitle : Self.title,
            icon: work.isOnlyStack ? .symbol(StackGraphLayout.symbol) : .linearAndForge(work.forge),
            isExpanded: isExpanded,
            accessibilityID: AccessibilityID.infoPaneLinksToggle,
            accessibilityValue: work.isEmpty ? "empty" : nil,
            suppressesWash: hoveringAdd,
            reservesTrailingControl: true
        ) {
            if work.isEmpty {
                showsPinPopover = true
            } else {
                withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneLinksExpanded.toggle() }
            }
        } accessory: {
            InfoPaneHeaderCount(count: work.isOnlyStack ? work.stack?.count : work.headerCount, accessibilityID: AccessibilityID.infoPaneLinksCount)
            if !isExpanded, restackCount > 0 {
                Image(systemName: StackGraphLayout.restackSymbol)
                    .emphasis(.subtle)
                    .help(StackGraphLayout.restackHelp(count: restackCount))
            }
            if work.isOnlyStack, let stack = work.stack, stack.pullRequestsFailed {
                StackLookupFailedMark(forge: stack.forge)
                    .emphasis(.subtle)
            }
        }
        .overlay(alignment: .trailing) {
            Button { showsPinPopover = true } label: {
                InfoPaneHeaderPlus(isHovering: hoveringAdd)
            }
            .buttonStyle(.plain)
            .foregroundStyle(colors.selection)
            .plumeHover { isHoveringAdd = $0 }
            .help(canPinPullRequests ? "Pin a Linear issue, or a pull or merge request" : "Pin a Linear issue to this conversation")
            .plumeID(AccessibilityID.infoPaneLinksAddButton)
            .padding(-OverlaidControlWash.inset)
            .popover(isPresented: $showsPinPopover, arrowEdge: .bottom) {
                PinLinkPopover(acceptsPullRequests: canPinPullRequests, pin: pin, isPresented: $showsPinPopover)
            }
        }
    }

    private func pin(_ input: String) -> Bool {
        // Requests first, since a request URL can hold text that reads as an
        // issue identifier.
        guard (canPinPullRequests && pullRequestActions.pinInput(input)) || linearActions.link(input) else { return false }
        withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneLinksExpanded = true }
        return true
    }

    private func capToggle(_ cap: LinearIssueCap.Layout) -> some View {
        let toggle = { withAnimation(InfoPaneLayout.sectionAnimation) { showsAll.toggle() } }
        return Button(action: toggle) {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon { if let symbol = cap.toggleSymbol { Image(systemName: symbol) } }
                Text(cap.toggleTitle ?? "")
                Spacer(minLength: 0)
            }
            .emphasis(.subtle)
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .plumeID(AccessibilityID.infoPaneLinksCapToggle, value: showsAll ? "expanded" : "collapsed", invoke: toggle)
    }

    private func other(_ rows: [InfoPaneLinkedWork.Row]) -> some View {
        let isExpanded = settings.infoPaneOtherWorkExpanded
        return InfoPaneBracketedSection(isExpanded: isExpanded, level: .nested) {
            InfoPaneSubgroupHeader(
                title: "Other",
                count: work.otherCount,
                isExpanded: isExpanded,
                accessibilityID: AccessibilityID.infoPaneLinksOtherToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneOtherWorkExpanded.toggle() }
            }
        } rows: {
            if isExpanded {
                ForEach(rows) { row($0) }
            }
        }
    }

    private var mentioned: some View {
        InfoPaneBracketedSection(isExpanded: showsMentioned, level: .nested) {
            InfoPaneSubgroupHeader(
                title: "Mentioned",
                count: work.mentionedCount,
                isExpanded: showsMentioned,
                accessibilityID: AccessibilityID.infoPaneLinksMentionedToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { showsMentioned.toggle() }
            }
        } rows: {
            if showsMentioned {
                ForEach(work.mentionedRows(expanded: expandedIssues)) { row($0) }
            }
        }
    }
}

/// The size of a flipped pull request's mark, so the line below it starts
/// where the mark ends.
private struct RequestForgeMark: View {
    let forge: ForgeKind?

    var body: some View {
        if let forge, forge.markImageName != nil {
            ForgeMarkCell(forge: forge)
        } else {
            Image(systemName: "arrow.triangle.pull")
        }
    }
}

private struct PinLinkPopover: View, ThemedView {
    @Environment(\.theme) var theme

    let acceptsPullRequests: Bool
    /// False when the text names nothing the section can pin.
    let pin: (String) -> Bool
    @Binding var isPresented: Bool

    @State private var text = ""
    @State private var showsError = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                TextField(acceptsPullRequests ? "PLUME-123, issue or request URL" : "PLUME-123 or issue URL", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit(submit)
                    .frame(width: 240)
                    .plumeID(AccessibilityID.infoPaneLinksField, value: text, setValue: { text = $0 })
                Button("Pin", action: submit)
                    .tint(colors.selection)
                    .plumeID(AccessibilityID.infoPaneLinksSubmit, invoke: submit)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if showsError {
                Text(acceptsPullRequests
                    ? "Enter a Linear issue, a request URL, owner/repo#123, or group/project!123."
                    : "Not a Linear issue identifier")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Spacing.s)
        .frame(width: 320, alignment: .leading)
        .onAppear { fieldFocused = true }
        .onChange(of: text) { showsError = false }
    }

    private func submit() {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if pin(text) {
            isPresented = false
        } else {
            showsError = true
        }
    }
}
