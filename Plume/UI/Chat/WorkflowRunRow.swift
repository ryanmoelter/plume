import SwiftUI

/// A `Workflow` call: the run's header, and under it the agents it spawned,
/// grouped by phase. Each agent opens its transcript the way a subagent's
/// row does.
///
/// The list starts open while the run works and closed once it has finished,
/// judged when the row mounts. A toggle outlives the row's host, so a run the
/// user opened stays open when it scrolls back into view.
struct WorkflowRunRow: View, ThemedView {
    @Environment(\.theme) var theme

    let run: WorkflowRun
    let opener: ChatSubagentOpener

    @State private var expanded: Bool

    private let columns = StatusRowColumns()

    init(run: WorkflowRun, opener: ChatSubagentOpener) {
        self.run = run
        self.opener = opener
        _expanded = State(
            initialValue: WorkflowRunExpansion.shared.isExpanded(tabID: opener.tabID, runID: run.id) ?? !run.isFinished
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if expanded {
                agentList
            }
        }
        // The hover wash hangs into the gutter, so the badge lines up with
        // the glyphs of the tool rows around it.
        .padding(.horizontal, -StatusRowColumns.washInset)
        .listItemPadding(vertical: false)
    }

    private var header: some View {
        StatusRow(
            title: run.title,
            caption: Text(run.description ?? ""),
            columns: columns,
            onOpen: toggle,
            detail: Text(run.countText),
            isExpanded: expanded
        ) {
            StatusBadge(status: run.status)
        }
        .help(run.description ?? run.title)
        .plumeID(
            AccessibilityID.workflowRunToggle,
            label: run.id,
            value: expanded ? "expanded" : "collapsed",
            invoke: toggle
        )
    }

    private var agentList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(run.phases) { phase in
                if let title = phase.title {
                    Text(title)
                        .font(typography.caption.font)
                        .emphasis(.subtle)
                        .lineLimit(1)
                        .padding(.leading, columns.leadingWashInset)
                        .padding(.top, 4)
                }
                ForEach(phase.agents) { agent in
                    SubagentRow(
                        subagent: agent,
                        tabID: opener.tabID,
                        controlID: AccessibilityID.workflowAgentRow
                    ) { opener.open(agent) }
                }
            }
        }
        // Under the header's title rather than its badge.
        .padding(.leading, columns.badgeWidth + columns.spacing)
    }

    private func toggle() {
        expanded.toggle()
        WorkflowRunExpansion.shared.set(expanded, tabID: opener.tabID, runID: run.id)
    }
}

/// Each run's toggle, kept in memory for as long as the app runs.
@MainActor
final class WorkflowRunExpansion {
    static let shared = WorkflowRunExpansion()

    private var expandedByKey: [String: Bool] = [:]

    func isExpanded(tabID: UUID, runID: String) -> Bool? {
        expandedByKey[key(tabID: tabID, runID: runID)]
    }

    func set(_ expanded: Bool, tabID: UUID, runID: String) {
        expandedByKey[key(tabID: tabID, runID: runID)] = expanded
    }

    private func key(tabID: UUID, runID: String) -> String {
        "\(tabID.uuidString)/\(runID)"
    }
}
