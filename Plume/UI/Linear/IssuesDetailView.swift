import SwiftUI

struct IssuesDetailView: View {
    @Bindable var state: IssuesState
    let detail: LinearBrowserDetail
    let startSession: (LinearIssue) -> Void

    @Environment(\.openURL) private var openURL
    @FocusState private var editingComment: Bool
    private var row: LinearBrowserIssue { detail.row }
    private var issue: LinearIssue { row.issue }

    var body: some View {
        VStack(spacing: 0) {
            actions.padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(issue.title)
                        .font(.title.bold())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    properties
                    if let description = detail.description, !description.isEmpty {
                        Divider()
                        MarkdownView(description)
                            .plumeID("issues-description", value: description)
                    }
                    if !detail.links.isEmpty { links }
                    Divider()
                    comments
                }
                .frame(maxWidth: 800, alignment: .leading)
                .padding(22)
                .frame(maxWidth: .infinity)
            }
            .environment(\.openURL, OpenURLAction { [isFixture = state.isFixture] url in
                guard !isFixture, Self.webURL(url.absoluteString) != nil else { return .discarded }
                return .systemAction
            })
            Divider()
            if let error = state.saveError {
                Text(error).foregroundStyle(.red).padding(.top, 8)
                    .plumeID("issues-error", label: "Save", value: error)
            }
            composer.padding(14)
        }
        .plumeID("issues-detail", label: issue.identifier, value: issue.title)
    }

    private var actions: some View {
        HStack {
            Text(issue.identifier).font(.headline).foregroundStyle(.secondary)
            Spacer()
            Button("Open in Linear", systemImage: "arrow.up.forward.square", action: openIssue)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Open in Linear")
                .plumeID("issues-open-in-linear", value: issue.url, invoke: openIssue)
                .disabled(state.isFixture || Self.webURL(issue.url) == nil)
            Button("Start Session", systemImage: "plus", action: start)
                .buttonStyle(.borderedProminent)
                .plumeID("issues-start-session-button", label: issue.identifier, invoke: start)
        }
    }

    private func start() { startSession(issue) }

    private nonisolated static func webURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil else { return nil }
        return url
    }

    private func openIssue() {
        if let url = Self.webURL(issue.url) { openURL(url) }
    }

    private var metadata: [(String, String)] {
        let fields: [(String, String?)] = [
            ("Team", issue.teamKey), ("Project", row.project), ("Cycle", row.cycle),
            ("Estimate", row.estimate?.formatted()), ("Due date", issue.dueDate),
            ("Labels", detail.labels.isEmpty ? nil : detail.labels.joined(separator: ", ")),
            ("Updated", row.updatedAt.formatted(date: .abbreviated, time: .shortened))
        ]
        return fields.compactMap { name, value in value.map { (name, $0) } }
    }

    private static let priorities = ["No priority", "Urgent", "High", "Medium", "Low"]

    private var properties: some View {
        let priorities = Self.priorities
        let users = [IssuesMenu.Item(id: "", title: "Unassigned")] + detail.users.map {
            IssuesMenu.Item(id: $0.id, title: $0.name)
        }
        let fields = metadata
        return Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            GridRow {
                Text("Status").foregroundStyle(.secondary)
                HStack {
                    LinearIssueGlyph(issue, changeKey: row.id)
                    IssuesMenu(
                        id: "issues-status", title: "Status", value: issue.stateName,
                        items: detail.states.map { .init(id: $0.id, title: $0.name) },
                        select: { state.update(.state($0)) }
                    )
                }
            }
            GridRow {
                Text("Priority").foregroundStyle(.secondary)
                IssuesMenu(
                    id: "issues-priority", title: "Priority",
                    value: priorities.indices.contains(row.priority) ? priorities[row.priority] : "Unknown",
                    items: priorities.indices.map { .init(id: String($0), title: priorities[$0]) },
                    select: { if let priority = Int($0) { state.update(.priority(priority)) } }
                )
            }
            GridRow {
                Text("Assignee").foregroundStyle(.secondary)
                IssuesMenu(
                    id: "issues-assignee", title: "Assignee", value: issue.assigneeName ?? "Unassigned",
                    items: users, select: { state.update(.assignee($0.isEmpty ? nil : $0)) }
                )
            }
            ForEach(fields.indices, id: \.self) { index in
                GridRow {
                    Text(fields[index].0).foregroundStyle(.secondary)
                    Text(fields[index].1).textSelection(.enabled)
                }
            }
        }
        .plumeID("issues-properties", value: fields.map { "\($0.0) \($0.1)" }.joined(separator: " · "))
        .disabled(state.saving || state.loading)
    }

    private var links: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Links").font(.headline)
            ForEach(detail.links.indices, id: \.self) { index in
                let link = detail.links[index]
                let url = Self.webURL(link.url)
                let open: () -> Void = { if let url { openURL(url) } }
                Button(link.title, systemImage: "link", action: open)
                    .buttonStyle(.link)
                    .help(link.url)
                    .plumeID("issues-link", label: link.title, value: link.url, invoke: open)
                    .disabled(state.isFixture || url == nil)
            }
        }
    }

    private var comments: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Comments (\(detail.comments.count))").font(.headline)
            ForEach(detail.comments) { comment in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(comment.author).fontWeight(.medium)
                        Text(comment.createdAt, format: .dateTime.month().day().year().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    MarkdownView(comment.body)
                }
                .plumeID("issues-comment", label: comment.author, value: comment.body)
            }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom) {
            TextField("Add a comment…", text: $state.draft, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.roundedBorder)
                .focused($editingComment)
                .plumeID(
                    "issues-comment-field", value: state.draft,
                    invoke: { editingComment = true }, setValue: { state.draft = $0 }
                )
            Button("Post", action: state.post)
                .plumeID("issues-post-comment", invoke: state.post)
                .disabled(state.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .disabled(state.saving || state.loading)
    }
}
