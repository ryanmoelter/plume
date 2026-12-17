import SwiftUI

/// A task's live subagents, one status symbol each, and counts of its
/// running background tasks and monitors, for the bottom of a sidebar row.
///
/// This is the sidebar's view of what the info pane shows in the chat, so
/// it follows the same rule for which subagents count: live ones, plus the
/// finished ones still inside their linger. Both read
/// `SubagentCompletionTracker`, so a subagent folds away here and there at the
/// same moment.
///
/// It gathers across whichever agent tabs it is given: every tab of a task
/// with one agent, or a single agent's tab when the row shows each agent
/// under its own header.
///
/// Both views only read the tracker. `TranscriptStore` is what observes, so a
/// subagent's linger runs whether or not anything is mounted to show it — a
/// row here disappears on its own rather than waiting for the user to open the
/// task it belongs to.
struct TaskActivityRow: View, ThemedView {
    @Environment(\.theme) var theme

    let tabIDs: [UUID]

    private static func visibleSubagents(in tabIDs: [UUID]) -> [(tabID: UUID, subagent: SubagentTranscript)] {
        tabIDs.flatMap { tabID in
            TranscriptStore.shared.subagents(forTab: tabID)
                .filter { !SubagentCompletionTracker.shared.hasSettled($0, tabID: tabID) }
                .map { (tabID, $0) }
        }
    }

    private static func backgroundWorkCount(in tabIDs: [UUID]) -> (tasks: Int, monitors: Int) {
        let running = tabIDs.flatMap { BackgroundTaskTracker.shared.inFlight(tabID: $0) }
        let monitors = running.count { $0.kind == .monitor }
        return (running.count - monitors, monitors)
    }

    /// What the row shows, in words, for the sidebar row's combined label.
    static func accessibilityText(tabIDs: [UUID]) -> String? {
        let subagents = visibleSubagents(in: tabIDs).count
        let background = backgroundWorkCount(in: tabIDs)
        let parts = [
            subagents > 0 ? (subagents == 1 ? "1 subagent" : "\(subagents) subagents") : nil,
            backgroundWorkText(tasks: background.tasks, monitors: background.monitors),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// "1 background task, 2 monitors", leaving out a kind with none.
    static func backgroundWorkText(tasks: Int, monitors: Int) -> String? {
        let parts = [
            tasks > 0 ? backgroundTaskText(tasks) : nil,
            monitors > 0 ? monitorText(monitors) : nil,
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    static func hasActivity(tabIDs: [UUID]) -> Bool {
        let background = backgroundWorkCount(in: tabIDs)
        return !visibleSubagents(in: tabIDs).isEmpty || background.tasks > 0 || background.monitors > 0
    }

    private static func backgroundTaskText(_ count: Int) -> String {
        count == 1 ? "1 background task" : "\(count) background tasks"
    }

    private static func monitorText(_ count: Int) -> String {
        count == 1 ? "1 monitor" : "\(count) monitors"
    }

    var body: some View {
        let rows = Self.visibleSubagents(in: tabIDs)
        let background = Self.backgroundWorkCount(in: tabIDs)
        if !rows.isEmpty || background.tasks > 0 || background.monitors > 0 {
            // Centred, not baseline-aligned. Every SF Symbol reports the same
            // ascent whatever its ink, so a baseline puts `ellipsis` — 3pt of
            // ink centred in a 14pt box — visibly low against taller symbols.
            HStack(spacing: 8) {
                if !rows.isEmpty {
                    HStack(spacing: 4) {
                        // Also sets the row's height, which a row of only
                        // ellipses would otherwise leave shorter than its
                        // neighbours.
                        Image(systemName: StatusSymbol.subagents.filled)
                            .imageScale(.small)
                            .emphasis(.secondary)
                        ForEach(rows, id: \.subagent.id) { row in
                            StatusBadge(status: row.subagent.status)
                                .imageScale(.small)
                                .help(row.subagent.title)
                        }
                    }
                }
                if background.tasks > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: StatusSymbol.backgroundTasks.filled)
                            .imageScale(.small)
                        Text("\(background.tasks)")
                    }
                    .emphasis(.secondary)
                    .help(Self.backgroundTaskText(background.tasks))
                }
                if background.monitors > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: StatusSymbol.monitor.filled)
                            .imageScale(.small)
                        Text("\(background.monitors)")
                    }
                    .emphasis(.secondary)
                    .help(Self.monitorText(background.monitors))
                }
            }
            // These symbols carry little ink at this size — the working
            // ellipsis is three dots — so they take the extra weight to read.
            .font(.caption.weight(.bold))
        }
    }
}
