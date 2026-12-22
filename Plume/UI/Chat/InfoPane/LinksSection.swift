import SwiftUI

/// Linear issues with their pull requests under them, then pull requests no
/// issue claims, the branch's stack, and what the conversation only mentions.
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

    @Environment(\.infoPaneIsOpen) private var isPaneOpen
    @State private var settings = AppSettings.shared
    @State private var showsAll = false
    @State private var showsPinPopover = false
    @State private var isHoveringAdd = false
    /// The item whose check list popover is showing.
    @State private var checksPopoverItemID: String?

    private static let nestedIndent = InfoPaneLayout.iconColumnWidth + InfoPaneLayout.columnSpacing

    private var isExpanded: Bool { settings.infoPaneLinksExpanded && !work.isEmpty }

    var body: some View {
        let rows = work.rows(showsAll: showsAll)
        InfoPaneBracketedSection(isExpanded: isExpanded, isDisclosable: !work.isEmpty) {
            header
        } rows: {
            if isExpanded {
                // One flat list, so a pull request that gains or loses its
                // issue slides between places rather than fading out and in.
                ForEach(rows) { row($0) }
                if let stack = work.stack {
                    PullRequestStackGroup(
                        stack: stack,
                        branchItem: work.branchItem,
                        checksPopoverItemID: $checksPopoverItemID
                    )
                }
                if work.mentionedCount > 0 { mentioned }
            }
        }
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
        case .issue(let linked, let isLingering):
            IssueRow(
                issue: linked.issue,
                showsBubble: isLingering,
                actions: linearActions,
                requestForge: linked.forge,
                otherRequests: linked.otherRequests
            )
        case .pullRequest(let item, let isNested):
            VStack(alignment: .leading, spacing: 0) {
                PullRequestItemRows(
                    item: item,
                    indent: isNested ? Self.nestedIndent : 0,
                    actions: pullRequestActions,
                    checksPopoverItemID: $checksPopoverItemID
                )
            }
        case .capToggle(let cap):
            capToggle(cap)
        }
    }

    private var header: some View {
        let restackCount = work.stack?.needsRestackCount ?? 0
        let hoveringAdd = isHoveringAdd && !work.isEmpty
        return InfoPaneSectionHeader(
            title: "Links",
            icon: .symbol("link"),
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
            InfoPaneHeaderCount(count: work.headerCount, accessibilityID: AccessibilityID.infoPaneLinksCount)
            if !isExpanded, restackCount > 0 {
                Image(systemName: StackGraphLayout.restackSymbol)
                    .emphasis(.subtle)
                    .help(StackGraphLayout.restackHelp(count: restackCount))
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
                ForEach(work.mentionedRows) { row($0) }
            }
        }
    }
}

/// The forge's mark behind an issue's status glyph, like the far circle of a
/// Venn diagram, with a gap cut around the near one. It marks an issue that
/// has a pull request.
struct ForgeMarkBehind: ViewModifier {
    let forge: ForgeKind?

    private static let offset = CGSize(width: 6, height: -6)
    /// As large as fits before the title at that offset.
    private static let markSize: CGFloat = 13
    private static let gap: CGFloat = 1

    func body(content: Content) -> some View {
        content.background {
            ZStack {
                if let markImageName = forge?.markImageName {
                    Color.clear
                        .overlay {
                            Image(markImageName)
                                .renderingMode(.template)
                                .resizable()
                                .scaledToFit()
                                .frame(width: Self.markSize, height: Self.markSize)
                                .offset(Self.offset)
                        }
                        .overlay {
                            Circle()
                                .fill(.black)
                                .padding(-Self.gap)
                                .blendMode(.destinationOut)
                        }
                        .compositingGroup()
                        .emphasis(.secondary)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .animation(InfoPaneLayout.sectionAnimation, value: forge)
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
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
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
        .padding(12)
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
