import Foundation

/// What a subagent was asked to do, and which parent tool call spawned it.
///
/// Claude Code writes an `agent-<id>.meta.json` sidecar beside each subagent
/// transcript carrying exactly this, so the sidecar is the primary source and
/// scanning the parent for the spawning `Task`/`Agent` call is the fallback
/// for transcripts written before it existed.
nonisolated struct SubagentDescriptor: Equatable {
    var description: String?
    var agentType: String?
    var toolUseID: String?
    /// The model the sidecar records, which names one before the agent's own
    /// transcript has an assistant line to read it from.
    var model: String?
    /// The user ended this agent. It still gets a `completed` task
    /// notification like any other, so this flag is the only thing that
    /// separates the two.
    var stoppedByUser: Bool = false
    /// The `name` the spawning call gave it, which `SendMessage` may address
    /// it by. Only the parent's call records it; the sidecar never does.
    var name: String?
    /// The phase a `Workflow` agent's sidecar places it in.
    var workflowPhase: String?
    /// The id of the subagent that spawned this one. The sidecar records it
    /// only from depth 2 on; nil means the main agent spawned it.
    var parentAgentID: String?

    var isEmpty: Bool { self == SubagentDescriptor() }

    /// `agentType: description`, matching how `ToolCallSummary` renders an
    /// `Agent` call, and falling back to whichever half exists.
    func label(fallback: String) -> String {
        switch (agentType, description) {
        case (let type?, let description?): "\(type): \(description)"
        case (nil, let description?): description
        case (let type?, nil): type
        default: fallback
        }
    }
}

nonisolated enum SubagentMetadataReader {
    /// The sidecar sits beside the transcript, named for it.
    static func metadataPath(forSubagentPath subagentPath: String) -> String {
        (subagentPath as NSString).deletingPathExtension + ".meta.json"
    }

    static func read(forSubagentPath subagentPath: String) -> SubagentDescriptor? {
        guard let data = FileManager.default.contents(atPath: metadataPath(forSubagentPath: subagentPath)) else {
            return nil
        }
        return decode(data)
    }

    static func decode(_ data: Data) -> SubagentDescriptor? {
        guard let sidecar = try? JSONDecoder().decode(Sidecar.self, from: data) else { return nil }
        let descriptor = SubagentDescriptor(
            description: sidecar.description?.trimmedNonEmpty,
            agentType: sidecar.agentType?.trimmedNonEmpty,
            toolUseID: sidecar.toolUseId?.trimmedNonEmpty,
            model: sidecar.model?.trimmedNonEmpty,
            stoppedByUser: sidecar.stoppedByUser ?? false,
            workflowPhase: sidecar.workflowPhase?.trimmedNonEmpty,
            parentAgentID: sidecar.parentAgentId?.trimmedNonEmpty
        )
        return descriptor.isEmpty ? nil : descriptor
    }

    private struct Sidecar: Decodable {
        let description: String?
        let agentType: String?
        let toolUseId: String?
        let model: String?
        let stoppedByUser: Bool?
        let workflowPhase: String?
        let parentAgentId: String?
    }

    /// The id in a subagent transcript's filename, `agent-<id>.jsonl`.
    static func agentID(forSubagentPath path: String) -> String {
        (path as NSString).lastPathComponent
            .replacingOccurrences(of: "agent-", with: "")
            .replacingOccurrences(of: ".jsonl", with: "")
    }
}

/// Recovers a subagent's description from the parent transcript's spawning
/// tool call, for sessions with no `.meta.json` sidecar.
nonisolated enum SubagentSpawnScanner {
    /// Both names have been used for the subagent-spawning tool.
    private static let spawnToolNames: Set<String> = ["Task", "Agent"]

    /// Every subagent spawn the parent transcript records, keyed by the
    /// spawned agent's id where the result names one.
    static func descriptors(in data: Data) -> [String: SubagentDescriptor] {
        var state = State()
        for entry in TranscriptParser.decodedEntries(in: data) { state.consume(entry) }
        return state.descriptors
    }

    /// The scan fed one line at a time.
    ///
    /// A spawn's tool_result carries the `agentId` of the subagent it
    /// launched, which is the only link between a `Task` call and the
    /// `agent-<id>.jsonl` it produced — the tool_use itself names no agent.
    struct State: Sendable, Equatable {
        private var byToolUseID: [String: SubagentDescriptor] = [:]
        private var agentIDByToolUseID: [String: String] = [:]

        init() {}

        mutating func consume(_ entry: TranscriptEntry) {
            guard let blocks = entry.message?.content?.blocks else { return }
            for block in blocks {
                switch block {
                case .toolUse(let id, let name, let input):
                    guard spawnToolNames.contains(name) else { continue }
                    byToolUseID[id] = SubagentDescriptor(
                        description: input["description"]?.stringValue?.trimmedNonEmpty,
                        agentType: input["subagent_type"]?.stringValue?.trimmedNonEmpty,
                        toolUseID: id,
                        name: input["name"]?.stringValue?.trimmedNonEmpty
                    )
                case .toolResult(let toolUseId, let content, _, _):
                    if let result = entry.toolUseResult, let agentID = result.agentID,
                       let command = result.commandName {
                        agentIDByToolUseID[toolUseId] = agentID
                        byToolUseID[toolUseId] = SubagentDescriptor(
                            description: SubagentSpawnScanner.skillDisplayName(command),
                            toolUseID: toolUseId
                        )
                        continue
                    }
                    guard let content, let agentID = agentID(in: content) else { continue }
                    agentIDByToolUseID[toolUseId] = agentID
                default:
                    continue
                }
            }
        }

        var descriptors: [String: SubagentDescriptor] {
            agentIDByToolUseID.reduce(into: [:]) { result, pair in
                result[pair.value] = byToolUseID[pair.key]
            }
        }
    }

    /// `code-review` reads as "Code Review"; a plugin prefix (`plugin:name`) is dropped.
    static func skillDisplayName(_ command: String) -> String {
        let bare = command.split(separator: ":").last.map(String.init) ?? command
        return bare.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    /// The spawn result reports the id as `agentId: <id>` on its own line.
    static func agentID(in content: String) -> String? {
        guard let range = content.range(of: "agentId:") else { return nil }
        let rest = content[range.upperBound...]
        let token = rest.drop { $0 == " " }.prefix { !$0.isWhitespace }
        return token.isEmpty ? nil : String(token)
    }
}

/// What the parent transcript says about each subagent's outcome, keyed by the
/// spawned agent's id.
///
/// Every record but one names the agent directly: a `toolUseResult` reports
/// `agentId` with its status, a `task_status` attachment reports `taskId`, a
/// `TaskOutput` result reports `task.task_id`, and the `<task-notification>`
/// on a `queue-operation` line reports `task-id`.
///
/// The exception is the synthetic `interrupted` tool result a resumed session
/// writes for a foreground call the CLI died inside. It names only the
/// spawning call's `tool_use_id`, which `signal(forAgentID:toolUseID:)` joins
/// to the agent through the sidecar's `toolUseId`.
///
/// Of the named records, the notification is what reports a finish.
/// `task_status` is a snapshot the CLI writes right after a compaction, one per
/// background task still alive, so most of them say `running`. That is why it
/// shares the notification's mapping: a status it does not recognize yields no
/// signal, rather than ending an agent that is still at work.
nonisolated struct SubagentSpawnResults: Sendable, Equatable {
    private var signalsByAgentID: [String: SubagentParentSignal] = [:]
    private var interruptedToolUseIDs: Set<String> = []

    init() {}

    init(parentData: Data) {
        for entry in TranscriptParser.decodedEntries(in: parentData) {
            consume(entry)
        }
    }

    mutating func consume(_ entry: TranscriptEntry) {
        if entry.toolDenialKind == "interrupted", let blocks = entry.message?.content?.blocks {
            for case .toolResult(let toolUseId, _, _, _) in blocks {
                interruptedToolUseIDs.insert(toolUseId)
            }
        }
        if let outcome = entry.toolUseResult, let agentID = outcome.agentID {
            record(Self.signal(forStatus: outcome.status), for: agentID)
        }
        if let resumedAgentID = entry.toolUseResult?.resumedAgentID {
            signalsByAgentID[resumedAgentID] = .launched
        }
        if let output = entry.toolUseResult?.task,
           let signal = Self.signal(forNotificationStatus: output.status) {
            record(signal, for: output.taskID)
        }
        if let task = entry.attachment?.taskStatus,
           let signal = Self.signal(forNotificationStatus: task.status) {
            record(signal, for: task.taskID)
        }
        if let notification = entry.taskNotification,
           let signal = Self.signal(forNotificationStatus: notification.status) {
            record(signal, for: notification.taskID)
        }
    }

    /// A completed report can only follow the launch that produced it, so
    /// it must never be overwritten by an earlier record for the same agent.
    /// A stop is kept for the same reason, against the launch that preceded
    /// it, but still yields to a completion — an agent resumed after a stop
    /// goes on to report.
    ///
    /// Only a resume reopens either: `SendMessage` wakes the agent for
    /// another run, which its next notification completes in turn.
    private mutating func record(_ signal: SubagentParentSignal, for agentID: String) {
        guard signalsByAgentID[agentID] != .completed else { return }
        guard !(signalsByAgentID[agentID] == .stopped && signal != .completed) else { return }
        signalsByAgentID[agentID] = signal
    }

    /// An interruption is only a fallback, used when no record names the agent.
    func signal(forAgentID agentID: String, toolUseID: String?) -> SubagentParentSignal? {
        if let signal = signalsByAgentID[agentID] { return signal }
        guard let toolUseID, interruptedToolUseIDs.contains(toolUseID) else { return nil }
        return .stopped
    }

    /// Shared by notifications, `TaskOutput` results and `task_status`
    /// snapshots, all of which can describe an agent still running, so an
    /// unrecognized status yields no signal at all rather than a wrong one.
    ///
    /// `killed` and `stopped` say the agent is no longer running without
    /// saying what it did. The CLI writes them only once it has stopped, so
    /// they cannot fold away live work — and they are the only record of an
    /// agent that died mid-tool-call, whose own transcript ends on an
    /// attachment with no interruption marker to read.
    private static func signal(forNotificationStatus status: String?) -> SubagentParentSignal? {
        switch status {
        case "completed": .completed
        case "failed", "error": .failed
        case "killed", "stopped": .stopped
        default: nil
        }
    }

    /// A spawn result's status. Anything that is not a launch acknowledgement
    /// and not an outright failure is a real report, so an unfamiliar status
    /// reads as done rather than pinning the row at working forever.
    private static func signal(forStatus status: String?) -> SubagentParentSignal {
        switch status {
        case "async_launched", "forked": .launched
        case "failed", "error": .failed
        default: .completed
        }
    }
}
