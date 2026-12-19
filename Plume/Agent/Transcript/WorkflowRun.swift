import Foundation

/// What a `Workflow` call's structured result says it launched.
nonisolated struct WorkflowLaunch: Equatable, Sendable {
    static let toolName = "Workflow"

    let runID: String
    /// The background task's id, which the run's `<task-notification>` names.
    var taskID: String?
    var name: String?
    var summary: String?
    /// The run's directory and script as the CLI named them, which a
    /// transcript moved since then no longer sits beside.
    var transcriptDirectory: String?
    var scriptPath: String?

    /// A result that names no workflow takes the name the call's own
    /// summary gives it.
    func named(fallback: String?) -> WorkflowLaunch {
        var launch = self
        launch.name = name ?? fallback
        return launch
    }

    /// Every run a transcript's `Workflow` calls launched, first launch
    /// first, fed one line at a time.
    struct Scanner: Sendable {
        /// Each pending `Workflow` call, with the name its summary gives.
        private var calls: [String: String?] = [:]
        private var seen: Set<String> = []
        private(set) var launches: [WorkflowLaunch] = []

        init() {}

        mutating func consume(_ entry: TranscriptEntry) {
            guard let blocks = entry.message?.content?.blocks else { return }
            for block in blocks {
                switch block {
                case .toolUse(let id, let name, let input) where name == WorkflowLaunch.toolName:
                    calls[id] = ToolCallSummary(name: name, input: input).detail
                case .toolResult(let toolUseId, _, _, _):
                    guard let fallback = calls.removeValue(forKey: toolUseId),
                          let launch = entry.toolUseResult?.workflowLaunch,
                          seen.insert(launch.runID).inserted
                    else { continue }
                    launches.append(launch.named(fallback: fallback))
                default:
                    continue
                }
            }
        }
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
        let topLevel = Self.topLevel(of: outside)
        name = Self.stringValues(of: "name", in: topLevel).first
        description = Self.stringValues(of: "description", in: topLevel).first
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

    /// The object's text with every nested object and array left out, so
    /// only its own keys remain.
    private static func topLevel(of object: String) -> String {
        var result = ""
        var depth = 0
        var quote: Character?
        var escaped = false
        for character in object {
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
            } else if character == "{" || character == "[" {
                depth += 1
                if depth == 1 { result.append(character) }
                continue
            } else if character == "}" || character == "]" {
                depth -= 1
                if depth == 0 { result.append(character) }
                continue
            }
            if depth == 1 { result.append(character) }
        }
        return result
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
        let decoder = JSONDecoder()
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let row = try? decoder.decode(Row.self, from: Data(line)), let agentID = row.agentId else { continue }
            switch row.type {
            case "started":
                let agent = Agent(id: agentID, label: row.label?.trimmedNonEmpty, phase: row.phase?.trimmedNonEmpty)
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
    var totalCount: Int
    /// For a run that neither a notification nor a run record has settled:
    /// when it reads as interrupted, if nothing writes to its files first.
    var staleAt: Date?

    /// A CLI killed mid-run writes neither a notification nor a run record,
    /// so silence this long is the only sign it stopped.
    nonisolated static let staleAfter: TimeInterval = 30 * 60

    nonisolated var title: String { name ?? id }

    nonisolated var agents: [SubagentTranscript] { phases.flatMap(\.agents) }

    /// Counted from the agents' final statuses, so a status corrected after
    /// the read counts too.
    nonisolated var finishedCount: Int {
        min(agents.filter { Self.isSettled($0.status) }.count, totalCount)
    }

    nonisolated var countText: String { "\(finishedCount)/\(totalCount)" }

    nonisolated var isFinished: Bool { status != .working }

    /// The phase still running, or the run's last phase once every agent has
    /// finished. Nil for a run with no phases yet.
    nonisolated var currentPhase: Phase? {
        phases.first { phase in phase.agents.contains { !Self.isSettled($0.status) } } ?? phases.last
    }

    /// Phases in `order` first, then any others in the order their first agent
    /// appears. Phases with no agents are left out, and a title given twice
    /// counts once.
    nonisolated static func grouping(
        _ agents: [(agent: SubagentTranscript, phase: String?)],
        order: [String]
    ) -> [Phase] {
        var titles: [String?] = []
        for title in order.map(Optional.some) + agents.map(\.phase) where !titles.contains(title) {
            titles.append(title)
        }
        return titles.compactMap { title in
            let members = agents.filter { $0.phase == title }.map(\.agent)
            return members.isEmpty ? nil : Phase(title: title, agents: members)
        }
    }

    /// The run's own status, from the parent's notification when there is
    /// one and the run record otherwise. A run with neither, or a record
    /// status nothing here knows, is still going, so a changed layout leaves
    /// the run watched rather than finished.
    nonisolated static func status(notification: SubagentParentSignal?, recordStatus: String?) -> TaskStatus {
        switch notification {
        case .completed: return .done
        case .failed: return .error
        case .stopped: return .interrupted
        case .launched, nil: break
        }
        switch recordStatus {
        case "completed", "succeeded", "success": return .done
        case "failed", "error": return .error
        case "killed", "stopped", "cancelled", "canceled", "interrupted": return .interrupted
        default: return .working
        }
    }

    /// An agent's status. One the journal started before its transcript
    /// exists is working, not unstarted, until the run says otherwise. An
    /// outcome in `parentSignal` means nothing is left running, so an agent
    /// that would still read as working, as one the user stopped does,
    /// reads as interrupted.
    nonisolated static func agentStatus(
        transcript: Transcript,
        parentSignal: SubagentParentSignal?,
        stoppedByUser: Bool
    ) -> TaskStatus {
        let derived: TaskStatus
        if transcript.messages.isEmpty {
            switch parentSignal {
            case .completed: derived = stoppedByUser ? .interrupted : .done
            case .stopped: derived = .interrupted
            case .failed: derived = .error
            case .launched, nil: derived = .working
            }
        } else {
            derived = SubagentStatusDeriver.derive(
                transcript: transcript, parentSignal: parentSignal, stoppedByUser: stoppedByUser
            )
        }
        guard derived == .working, let parentSignal, parentSignal != .launched else { return derived }
        return .interrupted
    }

    /// What a settled run says of an agent that returned no result itself.
    nonisolated static func signal(forSettledRun status: TaskStatus) -> SubagentParentSignal? {
        switch status {
        case .done: .completed
        case .error: .failed
        case .working: nil
        default: .stopped
        }
    }

    nonisolated static func isSettled(_ status: TaskStatus) -> Bool {
        status == .done || status == .error || status == .interrupted
    }
}

/// Reads a run's files from beside the session transcript:
///
/// - `<session>/subagents/workflows/<runId>/journal.jsonl` and an
///   `agent-<id>.jsonl` plus `.meta.json` per agent.
/// - `<session>/workflows/<runId>.json` once the run ends.
/// - `<session>/workflows/scripts/<name>-<runId>.js`, the script.
///
/// The launch's own `transcriptDir` and `scriptPath` win while they exist.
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

    /// Whether `id` names a file inside the directory it is joined to.
    static func isSafePathComponent(_ id: String) -> Bool {
        !id.isEmpty && !id.contains("/") && !id.hasPrefix(".")
    }

    /// The launch's `transcriptDir` while it is there, then the directory
    /// beside the transcript, so a session moved since the launch still
    /// finds its runs. Neither there yet, it is where the run will appear.
    /// Nil when the run id could name a path outside it.
    static func runDirectory(for launch: WorkflowLaunch, transcriptPath: String) -> (path: String, fingerprint: FileFingerprint?)? {
        guard isSafePathComponent(launch.runID) else { return nil }
        let derived = runDirectory(sessionDirectory: sessionDirectory(forTranscriptPath: transcriptPath), runID: launch.runID)
        let named = launch.transcriptDirectory.flatMap { $0.hasPrefix("/") ? $0 : nil }
        for path in [named, derived].compactMap(\.self) {
            if let fingerprint = FileFingerprint(path: path) { return (path, fingerprint) }
        }
        return (named ?? derived, nil)
    }

    /// The run's directory and agent transcripts. Nil when the run id could
    /// name a path outside it, or the directory is not there.
    static func locate(_ launch: WorkflowLaunch, transcriptPath: String) -> Located? {
        runDirectory(for: launch, transcriptPath: transcriptPath).flatMap { locate(launch, directory: $0.path) }
    }

    static func locate(_ launch: WorkflowLaunch, directory: String) -> Located? {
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

    static func agentPath(runDirectory: String, agentID: String) -> String {
        runDirectory + "/agent-\(agentID).jsonl"
    }

    static func recordPath(sessionDirectory: String, runID: String) -> String {
        sessionDirectory + "/workflows/\(runID).json"
    }

    static func record(sessionDirectory: String, runID: String) -> WorkflowRunRecord? {
        FileManager.default.contents(atPath: recordPath(sessionDirectory: sessionDirectory, runID: runID))
            .flatMap(WorkflowRunRecord.decode)
    }

    static func scriptMeta(_ launch: WorkflowLaunch, sessionDirectory: String) -> WorkflowScriptMeta? {
        let named = launch.scriptPath.flatMap { FileManager.default.contents(atPath: $0) }
        guard let data = named ?? listedScript(sessionDirectory: sessionDirectory, runID: launch.runID),
              let script = String(data: data, encoding: .utf8)
        else { return nil }
        return WorkflowScriptMeta(script: script)
    }

    private static func listedScript(sessionDirectory: String, runID: String) -> Data? {
        let scripts = sessionDirectory + "/workflows/scripts"
        guard let name = (try? FileManager.default.contentsOfDirectory(atPath: scripts))?
            .first(where: { $0.hasSuffix("-\(runID).js") })
        else { return nil }
        return FileManager.default.contents(atPath: scripts + "/" + name)
    }

    static func journal(runDirectory: String) -> WorkflowJournal {
        FileManager.default.contents(atPath: journalPath(runDirectory: runDirectory))
            .map(WorkflowJournal.init(data:)) ?? WorkflowJournal(data: Data())
    }

    /// Builds the run from its files. A run `isListedLive` names, the CLI's
    /// live task list still holds, so silence never makes it stale: one
    /// agent's long tool call writes nothing for as long as it runs.
    /// `transcript` parses an agent file,
    /// `descriptor` reads its sidecar, and `journal` and `scriptMeta` read
    /// the run's, all through the caller's cache.
    static func read(
        _ located: Located,
        transcriptPath: String,
        notification: SubagentParentSignal?,
        isListedLive: Bool = false,
        now: Date = Date(),
        transcript: (String) -> (transcript: Transcript, modifiedAt: Date?)?,
        descriptor: (String) -> SubagentDescriptor?,
        journal readJournal: (String) -> WorkflowJournal = WorkflowRunReader.journal(runDirectory:),
        scriptMeta readScriptMeta: (WorkflowLaunch, String) -> WorkflowScriptMeta? = WorkflowRunReader.scriptMeta(_:sessionDirectory:)
    ) -> WorkflowRun {
        let launch = located.launch
        let session = sessionDirectory(forTranscriptPath: transcriptPath)
        let journal = readJournal(located.directory)
        let record = record(sessionDirectory: session, runID: launch.runID)
        let recordPhases = record?.phases?.compactMap { $0.title?.trimmedNonEmpty } ?? []
        let meta = recordPhases.isEmpty || launch.name == nil || launch.summary == nil
            ? readScriptMeta(launch, session)
            : nil

        let listedIDs = located.agentPaths.map(SubagentMetadataReader.agentID(forSubagentPath:))
        let pathByID = Dictionary(zip(listedIDs, located.agentPaths).map { ($0, $1) }, uniquingKeysWith: { first, _ in first })
        let started = journal.started.filter { isSafePathComponent($0.id) }
        let startedByID = Dictionary(started.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let orderedIDs = started.map(\.id) + listedIDs.filter { startedByID[$0] == nil }

        var parsedByID: [String: (transcript: Transcript, modifiedAt: Date?)] = [:]
        for id in orderedIDs {
            if let path = pathByID[id] { parsedByID[id] = transcript(path) }
        }
        let lastWrite = ([FileFingerprint(path: journalPath(runDirectory: located.directory))?.modifiedAt,
                          FileFingerprint(path: located.directory)?.modifiedAt]
            + parsedByID.values.map(\.modifiedAt)).compactMap { $0 }.max()
        var status = WorkflowRun.status(notification: notification, recordStatus: record?.status)
        let staleAt = status == .working && !isListedLive ? lastWrite.map { $0 + WorkflowRun.staleAfter } : nil
        if let staleAt, now >= staleAt { status = .interrupted }

        var agents: [(agent: SubagentTranscript, phase: String?)] = []
        for id in orderedIDs {
            let path = pathByID[id]
            let parsed = parsedByID[id]
            let started = startedByID[id]
            // A listed file that could not be read would show as not started.
            guard parsed != nil || (started != nil && path == nil) else { continue }
            let sidecar = path.flatMap(descriptor)
            let parentSignal = journal.finished.contains(id) ? .completed : WorkflowRun.signal(forSettledRun: status)
            let stoppedByUser = sidecar?.stoppedByUser ?? false
            let agentTranscript = parsed?.transcript ?? Transcript()
            let agent = SubagentTranscript(
                id: id,
                transcript: agentTranscript,
                modifiedAt: parsed?.modifiedAt,
                // The sidecar's type is always `workflow-subagent`, which says
                // nothing under a workflow's own header.
                descriptor: SubagentDescriptor(
                    description: started?.label ?? sidecar?.description,
                    model: sidecar?.model,
                    stoppedByUser: stoppedByUser
                ),
                parentSignal: parentSignal,
                status: WorkflowRun.agentStatus(
                    transcript: agentTranscript, parentSignal: parentSignal, stoppedByUser: stoppedByUser
                )
            )
            agents.append((agent, started?.phase ?? sidecar?.workflowPhase))
        }

        let total = max(record?.agentCount ?? 0, Set(orderedIDs).count)
        return WorkflowRun(
            id: launch.runID,
            taskID: launch.taskID ?? record?.taskId,
            name: launch.name ?? record?.workflowName?.trimmedNonEmpty ?? meta?.name,
            description: launch.summary ?? record?.summary?.trimmedNonEmpty ?? meta?.description,
            status: status,
            phases: WorkflowRun.grouping(agents, order: recordPhases.isEmpty ? meta?.phaseTitles ?? [] : recordPhases),
            totalCount: total,
            staleAt: staleAt
        )
    }
}

/// Each tab's workflow reads, kept between reads so a write re-reads only
/// what changed: agent transcripts and sidecars through their own
/// `SubagentTranscriptCache`, journals by fingerprint, each run's script
/// `meta` once, and a settled run not at all until one of its files changes.
nonisolated struct WorkflowRunCache: Sendable {
    struct Result: Sendable {
        var runs: [String: WorkflowRun] = [:]
        /// The journals and agent files of runs still going, including ones
        /// not written yet, whose watch waits for them to appear, and the
        /// agent files of runs still in their `settledGrace`.
        var watchPaths: [String] = []
        /// The earliest moment a read would change something no write
        /// announces: a running run going stale, or a settled run's grace
        /// ending.
        var nextReadAt: Date?

        fileprivate mutating func read(at date: Date, now: Date) {
            guard date > now else { return }
            nextReadAt = min(nextReadAt ?? date, date)
        }
    }

    /// How long after a run settles its agents' files are still watched and
    /// stamped. An agent's last transcript line or sidecar flag can land
    /// after the record that settled the run.
    static let settledGrace: TimeInterval = 60

    /// What a settled run's own files looked like when it was read.
    private struct Stamp: Equatable, Sendable {
        let directory: FileFingerprint?
        let journal: FileFingerprint?
        let record: FileFingerprint?
        let notification: SubagentParentSignal?
    }

    private struct Settled: Sendable {
        let stamp: Stamp
        /// Each agent's transcript and sidecar, compared only during the grace.
        let agents: [FileFingerprint?]
        let settledAt: Date
        let run: WorkflowRun
        let agentPaths: [String]

        func isInGrace(at now: Date) -> Bool { now < settledAt + WorkflowRunCache.settledGrace }
    }

    private var agents = SubagentTranscriptCache()
    private var settled: [String: Settled] = [:]
    private var journals: [String: (fingerprint: FileFingerprint, journal: WorkflowJournal)] = [:]
    private var scriptMetas: [String: WorkflowScriptMeta] = [:]

    init() {}

    /// `liveTaskIDs` is the CLI's live task list, nil for a tab that has
    /// none, where only the time cap can tell a run stopped.
    mutating func read(
        _ launches: [WorkflowLaunch],
        transcriptPath: String,
        spawnResults: SubagentSpawnResults,
        liveTaskIDs: Set<String>? = nil,
        now: Date = Date()
    ) -> Result {
        let session = WorkflowRunReader.sessionDirectory(forTranscriptPath: transcriptPath)
        var result = Result()
        var keptPaths: [String] = []
        var keptSettled: [String: Settled] = [:]
        var toRead: [(located: WorkflowRunReader.Located, stamp: Stamp)] = []

        for launch in launches {
            guard let directory = WorkflowRunReader.runDirectory(for: launch, transcriptPath: transcriptPath) else { continue }
            let stamp = Stamp(
                directory: directory.fingerprint,
                journal: FileFingerprint(path: WorkflowRunReader.journalPath(runDirectory: directory.path)),
                record: FileFingerprint(path: WorkflowRunReader.recordPath(sessionDirectory: session, runID: launch.runID)),
                notification: launch.taskID.flatMap { spawnResults.signal(forAgentID: $0, toolUseID: nil) }
            )
            if let cached = settled[launch.runID], cached.stamp == stamp {
                let isInGrace = cached.isInGrace(at: now)
                if !isInGrace || cached.agents == Self.fingerprints(ofAgents: cached.agentPaths) {
                    result.runs[launch.runID] = cached.run
                    keptPaths += cached.agentPaths
                    keptSettled[launch.runID] = cached
                    if isInGrace { watchInGrace(cached, into: &result, now: now) }
                    continue
                }
            }
            guard directory.fingerprint != nil,
                  let located = WorkflowRunReader.locate(launch, directory: directory.path)
            else {
                // Not written yet: the watch on its journal reads it once it is.
                if WorkflowRun.status(notification: stamp.notification, recordStatus: nil) == .working, stamp.record == nil {
                    result.watchPaths.append(WorkflowRunReader.journalPath(runDirectory: directory.path))
                }
                continue
            }
            toRead.append((located, stamp))
        }

        agents.beginRead(paths: keptPaths + toRead.flatMap(\.located.agentPaths))
        defer { agents.endRead() }
        for (located, stamp) in toRead {
            let run = WorkflowRunReader.read(
                located,
                transcriptPath: transcriptPath,
                notification: stamp.notification,
                isListedLive: located.launch.taskID.map { liveTaskIDs?.contains($0) == true } ?? false,
                now: now,
                transcript: { agents.transcript(atPath: $0, now: now) },
                descriptor: { agents.descriptor(forSubagentPath: $0) },
                journal: { journal(runDirectory: $0) },
                scriptMeta: { scriptMeta($0, sessionDirectory: $1) }
            )
            result.runs[run.id] = run
            if run.status != .working, run.staleAt == nil {
                let entry = Settled(
                    stamp: stamp,
                    agents: Self.fingerprints(ofAgents: located.agentPaths),
                    settledAt: settled[run.id]?.settledAt ?? now,
                    run: run,
                    agentPaths: located.agentPaths
                )
                keptSettled[run.id] = entry
                if entry.isInGrace(at: now) { watchInGrace(entry, into: &result, now: now) }
                continue
            }
            if let staleAt = run.staleAt { result.read(at: staleAt, now: now) }
            result.watchPaths.append(WorkflowRunReader.journalPath(runDirectory: located.directory))
            let listed = Set(located.agentPaths)
            result.watchPaths += located.agentPaths
                + run.agents.map { WorkflowRunReader.agentPath(runDirectory: located.directory, agentID: $0.id) }
                    .filter { !listed.contains($0) }
        }
        settled = keptSettled
        let live = Set(toRead.map(\.located.directory))
        journals = journals.filter { live.contains($0.key) }
        return result
    }

    private static func sidecarPath(_ agentPath: String) -> String {
        SubagentMetadataReader.metadataPath(forSubagentPath: agentPath)
    }

    private static func fingerprints(ofAgents paths: [String]) -> [FileFingerprint?] {
        paths.flatMap { [FileFingerprint(path: $0), FileFingerprint(path: sidecarPath($0))] }
    }

    private func watchInGrace(_ entry: Settled, into result: inout Result, now: Date) {
        result.watchPaths += entry.agentPaths.flatMap { [$0, Self.sidecarPath($0)] }
        result.read(at: entry.settledAt + Self.settledGrace, now: now)
    }

    private mutating func journal(runDirectory: String) -> WorkflowJournal {
        let path = WorkflowRunReader.journalPath(runDirectory: runDirectory)
        guard let fingerprint = FileFingerprint(path: path) else { return WorkflowJournal(data: Data()) }
        if let cached = journals[runDirectory], cached.fingerprint == fingerprint { return cached.journal }
        let journal = WorkflowRunReader.journal(runDirectory: runDirectory)
        journals[runDirectory] = (fingerprint, journal)
        return journal
    }

    /// Kept once found. The CLI writes the script before the run starts, so a
    /// miss is only retried.
    private mutating func scriptMeta(_ launch: WorkflowLaunch, sessionDirectory: String) -> WorkflowScriptMeta? {
        if let cached = scriptMetas[launch.runID] { return cached }
        let meta = WorkflowRunReader.scriptMeta(launch, sessionDirectory: sessionDirectory)
        scriptMetas[launch.runID] = meta
        return meta
    }
}
