import SwiftUI

struct IssuePropertiesView: View, ThemedView {
    @Environment(\.theme) var theme
    let detail: LinearBrowserDetail
    let saving: Bool
    let update: (LinearBrowserChange) -> Void
    let openIssue: (LinearBrowserIssue) -> Void

    private typealias Choice = IssuePropertyMenu.Choice
    private var row: LinearBrowserIssue { detail.row }
    private var issue: LinearIssue { row.issue }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 7) {
                section("Properties")
                menus.disabled(saving)
                if let estimate = row.estimate {
                    property("Estimate", estimate.formatted(), "triangle.lefthalf.filled")
                }
                if let cycle = row.cycle {
                    property("Cycle", cycle, "play.circle")
                }
                if let due = issue.dueDate {
                    property("Due date", due, "calendar")
                }
                property("Team", issue.teamKey, "person.2")
                property("Updated", row.updatedAt.formatted(.relative(presentation: .named)), "clock")
                    .help(row.updatedAt.formatted())
            }
            if !detail.labels.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    section("Labels")
                    FlowLayout {
                        ForEach(detail.labels.indices, id: \.self) { index in
                            let name = detail.labels[index]
                            HStack(spacing: 6) {
                                Circle().fill(tint(detail.labelColors[name])).frame(width: 8, height: 8)
                                Text(name).lineLimit(1)
                            }
                            .font(.callout)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
                            .plumeID("issues-label", label: name)
                        }
                    }
                }
            }
            if let project = row.project {
                VStack(alignment: .leading, spacing: 8) {
                    section("Project")
                    property("Project", project, Self.projectSymbol(detail.projectIcon), color: tint(detail.projectColor))
                        .plumeID("issues-project", label: project, value: detail.projectIcon)
                }
            }
            if !detail.related.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    section("Related")
                    ForEach(detail.related) { other in
                        Button { openIssue(other) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                LinearIssueGlyph(other.issue, changeKey: other.id).frame(width: 16)
                                Text(other.issue.title)
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(3)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("\(other.issue.identifier) · \(other.issue.title)")
                        .plumeID("issues-related", label: other.issue.identifier, value: other.issue.title, invoke: { openIssue(other) })
                    }
                }
            }
        }
        .plumeID("issues-properties", value: propertySummary)
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
    }

    private func property(_ title: String, _ value: String, _ symbol: String, color: Color = .secondary) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 16)
            Text(value).lineLimit(2)
        }
        .frame(minHeight: 24)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .help("\(title) · \(value)")
    }

    private var propertySummary: String {
        let fields: [(String, String?)] = [
            ("Team", issue.teamKey), ("Project", row.project), ("Cycle", row.cycle),
            ("Estimate", row.estimate?.formatted()), ("Due date", issue.dueDate),
            ("Labels", detail.labels.isEmpty ? nil : detail.labels.joined(separator: ", ")),
            ("Updated", row.updatedAt.formatted(date: .abbreviated, time: .shortened))
        ]
        return fields.compactMap { name, value in value.map { "\(name) \($0)" } }.joined(separator: " · ")
    }

    private func tint(_ hex: String?) -> Color {
        LinearIssueGlyph.rgb(for: hex, strategy: AppSettings.shared.linearStateColors, in: colors)
            .map(Color.init) ?? .secondary
    }

    @ViewBuilder private var menus: some View {
        let users = [person(nil)] + detail.users.map { person($0) }
        IssuePropertyMenu(
            id: "issues-status", title: "Status", current: status(row.snapshot.state),
            choices: detail.states.map(status), select: { update(.state($0)) }
        )
        IssuePropertyMenu(
            id: "issues-priority", title: "Priority", current: priority(row.priority),
            choices: LinearPriority.names.indices.map(priority),
            select: { if let value = Int($0) { update(.priority(value)) } }
        )
        IssuePropertyMenu(
            id: "issues-assignee", title: "Assignee", current: person(row.snapshot.assignee),
            choices: users, select: { update(.assignee($0.isEmpty ? nil : $0)) }
        )
    }

    private func person(_ user: LinearUser?) -> Choice {
        Choice(id: user?.id ?? "", title: user?.name ?? "Unassigned", icon: .person(user?.name))
    }

    private func status(_ state: LinearWorkflowState) -> Choice {
        let positions = detail.states.filter { $0.type == .started }.compactMap(\.position)
        let progress = state.position.map { LinearStartedProgress(position: $0, among: positions) } ?? .half
        let glyph = LinearIssueGlyph.glyph(for: state.type, progress: progress)
        return Choice(id: state.id, title: state.name, icon: .workflow(glyph, tint(state.color)))
    }

    private func priority(_ value: Int) -> Choice {
        let title = LinearPriority.title(value)
        return Choice(id: String(value), title: title, icon: .priority(value))
    }

    static func projectSymbol(_ icon: String?) -> String {
        switch icon?.lowercased() {
        case "cpu", "chip", "microchip": "cpu"
        case "bolt", "zap", "lightning": "bolt"
        case "bug": "ladybug"
        case "code", "terminal": "terminal"
        case "database", "server": "server.rack"
        case "globe", "earth": "globe"
        case "heart": "heart"
        case "layers", "stack": "square.stack.3d.up"
        case "lock": "lock"
        case "mobile", "smartphone": "iphone"
        case "monitor", "desktop": "desktopcomputer"
        case "paintbrush", "brush": "paintbrush"
        case "palette": "paintpalette"
        case "plug": "powerplug"
        case "puzzle", "puzzlepiece": "puzzlepiece"
        case "settings", "gear", "cog": "gearshape"
        case "shield": "shield"
        case "sparkles": "sparkles"
        case "star": "star"
        case "target": "target"
        case "users", "people": "person.2"
        case "wrench", "tools": "wrench.and.screwdriver"
        default: "cube"
        }
    }
}
