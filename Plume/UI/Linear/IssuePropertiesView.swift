import SwiftUI

struct IssuePropertiesView: View, ThemedView {
    enum Placement {
        case header, stacked, sidebar
    }

    @Environment(\.theme) var theme
    let detail: LinearBrowserDetail
    let resolveIssue: (LinearBrowserIssue) -> LinearIssue
    let saving: Bool
    let placement: Placement
    let update: (LinearBrowserChange) -> Void
    let openIssue: (LinearBrowserIssue) -> Void

    private typealias Choice = IssuePropertyMenu.Choice
    private var row: LinearBrowserIssue { detail.row }
    private var issue: LinearIssue { row.issue }

    var body: some View {
        switch placement {
        case .header: statusAndAssignee
        case .stacked, .sidebar: properties
        }
    }

    private var statusAndAssignee: some View {
        FlowLayout(spacing: Spacing.base, lineSpacing: Spacing.xs) {
            statusMenu
            assigneeMenu
        }
        .disabled(saving)
    }

    private var properties: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                section("Properties")
                menus.disabled(saving)
                IssueDueDateButton(value: issue.dueDate) { update(.dueDate($0)) }
                    .disabled(saving)
                property("Team", issue.teamKey, "person.2")
                TimelineView(.everyMinute) { _ in
                    property("Updated", row.updatedAt.formatted(.relative(presentation: .named)), "clock")
                        .help(row.updatedAt.formatted())
                }
            }
            labels.disabled(saving)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                section("Project")
                IssuePropertyMenu(
                    id: "issues-project", title: "Project",
                    current: project(row.projectOption),
                    choices: [project(nil)] + detail.projects.map { project($0) },
                    select: { update(.project($0.isEmpty ? nil : $0)) }
                )
                .disabled(saving)
            }
            if !detail.related.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    section("Related")
                    ForEach(detail.related) { other in
                        let chevron = Text(Image(systemName: "chevron.right"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Button { openIssue(other) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                                LinearIssueGlyph(resolveIssue(other), changeKey: other.id).frame(width: 16)
                                Text("\(Text(verbatim: other.issue.title))\u{00A0}\(chevron)")
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(other.issue.title)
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

    private func property(_ title: String, _ value: String, _ symbol: String) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: symbol).frame(width: 16)
            Text(value).lineLimit(2)
        }
        .frame(minHeight: 24)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .help("\(title) · \(value)")
    }

    private var propertySummary: String {
        let fields: [(String, String?)] = [
            ("Team", issue.teamKey), ("Project", row.project), ("Cycle", row.cycle),
            ("Estimate", detail.estimateName), ("Due date", issue.dueDate),
            ("Labels", detail.selectedLabels.isEmpty ? nil : detail.selectedLabels.map(\.name).joined(separator: ", ")),
            ("Updated", row.updatedAt.formatted(date: .abbreviated, time: .shortened))
        ]
        return fields.compactMap { name, value in value.map { "\(name) \($0)" } }.joined(separator: " · ")
    }

    private func tint(_ hex: String?) -> Color {
        LinearIssueGlyph.rgb(for: hex, strategy: AppSettings.shared.linearStateColors, in: colors)
            .map(Color.init) ?? .secondary
    }

    private var statusMenu: some View {
        IssuePropertyMenu(
            id: "issues-status", title: "Status", current: status(row.snapshot.state),
            choices: detail.states.map(status), select: { update(.state($0)) }
        )
    }

    private var assigneeMenu: some View {
        IssuePropertyMenu(
            id: "issues-assignee", title: "Assignee", current: person(row.snapshot.assignee),
            choices: [person(nil)] + detail.users.map { person($0) },
            select: { update(.assignee($0.isEmpty ? nil : $0)) }
        )
    }

    @ViewBuilder private var menus: some View {
        if placement == .sidebar { statusMenu }
        IssuePropertyMenu(
            id: "issues-priority", title: "Priority", current: priority(row.priority),
            choices: LinearPriority.names.indices.map(priority),
            select: { if let value = Int($0) { update(.priority(value)) } }
        )
        if placement == .sidebar { assigneeMenu }
        if !detail.estimates.isEmpty || row.estimate != nil {
            IssuePropertyMenu(
                id: "issues-estimate", title: "Estimate",
                current: estimate(row.estimate, detail.estimateName),
                choices: [estimate(nil, nil)] + detail.estimates.map { estimate($0.value, $0.name) },
                select: { update(.estimate(Double($0))) }
            )
            .disabled(detail.estimates.isEmpty)
        }
        if !detail.cycles.isEmpty || row.cycleID != nil {
            IssuePropertyMenu(
                id: "issues-cycle", title: "Cycle", current: cycle(row.cycleOption),
                choices: [cycle(nil)] + detail.cycles.map { cycle($0) },
                select: { update(.cycle($0.isEmpty ? nil : $0)) }
            )
        }
    }

    private var labels: some View {
        let selected = Set(row.labelIDs)
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            section("Labels")
            if !detail.selectedLabels.isEmpty {
                FlowLayout {
                    ForEach(detail.selectedLabels, id: \.id) { label in
                        Button { update(.removeLabel(label.id)) } label: {
                            HStack(spacing: Spacing.xxs) {
                                Circle().fill(tint(label.color)).frame(width: 8, height: 8)
                                Text(label.name).lineLimit(1)
                                Image(systemName: "xmark").font(.caption2).foregroundStyle(.secondary)
                            }
                            .font(.callout)
                            .padding(.horizontal, Spacing.xs).padding(.vertical, Spacing.xxxs)
                            .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .help("Remove \(label.name)")
                        .accessibilityLabel("Remove \(label.name)")
                        .plumeID("issues-label", label: label.name, value: label.id, invoke: { update(.removeLabel(label.id)) })
                    }
                }
            }
            IssuePropertyMenu(
                id: "issues-labels", title: "Labels",
                current: Choice(id: "", title: selected.isEmpty ? "Add label" : "Edit labels", icon: .symbol("tag")),
                choices: detail.availableLabels.map { label in
                    let name = label.group.map { "\($0) · \(label.name)" } ?? label.name
                    return Choice(id: label.id, title: name, icon: .symbol("circle.fill", tint(label.color)))
                },
                select: { update(selected.contains($0) ? .removeLabel($0) : .addLabel($0)) },
                checked: selected
            )
        }
    }

    private func project(_ option: LinearBrowserOption?) -> Choice {
        Choice(
            id: option?.id ?? "", title: option?.name ?? "No project",
            icon: .symbol(Self.projectSymbol(option?.icon), tint(option?.color))
        )
    }

    private func cycle(_ option: LinearBrowserOption?) -> Choice {
        Choice(id: option?.id ?? "", title: option?.name ?? "No cycle", icon: .symbol("play.circle"))
    }

    private func estimate(_ value: Double?, _ name: String?) -> Choice {
        Choice(
            id: value.map { String($0) } ?? "", title: name ?? value?.formatted() ?? "No estimate",
            icon: .symbol(value == nil ? "triangle" : "triangle.lefthalf.filled")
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
