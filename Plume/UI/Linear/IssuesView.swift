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
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        header(account)
                        if let error = state.listError {
                            Text(error).emphasis(.secondary).padding(.vertical, 8)
                                .plumeID("issues-error", label: "List", value: error)
                        }
                        if rows.isEmpty, state.listError == nil {
                            Text(state.loading ? "Loading issues…" : emptyMessage)
                                .emphasis(.secondary)
                                .padding(.vertical, 8)
                        }
                        ForEach(rows) { row in
                            issueRow(row, account: account)
                                .focused($focusedID, equals: row.id)
                        }
                    }
                    .environment(\.infoPaneRowWash, InfoPaneRowWash(
                        inset: ReviewQueueRow.horizontalPadding, cornerRadius: SidebarMetrics.selectionCornerRadius
                    ))
                    .padding(.horizontal, ReviewQueueRow.horizontalPadding)
                    .frame(maxWidth: dimensions.contentWidth, alignment: .leading)
                    .padding(.horizontal, dimensions.horizontalEdgePadding)
                    .padding(.vertical, 40)
                    .frame(maxWidth: .infinity)
                }
                .onMoveCommand { direction in
                    guard direction == .up || direction == .down, !rows.isEmpty else { return }
                    let current = rows.firstIndex { $0.id == (focusedID ?? selectedIssue?.issueID) }
                    let next = current.map { $0 + (direction == .down ? 1 : -1) } ?? 0
                    guard rows.indices.contains(next) else { return }
                    proxy.scrollTo(rows[next].id)
                    focusedID = rows[next].id
                }
            }
        } else {
            ProgressView("Loading issues…")
        }
    }

    private var emptyMessage: String {
        state.filter == .currentCycle ? "No issues in the current cycle." : "No issues assigned to you."
    }

    private func connect() {
        UserDefaults.standard.set(SettingsPane.integrations.rawValue, forKey: SettingsPane.selectionKey)
        openSettings()
    }

    private func header(_ account: LinearAccount) -> some View {
        VStack(alignment: .leading, spacing: 8) {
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
        .padding(.bottom, 8)
    }

    private var sortControls: some View {
        let direction = state.descending ? "Descending" : "Ascending"
        let reverse = { state.descending.toggle() }
        return HStack(spacing: 4) {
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
        HStack(spacing: 4) {
            ForEach(LinearBrowserFilter.allCases, id: \.self) { filter in
                let selected = filter == state.filter
                Button { state.choose(filter) } label: {
                    Text(filter.title)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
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
        .padding(3)
        .background(.primary.opacity(0.04), in: Capsule())
    }

    private func issueRow(_ row: LinearBrowserIssue, account: LinearAccount) -> some View {
        let issue = state.issue(for: row, in: account)
        let selected = selectedIssue?.orgID == account.id && selectedIssue?.issueID == row.id
        let open = { openIssue(account, row) }
        return Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon {
                    LinearIssueGlyph(issue, changeKey: row.id)
                        .help(issue.stateName)
                }
                .font(typography.caption.font)
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.title)
                        .font(typography.body.font)
                        .lineLimit(1)
                    Text("\(issue.identifier) · \(issue.assigneeName ?? "Unassigned")")
                        .font(typography.caption.font)
                        .emphasis(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward")
                    .foregroundStyle(colors.selection)
                    .font(typography.caption.font)
                    .frame(width: InfoPaneLayout.iconColumnWidth)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InfoPaneRowButtonStyle(isSelected: selected))
        .help(issue.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .plumeID(
            "issues-row", label: issue.identifier,
            value: [issue.title, issue.stateName, issue.assigneeName, selected ? "selected" : nil]
                .compactMap { $0 }.joined(separator: " · "),
            invoke: open
        )
    }
}

struct IssueTabView: View {
    let state: IssuesState
    let target: IssueTabTarget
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
                            state: session, detail: detail, resolveIssue: { state.issue(for: $0, in: account) },
                            startSession: startSession,
                            openIssue: { openIssue(account, $0) }
                        )
                    } else if session?.detailError == nil {
                        ProgressView("Loading issue…")
                    }
                }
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
