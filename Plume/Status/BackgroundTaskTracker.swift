import Foundation
import Observation

/// Background tasks still running per tab, so the Mac stays awake for work
/// that outlives the turn that started it.
///
/// A `Monitor`, a backgrounded `Bash` and a `Workflow` all keep running after
/// the agent's turn ends. The tab drops to `awaitingReply` at that point, and
/// without this the Mac would sleep before the task ever fires.
///
/// Each source replaces its entries wholesale
/// rather than counting up and down — a counter kept in step by hand would
/// eventually miss a release, which here means the Mac never sleeps again.
///
/// - A **live list** from the running process (`replaceLive`), which a
///   headless tab gets from the CLI's `background_tasks_changed` events. It
///   decides membership outright and has no time limit: a task is running for
///   exactly as long as the CLI lists it.
/// - **Inferred entries** (`replace`), read from the transcript for a
///   terminal tab or from a Codex inventory. They name an end only when the
///   task announced one, so `hardCap` bounds them.
///
/// Kernel-confirmed detached processes add independent membership without an
/// expiry. Closing their inventory or observing process exit clears them.
///
/// A live tab's inferred entries still supply what the list lacks — the
/// list reports a `Monitor` as a plain command and gives no start time. The
/// scan reads only the main transcript, so a task a subagent started is named
/// from that subagent's transcript instead (`replaceSubagentTaskNames`), which
/// never adds membership.
@MainActor
@Observable
final class BackgroundTaskTracker {
    static let shared = BackgroundTaskTracker()

    nonisolated enum Kind: Equatable, Sendable {
        case monitor
        case backgroundCommand
        case workflow

        /// What a task of this kind is called when its call named nothing.
        var label: String {
            switch self {
            case .monitor: "Monitor"
            case .backgroundCommand: "Background"
            case .workflow: "Workflow"
            }
        }
    }

    nonisolated struct Entry: Equatable, Identifiable, Sendable {
        let id: String
        let kind: Kind
        /// What the call said the task was for, so two monitors in one tab
        /// are told apart. Nil when the call named nothing.
        let description: String?
        let startedAt: Date
        /// When the tool said it would stop, or nil when it declared no end.
        let expiresAt: Date?
        /// The `SubagentTranscript.id` of the subagent that started the task.
        /// Only a live list names one; nil means the main agent or unknown.
        let parentAgentID: String?
        /// The file the task's own acknowledgement says it writes to.
        let outputPath: String?
        /// False for a task type whose output file nobody has measured, such
        /// as an MCP monitor, so only an explicit `outputPath` names one.
        let derivesOutputPath: Bool
        /// Where the output may be, best first: `outputPath`, then the file
        /// named for the id in each of the tab's tasks folders. Filled by
        /// `inFlight`; the reader opens the first that exists.
        private(set) var outputPaths: [String] = []

        init(
            id: String,
            kind: Kind,
            description: String? = nil,
            startedAt: Date,
            expiresAt: Date?,
            parentAgentID: String? = nil,
            outputPath: String? = nil,
            derivesOutputPath: Bool = true
        ) {
            self.id = id
            self.kind = kind
            self.description = description
            self.startedAt = startedAt
            self.expiresAt = expiresAt
            self.parentAgentID = parentAgentID
            self.outputPath = outputPath
            self.derivesOutputPath = derivesOutputPath
        }
    }

    /// What a subagent's transcript says one of its tasks is.
    nonisolated struct Name: Equatable, Sendable {
        let kind: Kind
        let description: String?
    }

    /// No inferred entry may hold the Mac awake longer than this, whatever a
    /// task declared. A persistent monitor names no end, and a transcript that
    /// stops being written — the app quit mid-task, the CLI died — leaves its
    /// entries with nothing to clear them. A live list needs no cap, because
    /// its process reports every end and its exit clears the rest.
    static let hardCap: TimeInterval = 30 * 60

    private var entriesByTab: [UUID: [Entry]] = [:]
    /// A tab present here, even with an empty list, ignores its inferred
    /// entries for membership.
    private var liveEntriesByTab: [UUID: [Entry]] = [:]
    private struct DetachedInventory {
        let generation: UUID
        var entries: [Entry]
    }
    private var detachedInventories: [UUID: DetachedInventory] = [:]
    /// Keyed by tab, then subagent id, then task id.
    private var subagentTaskNamesByTab: [UUID: [String: [String: Name]]] = [:]
    /// Each Claude Code tab's candidate `tasks` folders, best first.
    private var tasksDirectoriesByTab: [UUID: [String]] = [:]

    /// Bumped when an expiry passes, so a derived reason set recomputes
    /// without anything having written to the transcript.
    private var revision = 0

    @ObservationIgnored private var expiryTimer: Task<Void, Never>?

    init() {}

    func replace(tabID: UUID, entries: [Entry], tasksDirectories: [String] = []) {
        let directories = tasksDirectories.isEmpty ? nil : tasksDirectories
        if tasksDirectoriesByTab[tabID] != directories { tasksDirectoriesByTab[tabID] = directories }
        if entries.isEmpty {
            guard entriesByTab[tabID] != nil else { return }
            entriesByTab.removeValue(forKey: tabID)
        } else {
            guard entriesByTab[tabID] != entries else { return }
            entriesByTab[tabID] = entries
        }
        armExpiryTimer()
    }

    /// Makes `entries` the tab's whole membership until `forget`. An empty
    /// list keeps the tab live, so a process that exited holds nothing even
    /// while its transcript still reads as mid-task.
    func replaceLive(tabID: UUID, entries: [Entry]) {
        let previous = Dictionary(
            (liveEntriesByTab[tabID] ?? []).map { ($0.id, $0.startedAt) },
            uniquingKeysWith: { first, _ in first }
        )
        let carried = entries.map { entry in
            guard let startedAt = previous[entry.id] else { return entry }
            return Entry(
                id: entry.id,
                kind: entry.kind,
                description: entry.description,
                startedAt: startedAt,
                expiresAt: entry.expiresAt,
                parentAgentID: entry.parentAgentID,
                outputPath: entry.outputPath,
                derivesOutputPath: entry.derivesOutputPath
            )
        }
        guard liveEntriesByTab[tabID] != carried else { return }
        liveEntriesByTab[tabID] = carried
        armExpiryTimer()
    }

    /// Names the live entries each subagent started. The subagents in
    /// `carrying` were not read this time, so they keep their names.
    func replaceSubagentTaskNames(tabID: UUID, names: [String: [String: Name]], carrying: Set<String> = []) {
        var merged = names
        for id in carrying where merged[id] == nil {
            merged[id] = subagentTaskNamesByTab[tabID]?[id]
        }
        let updated = merged.isEmpty ? nil : merged
        guard subagentTaskNamesByTab[tabID] != updated else { return }
        subagentTaskNamesByTab[tabID] = updated
    }

    func beginDetached(tabID: UUID) -> UUID {
        let generation = UUID()
        detachedInventories[tabID] = DetachedInventory(generation: generation, entries: [])
        return generation
    }

    func replaceDetached(tabID: UUID, generation: UUID, entries: [Entry]) {
        guard let inventory = detachedInventories[tabID], inventory.generation == generation else { return }
        let previous = Dictionary(inventory.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var unique: [String: Entry] = [:]
        for entry in entries {
            unique[entry.id] = Entry(
                id: entry.id, kind: entry.kind, description: entry.description,
                startedAt: previous[entry.id]?.startedAt ?? min(unique[entry.id]?.startedAt ?? entry.startedAt, entry.startedAt),
                expiresAt: nil
            )
        }
        let carried = unique.values.sorted {
            $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt
        }
        guard inventory.entries != carried else { return }
        detachedInventories[tabID] = DetachedInventory(generation: generation, entries: carried)
    }

    func endDetached(tabID: UUID, generation: UUID) {
        guard detachedInventories[tabID]?.generation == generation else { return }
        detachedInventories.removeValue(forKey: tabID)
    }

    func forget(tabID: UUID) {
        let removedInferred = entriesByTab.removeValue(forKey: tabID) != nil
        let removedLive = liveEntriesByTab.removeValue(forKey: tabID) != nil
        let removedDetached = detachedInventories.removeValue(forKey: tabID) != nil
        subagentTaskNamesByTab.removeValue(forKey: tabID)
        tasksDirectoriesByTab.removeValue(forKey: tabID)
        guard removedInferred || removedLive || removedDetached else { return }
        armExpiryTimer()
    }

    func reset() {
        entriesByTab.removeAll()
        liveEntriesByTab.removeAll()
        detachedInventories.removeAll()
        subagentTaskNamesByTab.removeAll()
        tasksDirectoriesByTab.removeAll()
        armExpiryTimer()
    }

    /// The ids in the tab's live list, nil when it has none.
    func liveTaskIDs(tabID: UUID) -> Set<String>? {
        liveEntriesByTab[tabID].map { Set($0.map(\.id)) }
    }

    func inFlight(tabID: UUID, now: Date = Date()) -> [Entry] {
        _ = revision
        let primary: [Entry]
        if let live = liveEntriesByTab[tabID] {
            let inferred = Dictionary(
                (entriesByTab[tabID] ?? []).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let subagentNames = subagentTaskNamesByTab[tabID] ?? [:]
            primary = live.map { entry in
                if let inferred = inferred[entry.id] { return entry.enriched(by: inferred) }
                return entry.named(by: entry.parentAgentID.flatMap { subagentNames[$0]?[entry.id] })
            }
        } else {
            primary = (entriesByTab[tabID] ?? []).filter { $0.isRunning(at: now) }
        }
        let tasksDirectories = tasksDirectoriesByTab[tabID] ?? []
        var seen = Set<String>()
        return (primary.map { $0.locatingOutput(in: tasksDirectories) } + (detachedInventories[tabID]?.entries ?? []))
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt }
    }

    /// Every tab with something still running, for the keep-awake reason set.
    ///
    /// One row per tab however many tasks it runs, so the kind and
    /// description are the oldest running task's — the one the tab has been
    /// held awake for longest — except that a tab running anything besides
    /// monitors names its oldest such task, so the row reads as a monitor
    /// only when monitors are all the tab runs. `count` is how many are
    /// running, `monitors` how many of those are monitors.
    var tabsWithBackgroundTasks: [(tabID: UUID, kind: Kind, description: String?, count: Int, monitors: Int)] {
        _ = revision
        let now = Date()
        return Set(entriesByTab.keys).union(liveEntriesByTab.keys).union(detachedInventories.keys).compactMap { tabID in
            let running = inFlight(tabID: tabID, now: now)
            guard let first = running.first(where: { $0.kind != .monitor }) ?? running.first else { return nil }
            return (tabID, first.kind, first.description, running.count, running.count { $0.kind == .monitor })
        }
    }

    /// One sleep to the next deadline rather than a poll, because an idle
    /// interval timer costs main-thread work every tick for the hours a
    /// persistent monitor can run (see docs/handoff-idle-cpu.md).
    private func armExpiryTimer() {
        expiryTimer?.cancel()
        expiryTimer = nil
        let now = Date()
        let deadlines = entriesByTab
            .filter { liveEntriesByTab[$0.key] == nil }
            .values.flatMap { $0 }
            .filter { $0.isRunning(at: now) }
            .map(\.deadline)
        guard let next = deadlines.min() else { return }
        expiryTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0)))
            guard !Task.isCancelled else { return }
            self?.revision &+= 1
            self?.armExpiryTimer()
        }
    }
}

private extension BackgroundTaskTracker.Entry {
    /// The cap wins over a longer declaration, so a task that declares an
    /// hour still stops holding the Mac after thirty minutes.
    var deadline: Date {
        let capped = startedAt.addingTimeInterval(BackgroundTaskTracker.hardCap)
        guard let expiresAt else { return capped }
        return min(expiresAt, capped)
    }

    func isRunning(at now: Date) -> Bool {
        deadline > now
    }

    /// The live list reports a `Monitor` as a plain command and carries no
    /// start time, so the transcript's reading of the same id fills both in.
    func enriched(by inferred: Self?) -> Self {
        guard let inferred else { return self }
        return Self(
            id: id,
            kind: inferred.kind,
            description: description ?? inferred.description,
            startedAt: min(startedAt, inferred.startedAt),
            expiresAt: inferred.expiresAt,
            parentAgentID: parentAgentID ?? inferred.parentAgentID,
            outputPath: outputPath ?? inferred.outputPath,
            derivesOutputPath: derivesOutputPath
        )
    }

    func named(by name: BackgroundTaskTracker.Name?) -> Self {
        guard let name else { return self }
        return Self(
            id: id,
            kind: name.kind,
            description: description ?? name.description,
            startedAt: startedAt,
            expiresAt: expiresAt,
            parentAgentID: parentAgentID,
            outputPath: outputPath,
            derivesOutputPath: derivesOutputPath
        )
    }

    /// A workflow writes no output file of its own.
    func locatingOutput(in tasksDirectories: [String]) -> Self {
        var located = self
        let derived = kind != .workflow && derivesOutputPath
            ? tasksDirectories.map { ($0 as NSString).appendingPathComponent("\(id).output") }
            : []
        var seen = Set<String>()
        located.outputPaths = ([outputPath].compactMap { $0 } + derived).filter { seen.insert($0).inserted }
        return located
    }
}
