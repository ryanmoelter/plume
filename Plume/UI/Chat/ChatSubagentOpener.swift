import SwiftUI

/// Finds the subagent a chat's `Agent` call spawned, and opens its transcript.
///
/// Nil in the environment where nothing can open one, as inside a subagent's
/// own transcript, and the call then renders as a plain tool row.
struct ChatSubagentOpener {
    let tabID: UUID
    let subagents: () -> [SubagentTranscript]
    let open: (SubagentTranscript) -> Void
    var workflowRuns: () -> [String: WorkflowRun] = { [:] }

    /// Reads the store's observable state, so a row calling this from `body`
    /// redraws as the subagent's status changes.
    func subagent(forToolUseID toolUseID: String) -> SubagentTranscript? {
        Self.subagent(forToolUseID: toolUseID, in: subagents())
    }

    func workflowRun(forRunID runID: String) -> WorkflowRun? {
        workflowRuns()[runID]
    }

    /// The subagent or workflow agent a `SendMessage` call or an agent
    /// message names.
    func subagent(named reference: String) -> SubagentTranscript? {
        Self.subagent(named: reference, in: subagents(), workflowAgents: workflowRuns().values.flatMap(\.agents))
    }

    /// By id, then by the `name` it was spawned with, then by its
    /// description. A name or description several agents share means the
    /// latest of them. A workflow agent matches by id only: its description
    /// is a label the script chose, which a subagent's name could repeat.
    nonisolated static func subagent(
        named reference: String,
        in subagents: [SubagentTranscript],
        workflowAgents: [SubagentTranscript] = []
    ) -> SubagentTranscript? {
        if let byID = (subagents + workflowAgents).first(where: { $0.id == reference }) { return byID }
        let latest = { (matches: [SubagentTranscript]) in
            matches.max { ($0.modifiedAt ?? .distantPast) < ($1.modifiedAt ?? .distantPast) }
        }
        return latest(subagents.filter { $0.descriptor?.name == reference })
            ?? latest(subagents.filter { $0.descriptor?.description == reference })
    }

    nonisolated static func subagent(forToolUseID toolUseID: String, in subagents: [SubagentTranscript]) -> SubagentTranscript? {
        subagents.first { $0.descriptor?.toolUseID == toolUseID }
    }

    /// Both names have been used for the subagent-spawning tool.
    nonisolated static let spawnToolNames: Set<String> = ["Agent", "Task"]
}

extension EnvironmentValues {
    @Entry var chatSubagentOpener: ChatSubagentOpener?
}
