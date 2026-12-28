import SwiftUI

extension LinearBrowserFilter {
    var title: String {
        switch self {
        case .currentCycle: "Current Cycle"
        case .assignedToMe: "Assigned to Me"
        }
    }
}

struct IssuesView: View {
    let state: IssuesState
    let selectedIssue: IssueTabTarget?
    let openIssue: (LinearAccount, LinearBrowserIssue) -> Void

    var body: some View {
        IssueTabContent {
            IssuesList(state: state, selectedIssue: selectedIssue, openIssue: openIssue)
        }
        .onChange(of: state.accounts, initial: true) { _, accounts in state.configure(accounts) }
        .plumeID("issues-view", value: state.listValue)
    }
}

private struct IssueTabContent<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .plumeTheme(bodySize: CGFloat(AppSettings.shared.chatFontSize))
            .environment(\.chatFontSize, CGFloat(AppSettings.shared.chatFontSize))
            .foregroundStyle(ThemeChrome.foreground(for: colorScheme) ?? .primary)
            .background(ThemeChrome.background(for: colorScheme) ?? Color.clear)
    }
}

private struct IssueLoadReveal: ViewModifier {
    let loading: Bool
    let label: String
    @State private var showIndicator = false

    func body(content: Content) -> some View {
        let fade = SwitchEasing.fade.animation(duration: SwitchTransitionStyle.duration(SwitchTransitionStyle.tabDuration))
        ZStack {
            if !loading {
                content.transition(.opacity)
            } else if showIndicator {
                SwitchLoadingIndicator()
                    .fixedSize()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(label))
                    .plumeID("issues-loading", label: label)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(loading ? nil : fade, value: loading)
        .task(id: loading) {
            showIndicator = false
            guard loading else { return }
            do {
                try await Task.sleep(for: .seconds(SwitchReveal.indicatorDelay * SwitchTransitionStyle.slowFactor))
                try Task.checkCancellation()
                withAnimation(fade) { showIndicator = true }
            } catch {}
        }
    }
}

private struct IssuesList: View, ThemedView {
    let state: IssuesState
    let selectedIssue: IssueTabTarget?
    let openIssue: (LinearAccount, LinearBrowserIssue) -> Void
    @Environment(\.theme) var theme
    @Environment(\.openSettings) private var openSettings
    @FocusState private var focusedID: String?

    var body: some View {
        if state.accounts.isEmpty {
            ContentUnavailableView {
                Label("Connect Linear", systemImage: "link")
            } description: {
                Text("Add a Linear account in Settings to see your issues.")
            } actions: {
                Button("Open Integrations Settings", action: connect)
                    .plumeID("issues-connect", invoke: connect)
            }
        } else if let account = state.account, state.accounts.contains(account) {
            let rows = state.rows
            VStack(spacing: 0) {
                listColumn(header(account))
                    .plumeID("issues-list-controls")
                    .padding(.top, Spacing.xxl)
                ScrollViewReader { proxy in
                    ScrollView {
                        listColumn(
                            LazyVStack(alignment: .leading, spacing: 0) {
                                if let error = state.listError, state.loadMoreError == nil {
                                    listError(error)
                                }
                                if rows.isEmpty, state.listError == nil {
                                    Text(emptyMessage)
                                        .emphasis(.secondary)
                                        .padding(.vertical, Spacing.xs)
                                }
                                ForEach(rows) { row in
                                    if state.sort == .updated {
                                        TimelineView(.everyMinute) { _ in
                                            issueRow(row, account: account)
                                        }
                                    } else {
                                        issueRow(row, account: account)
                                    }
                                }
                                if state.hasMore {
                                    if let error = state.loadMoreError { listError(error) }
                                    Button(state.loading ? "Loading…" : "Load More", action: state.loadMore)
                                        .buttonStyle(.borderless)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, Spacing.xs)
                                        .plumeID("issues-load-more", invoke: state.loadMore)
                                        .disabled(state.loading)
                                }
                            }
                            .environment(\.infoPaneRowWash, InfoPaneRowWash(
                                inset: ReviewQueueRow.horizontalPadding, verticalInset: ReviewQueueRow.verticalPadding,
                                cornerRadius: SidebarMetrics.selectionCornerRadius
                            ))
                        )
                        .padding(.bottom, Spacing.xxl)
                    }
                    .modifier(IssueLoadReveal(loading: state.loadingFirstPage, label: "Loading issues"))
                    .onMoveCommand { direction in
                        guard direction == .up || direction == .down, !rows.isEmpty else { return }
                        let current = rows.firstIndex { $0.id == (focusedID ?? selectedIssue?.issueID) }
                        let next = current.map { $0 + (direction == .down ? 1 : -1) } ?? 0
                        guard rows.indices.contains(next) else { return }
                        proxy.scrollTo(rows[next].id)
                        focusedID = rows[next].id
                    }
                }
            }
        } else {
            Color.clear
        }
    }

    private func listError(_ error: String) -> some View {
        Text(error).emphasis(.secondary).padding(.vertical, Spacing.xs)
            .plumeID("issues-error", label: "List", value: error)
    }

    private var emptyMessage: String {
        state.filter == .currentCycle ? "No issues in the current cycle." : "No issues assigned to you."
    }

    private func listColumn<Content: View>(_ content: Content) -> some View {
        content
            .padding(.horizontal, ReviewQueueRow.horizontalPadding)
            .frame(maxWidth: dimensions.contentWidth, alignment: .leading)
            .padding(.horizontal, dimensions.horizontalEdgePadding)
            .frame(maxWidth: .infinity)
    }

    private func connect() {
        UserDefaults.standard.set(SettingsPane.integrations.rawValue, forKey: SettingsPane.selectionKey)
        openSettings()
    }

    private func header(_ account: LinearAccount) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack {
                Text("Issues").font(typography.bodyLarge.font)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if state.accounts.count > 1 {
                    IssuesMenu(
                        id: "issues-account", title: "Workspace", selectedID: account.id,
                        items: state.accounts.map { .init(id: $0.id, title: $0.orgName) },
                        select: { id in
                            if let account = state.accounts.first(where: { $0.id == id }) { state.choose(account) }
                        }
                    )
                } else {
                    Text(account.orgName).lineLimit(1).emphasis(.secondary)
                }
                Button("Refresh", systemImage: "arrow.clockwise", action: state.reload)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Refresh Issues")
                    .plumeID("issues-refresh", invoke: state.reload)
                    .disabled(state.loading)
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    filters.fixedSize()
                    Spacer()
                    sortControls.fixedSize()
                }
                VStack(alignment: .leading) {
                    filters
                    sortControls
                }
            }
        }
        .font(typography.body.font)
        .padding(.bottom, Spacing.xs)
    }

    private var sortControls: some View {
        let direction = state.descending ? "Descending" : "Ascending"
        let reverse = { state.descending.toggle() }
        return HStack(spacing: Spacing.xxs) {
            IssuesMenu(
                id: "issues-sort", title: "Sort by", selectedID: state.sort.rawValue,
                items: IssueSort.allCases.map { .init(id: $0.rawValue, title: $0.rawValue) },
                select: { if let sort = IssueSort(rawValue: $0) { state.sort = sort } }
            )
            Button(direction, systemImage: state.descending ? "arrow.down" : "arrow.up", action: reverse)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Reverse Sort Order")
                .plumeID("issues-sort-direction", value: direction, invoke: reverse)
        }
    }

    private var filters: some View {
        HStack(spacing: Spacing.xxs) {
            ForEach(LinearBrowserFilter.allCases, id: \.self) { filter in
                let selected = filter == state.filter
                Button { state.choose(filter) } label: {
                    Text(filter.title)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .padding(.horizontal, Spacing.xs)
                        .padding(.vertical, Spacing.xxs)
                        .background(.primary.opacity(selected ? 0.1 : 0), in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .plumeID(
                    "issues-filter", label: filter.title,
                    value: selected ? "selected" : nil, invoke: { state.choose(filter) }
                )
            }
        }
        .padding(Spacing.xxs)
        .background(.primary.opacity(0.04), in: Capsule())
    }

    private func issueRow(_ row: LinearBrowserIssue, account: LinearAccount) -> some View {
        let issue = state.issue(for: row, in: account)
        let selected = selectedIssue?.orgID == account.id && selectedIssue?.issueID == row.id
        let priorityTitle = state.sort == .priority ? LinearPriority.title(row.priority) : nil
        let updatedText = state.sort == .updated
            ? row.updatedAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
            : nil
        let sortMetadata = priorityTitle.map { "Priority \($0)" } ?? updatedText.map { "Updated \($0)" }
        let open = { openIssue(account, row) }
        return Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon {
                    LinearIssueGlyph(issue, changeKey: row.id)
                        .help(issue.stateName)
                }
                .font(typography.caption.font)
                VStack(alignment: .leading, spacing: Spacing.xxxs) {
                    Text(issue.title)
                        .font(typography.body.font)
                        .lineLimit(1)
                    Text("\(issue.identifier) · \(issue.assigneeName ?? "Unassigned")")
                        .font(typography.caption.font)
                        .emphasis(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Spacing.xxs)
                if priorityTitle != nil {
                    IssuePropertyMenu.Icon.priority(row.priority).label
                        .font(typography.caption.font)
                        .frame(width: InfoPaneLayout.iconColumnWidth, height: InfoPaneLayout.iconColumnWidth)
                        .accessibilityHidden(true)
                }
                if let updatedText {
                    Text(updatedText)
                        .font(typography.caption.font)
                        .emphasis(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.forward")
                    .foregroundStyle(colors.selection)
                    .font(typography.caption.font)
                    .frame(width: InfoPaneLayout.iconColumnWidth)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InfoPaneRowButtonStyle(isSelected: selected))
        .focused($focusedID, equals: row.id)
        .help(issue.title)
        .accessibilityValue(Text(sortMetadata ?? ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .plumeID(
            "issues-row", label: issue.identifier,
            value: [issue.title, issue.stateName, issue.assigneeName, sortMetadata, selected ? "selected" : nil]
                .compactMap { $0 }.joined(separator: " · "),
            invoke: open
        )
    }
}

struct IssueTabView: View {
    let state: IssuesState
    let target: IssueTabTarget
    /// Picks the project whose setting says where a linked issue opens.
    let directory: String?
    let startSession: (LinearIssue) -> Void
    let openIssue: (LinearAccount, LinearBrowserIssue) -> Void

    var body: some View {
        IssueTabContent {
            if let account = state.accounts.first(where: { $0.id == target.orgID }) {
                let session = state.session(for: account, issueID: target.issueID)
                VStack(spacing: 0) {
                    if let session, let error = session.detailError {
                        Text(error).foregroundStyle(.secondary).padding()
                            .plumeID("issues-error", label: "Detail", value: error)
                        Button("Retry", action: session.reload)
                            .plumeID("issues-retry-detail", invoke: session.reload)
                    }
                    if let session, let detail = session.detail {
                        IssuesDetailView(
                            state: session, detail: detail, directory: directory,
                            resolveIssue: { state.issue(for: $0, in: account) },
                            startSession: startSession,
                            openIssue: { openIssue(account, $0) }
                        )
                    }
                }
                .modifier(IssueLoadReveal(
                    loading: session?.detail == nil && session?.detailError == nil, label: "Loading issue"
                ))
                .onChange(of: account, initial: true) { _, account in
                    state.open(account, issueID: target.issueID)
                }
                .id(target)
            } else {
                ContentUnavailableView(
                    "Workspace Unavailable", systemImage: "link",
                    description: Text("Connect this issue’s Linear workspace in Settings.")
                )
            }
        }
    }
}

struct IssuesMenu: View {
    struct Item: Hashable {
        let id: String
        let title: String
    }

    let id: String
    let title: String
    let selectedID: String
    let items: [Item]
    let select: (String) -> Void

    var body: some View {
        let value = items.first { $0.id == selectedID }?.title ?? title
        Menu {
            Picker(title, selection: Binding(get: { selectedID }, set: select)) {
                ForEach(items, id: \.id) { item in
                    Text(item.title).tag(item.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(value).lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .plumeID(id, label: title, value: value)
        .plumeMenuItems(id + "-item", items, label: { $0.title }, invoke: { select($0.id) })
        .disabled(items.isEmpty)
    }
}
