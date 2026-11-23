import Foundation

/// What a `Workflow` call's structured result says it launched.
nonisolated struct WorkflowLaunch: Equatable, Sendable {
    let runID: String
    /// The background task's id, which the run's `<task-notification>` names.
    var taskID: String?
    var name: String?
    var summary: String?

    /// Every run the transcript's `Workflow` calls launched, first launch first.
    static func all(in messages: [ChatMessage]) -> [WorkflowLaunch] {
        var seen: Set<String> = []
        var launches: [WorkflowLaunch] = []
        for message in messages where message.role == .assistant {
            for block in message.blocks {
                guard case .toolCall(let call) = block, let launch = call.workflowLaunch,
                      seen.insert(launch.runID).inserted
                else { continue }
                launches.append(launch)
            }
        }
        return launches
    }
}

/// The `export const meta = { name, description, phases }` object a workflow
/// script opens with, read as text rather than run. Anything it cannot find
/// stays nil or empty.
nonisolated struct WorkflowScriptMeta: Equatable, Sendable {
    var name: String?
    var description: String?
    var phaseTitles: [String] = []

    init(name: String? = nil, description: String? = nil, phaseTitles: [String] = []) {
        self.name = name
        self.description = description
        self.phaseTitles = phaseTitles
    }

    init?(script: String) {
        guard let marker = script.range(of: "export const meta"),
              let open = script[marker.upperBound...].firstIndex(of: "{"),
              let object = Self.balanced(script, from: open, open: "{", close: "}")
        else { return nil }
        var outside = object
        if let phasesKey = object.range(of: #"phases\s*:\s*\["#, options: .regularExpression) {
            let bracket = object.index(before: phasesKey.upperBound)
            if let phases = Self.balanced(object, from: bracket, open: "[", close: "]") {
                phaseTitles = Self.stringValues(of: "title", in: phases)
                outside = object.replacingOccurrences(of: phases, with: "[]")
            }
        }
        name = Self.stringValues(of: "name", in: outside).first
        description = Self.stringValues(of: "description", in: outside).first
        if name == nil, description == nil, phaseTitles.isEmpty { return nil }
    }

    /// The text from `start` through its matching close, skipping anything
    /// quoted.
    private static func balanced(_ text: String, from start: String.Index, open: Character, close: Character) -> String? {
        var depth = 0
        var quote: Character?
        var escaped = false
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if let active = quote {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == active {
                    quote = nil
                }
            } else if character == "'" || character == "\"" || character == "`" {
                quote = character
            } else if character == open {
                depth += 1
            } else if character == close {
                depth -= 1
                if depth == 0 { return String(text[start...index]) }
            }
            index = text.index(after: index)
        }
        return nil
    }

    private static func stringValues(of key: String, in text: String) -> [String] {
        let quoted = ["'", "\"", "`"].map { quote in #"\#(quote)((?:\\.|[^\#(quote)\\])*)\#(quote)"# }
        let pattern = #"(?:^|[\s,{])"# + key + #"\s*:\s*(?:"# + quoted.joined(separator: "|") + ")"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            (1...3).lazy
                .compactMap { Range(match.range(at: $0), in: text) }
                .first
                .map { String(text[$0]) }
        }
    }
}

/// A run's `journal.jsonl`: which agents started, under which label and
/// phase, and which have returned a result. Unreadable lines are skipped.
nonisolated struct WorkflowJournal: Equatable, Sendable {
    struct Agent: Equatable, Sendable {
        let id: String
        var label: String?
        var phase: String?
    }

    /// In the order they first started.
    private(set) var started: [Agent] = []
    private(set) var finished: Set<String> = []

    init(data: Data) {
        var indexByID: [String: Int] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let row = try? JSONDecoder().decode(Row.self, from: Data(line)), let agentID = row.agentId else { continue }
            switch row.type {
            case "started":
                let agent = Agent(id: agentID, label: row.label?.nonEmpty, phase: row.phase?.nonEmpty)
                if let index = indexByID[agentID] {
                    started[index] = agent
                } else {
                    indexByID[agentID] = started.count
                    started.append(agent)
                }
            case "result":
                finished.insert(agentID)
            default:
                continue
            }
        }
    }

    private struct Row: Decodable {
        let type: String?
        let agentId: String?
        let label: String?
        let phase: String?
    }
}

/// `workflows/<runId>.json`, which the CLI writes once a run ends.
nonisolated struct WorkflowRunRecord: Decodable, Equatable, Sendable {
    struct Phase: Decodable, Equatable, Sendable {
        let title: String?
    }

    let status: String?
    let workflowName: String?
    let summary: String?
    let taskId: String?
    let agentCount: Int?
    let phases: [Phase]?

    static func decode(_ data: Data) -> WorkflowRunRecord? {
        try? JSONDecoder().decode(WorkflowRunRecord.self, from: data)
    }
}

/// One `Workflow` run and the agents it spawned, grouped by phase.
struct WorkflowRun: Identifiable, Equatable {
    struct Phase: Identifiable, Equatable {
        /// Nil for agents the run started outside any phase.
        let title: String?
        var agents: [SubagentTranscript]

        nonisolated var id: String { title ?? "" }
    }

    /// The run id, `wf_…`.
    let id: String
    var taskID: String?
    var name: String?
    var description: String?
    var status: TaskStatus
    var phases: [Phase]
    var finishedCount: Int
    var totalCount: Int

    nonisolated var title: String { name ?? id }

    nonisolated var agents: [SubagentTranscript] { phases.flatMap(\.agents) }

    nonisolated var countText: String { "\(finishedCount)/\(totalCount)" }

    nonisolated var isFinished: Bool { status != .working }

    /// Phases in `order` first, then any others in the order their first agent
    /// appears. Phases with no agents are left out.
    nonisolated static func grouping(
        _ agents: [(agent: SubagentTranscript, phase: String?)],
        order: [String]
    ) -> [Phase] {
        var titles: [String?] = order
        for (_, phase) in agents where !titles.contains(phase) {
            titles.append(phase)
        }
        return titles.compactMap { title in
            let members = agents.filter { $0.phase == title }.map(\.agent)
            return members.isEmpty ? nil : Phase(title: title, agents: members)
        }
    }

    /// The run's own status, from the parent's notification when there is
    /// one and the run record otherwise. A run with neither is still going.
    nonisolated static func status(notification: SubagentParentSignal?, recordStatus: String?) -> TaskStatus {
        switch notification {
        case .completed: return .done
        case .failed: return .error
        case .stopped: return .interrupted
        case .launched, nil: break
        }
        switch recordStatus {
        case nil: return .working
        case "failed", "error": return .error
        case "killed", "stopped", "cancelled": return .interrupted
        default: return .done
        }
    }
}

/// Reads a run's files from beside the session transcript:
///
/// - `<session>/subagents/workflows/<runId>/journal.jsonl` and an
///   `agent-<id>.jsonl` plus `.meta.json` per agent.
/// - `<session>/workflows/<runId>.json` once the run ends.
/// - `<session>/workflows/scripts/<name>-<runId>.js`, the script.
///
/// The layout is undocumented, so a run whose directory cannot be listed
/// reads as nil and its call renders as a plain tool row.
nonisolated enum WorkflowRunReader {
    struct Located: Sendable {
        let launch: WorkflowLaunch
        let directory: String
        let agentPaths: [String]
    }

    static func sessionDirectory(forTranscriptPath transcriptPath: String) -> String {
        (transcriptPath as NSString).deletingPathExtension
    }

    static func runDirectory(sessionDirectory: String, runID: String) -> String {
        sessionDirectory + "/subagents/workflows/" + runID
    }

    /// The run's directory and agent transcripts. Nil when the run id could
    /// name a path outside it, or the directory is not there.
    static func locate(_ launch: WorkflowLaunch, transcriptPath: String) -> Located? {
        guard !launch.runID.isEmpty, !launch.runID.contains("/"), !launch.runID.hasPrefix(".") else { return nil }
        let directory = runDirectory(
            sessionDirectory: sessionDirectory(forTranscriptPath: transcriptPath),
            runID: launch.runID
        )
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }
        let agentPaths = entries
            .filter { $0.hasPrefix("agent-") && $0.hasSuffix(".jsonl") }
            .sorted()
            .map { directory + "/" + $0 }
        return Located(launch: launch, directory: directory, agentPaths: agentPaths)
    }

    static func journalPath(runDirectory: String) -> String {
        runDirectory + "/journal.jsonl"
    }

    static func record(sessionDirectory: String, runID: String) -> WorkflowRunRecord? {
        FileManager.default.contents(atPath: sessionDirectory + "/workflows/\(runID).json")
            .flatMap(WorkflowRunRecord.decode)
    }

    static func scriptMeta(sessionDirectory: String, runID: String) -> WorkflowScriptMeta? {
        let scripts = sessionDirectory + "/workflows/scripts"
        guard let name = (try? FileManager.default.contentsOfDirectory(atPath: scripts))?
            .first(where: { $0.hasSuffix("-\(runID).js") }),
            let data = FileManager.default.contents(atPath: scripts + "/" + name),
            let script = String(data: data, encoding: .utf8)
        else { return nil }
        return WorkflowScriptMeta(script: script)
    }

    /// The `workflowPhase` an agent's sidecar records, for an agent the
    /// journal started without one.
    static func sidecarPhase(forAgentPath path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: SubagentMetadataReader.metadataPath(forSubagentPath: path)),
              let sidecar = try? JSONDecoder().decode(Sidecar.self, from: data)
        else { return nil }
        return sidecar.workflowPhase?.nonEmpty
    }

    private struct Sidecar: Decodable {
        let workflowPhase: String?
    }

    static func agentID(forPath path: String) -> String {
        (path as NSString).lastPathComponent
            .replacingOccurrences(of: "agent-", with: "")
            .replacingOccurrences(of: ".jsonl", with: "")
    }

    /// Builds the run from its files. `transcript` parses an agent file and
    /// `descriptor` reads its sidecar, both through the caller's cache.
    static func read(
        _ located: Located,
        transcriptPath: String,
        notification: SubagentParentSignal?,
        transcript: (String) -> (transcript: Transcript, modifiedAt: Date?)?,
        descriptor: (String) -> SubagentDescriptor?
    ) -> WorkflowRun {
        let launch = located.launch
        let session = sessionDirectory(forTranscriptPath: transcriptPath)
        let journal = FileManager.default.contents(atPath: journalPath(runDirectory: located.directory))
            .map(WorkflowJournal.init(data:)) ?? WorkflowJournal(data: Data())
        let record = record(sessionDirectory: session, runID: launch.runID)
        let recordPhases = record?.phases?.compactMap { $0.title?.nonEmpty } ?? []
        let meta = recordPhases.isEmpty || launch.name == nil || launch.summary == nil
            ? scriptMeta(sessionDirectory: session, runID: launch.runID)
            : nil
        let status = WorkflowRun.status(notification: notification, recordStatus: record?.status)

        let pathByID = Dictionary(located.agentPaths.map { (agentID(forPath: $0), $0) }, uniquingKeysWith: { first, _ in first })
        let startedByID = Dictionary(journal.started.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let orderedIDs = journal.started.map(\.id).filter { pathByID[$0] != nil }
            + located.agentPaths.map(agentID(forPath:)).filter { startedByID[$0] == nil }

        var agents: [(agent: SubagentTranscript, phase: String?)] = []
        for id in orderedIDs {
            guard let path = pathByID[id], let (parsed, modifiedAt) = transcript(path) else { continue }
            let started = startedByID[id]
            let sidecar = descriptor(path)
            let parentSignal: SubagentParentSignal? = journal.finished.contains(id)
                ? .completed
                : (status == .working ? nil : .stopped)
            let agent = SubagentTranscript(
                id: id,
                transcript: parsed,
                modifiedAt: modifiedAt,
                // The sidecar's type is always `workflow-subagent`, which says
                // nothing under a workflow's own header.
                descriptor: SubagentDescriptor(
                    description: started?.label ?? sidecar?.description,
                    model: sidecar?.model
                ),
                parentSignal: parentSignal,
                status: SubagentStatusDeriver.derive(transcript: parsed, parentSignal: parentSignal)
            )
            agents.append((agent, started?.phase ?? sidecarPhase(forAgentPath: path)))
        }

        let knownIDs = Set(journal.started.map(\.id)).union(pathByID.keys)
        let total = max(record?.agentCount ?? 0, knownIDs.count)
        return WorkflowRun(
            id: launch.runID,
            taskID: launch.taskID ?? record?.taskId,
            name: launch.name ?? record?.workflowName?.nonEmpty ?? meta?.name,
            description: launch.summary ?? record?.summary?.nonEmpty ?? meta?.description,
            status: status,
            phases: WorkflowRun.grouping(agents, order: recordPhases.isEmpty ? meta?.phaseTitles ?? [] : recordPhases),
            finishedCount: min(journal.finished.count, total),
            totalCount: total
        )
    }
}

nonisolated private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
