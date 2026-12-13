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
    let startSession: (LinearIssue) -> Void

    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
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
                GeometryReader { geometry in
                    let compact = geometry.size.width < 660
                    HStack(spacing: 0) {
                        if !compact || !state.showDetail {
                            master.frame(width: compact ? nil : min(380, max(280, geometry.size.width * 0.34)))
                        }
                        if !compact { Divider() }
                        if !compact || state.showDetail {
                            detail(compact: compact)
                        }
                    }
                }
            } else {
                ProgressView()
            }
        }
        .onChange(of: state.accounts, initial: true) { _, accounts in state.configure(accounts) }
        .plumeID("issues-view", value: state.accounts.isEmpty ? "no accounts" : state.listValue)
        .plumeTheme(bodySize: CGFloat(AppSettings.shared.chatFontSize))
        .environment(\.chatFontSize, CGFloat(AppSettings.shared.chatFontSize))
        .foregroundStyle(ThemeChrome.foreground(for: colorScheme) ?? .primary)
        .background(ThemeChrome.background(for: colorScheme) ?? Color.clear)
    }

    private func connect() {
        UserDefaults.standard.set(SettingsPane.integrations.rawValue, forKey: SettingsPane.selectionKey)
        openSettings()
    }

    private var master: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                HStack {
                    Text("Issues").font(.title2.bold())
                    Spacer()
                    if let account = state.account {
                        if state.accounts.count > 1 {
                            IssuesMenu(
                                id: "issues-account", title: "Workspace", value: account.orgName,
                                items: state.accounts.map { .init(id: $0.id, title: $0.orgName) },
                                select: { id in
                                    if let account = state.accounts.first(where: { $0.id == id }) { state.choose(account) }
                                }
                            )
                        } else {
                            Text(account.orgName).lineLimit(1).foregroundStyle(.secondary)
                        }
                    }
                    Button("Refresh", systemImage: "arrow.clockwise", action: state.reload)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Refresh Issues")
                        .plumeID("issues-refresh", invoke: state.reload)
                        .disabled(state.loading)
                }
                filters
            }
            .padding(14)
            Divider()
            if let error = state.listError {
                Text(error).foregroundStyle(.secondary).padding()
                    .plumeID("issues-error", label: "List", value: error)
            }
            if state.rows.isEmpty {
                Spacer()
                if state.loading {
                    ProgressView("Loading issues…")
                } else if state.listError == nil {
                    Text(state.filter == .currentCycle ? "No issues in the current cycle." : "No issues assigned to you.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else {
                issueList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(state.saving)
    }

    private var filters: some View {
        HStack(spacing: 4) {
            ForEach(LinearBrowserFilter.allCases, id: \.self) { filter in
                let selected = filter == state.filter
                Button { state.choose(filter) } label: {
                    Text(filter.title)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .frame(maxWidth: .infinity)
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

    private var issueList: some View {
        let selection = Binding<String?>(get: { state.selectedID }, set: { if let id = $0 { state.select(id) } })
        return List(selection: selection) {
            ForEach(state.rows) { row in
                let issue = row.issue
                HStack(alignment: .top, spacing: 9) {
                    LinearIssueGlyph(issue, changeKey: row.id)
                        .help(issue.stateName)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(issue.identifier).monospacedDigit()
                            Spacer()
                            Text(issue.assigneeName ?? "Unassigned").lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Text(issue.title).lineLimit(2)
                    }
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
                .onTapGesture { state.select(row.id) }
                .tag(row.id)
                .plumeID(
                    "issues-row", label: issue.identifier,
                    value: [issue.title, issue.stateName, issue.assigneeName, state.selectedID == row.id ? "selected" : nil]
                        .compactMap { $0 }.joined(separator: " · "),
                    invoke: { state.select(row.id) }
                )
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }

    private func detail(compact: Bool) -> some View {
        VStack(spacing: 0) {
            if compact {
                Button("Issues", systemImage: "chevron.backward") { state.showDetail = false }
                    .buttonStyle(.borderless)
                    .plumeID("issues-back", invoke: { state.showDetail = false })
                    .padding(.horizontal).padding(.top, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let detail = state.detail {
                IssuesDetailView(state: state, detail: detail, startSession: startSession)
                    .id(detail.row.id)
            } else if let error = state.detailError {
                Spacer()
                Text(error).foregroundStyle(.secondary).padding()
                    .plumeID("issues-error", label: "Detail", value: error)
                Button("Retry", action: state.retryDetail)
                    .plumeID("issues-retry-detail", invoke: state.retryDetail)
                Spacer()
            } else if state.selectedID != nil {
                ProgressView("Loading issue…").frame(maxHeight: .infinity)
            } else {
                Text("Select an issue").foregroundStyle(.secondary).frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct IssuesMenu: View {
    struct Item: Hashable {
        let id: String
        let title: String
    }

    let id: String
    let title: String
    let value: String
    let items: [Item]
    let select: (String) -> Void

    var body: some View {
        let entries = items.map { item in
            RowMenu.Entry.action(item.title, id + "-item", isEnabled: true) { select(item.id) }
        }
        Menu { RowMenuItems(entries: entries) } label: {
            Text(value).lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .plumeID(id, label: title, value: value, invoke: { RowMenu.popUp(entries) })
        .plumeMenuItems(id + "-item", items, label: { $0.title }, invoke: { select($0.id) })
        .disabled(items.isEmpty)
    }
}
