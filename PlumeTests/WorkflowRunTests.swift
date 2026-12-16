import Foundation
import Testing
@testable import Plume

/// A `Workflow` run read from the files Claude Code 2.1.325 writes beside a
/// session: the launch on the call, the script's `meta`, the journal, the run
/// record, and the agents grouped by phase. The fixture is a trimmed copy of a
/// real two-phase, three-agent run.
@MainActor
struct WorkflowRunTests {
    private static let script = """
    export const meta = {
      name: 'fixture-demo',
      description: 'Tiny two-phase demo for a test fixture',
      phases: [
        { title: 'Survey', detail: 'two read-only haiku agents inspect README.md in parallel' },
        { title: 'Summarize', detail: 'one agent combines their results into one sentence' },
      ],
    }

    phase('Survey')
    const [wordCount, fileList] = await parallel([
      () => agent('Read README.md', {label: 'count-words', phase: 'Survey', model: 'haiku'}),
      () => agent('Read README.md', {label: 'list-files', phase: 'Survey', model: 'haiku'}),
    ])
    """

    private static let journal = """
    {"type":"launched"}
    {"type":"started","key":"v2:3c","agentId":"aa89","label":"count-words","phase":"Survey"}
    {"type":"started","key":"v2:52","agentId":"af63","label":"list-files","phase":"Survey"}
    {"type":"result","key":"v2:3c","agentId":"aa89","result":"5","toolsUsed":["Read"]}
    {"type":"result","key":"v2:52","agentId":"af63","result":"none","toolsUsed":["Read"]}
    {"type":"started","key":"v2:04","agentId":"a2ec","label":"summarize","phase":"Summarize"}

    """

    private static let record = """
    {"runId":"wf_2ee2eca6-562","taskId":"wij583rwd","agentCount":3,"summary":"Tiny two-phase demo for a test fixture",\
    "workflowName":"fixture-demo","status":"completed",\
    "phases":[{"title":"Survey","detail":"…"},{"title":"Summarize","detail":"…"}]}
    """

    private static let workflowToolUse = #"""
    {"type":"assistant","uuid":"a1","isSidechain":false,"message":{"role":"assistant","id":"m1","content":[{"type":"tool_use","id":"toolu_1","name":"Workflow","input":{"script":"export const meta = {\n  name: 'fixture-demo',\n  description: 'Tiny',\n}\n"}}]}}
    """#

    private static let workflowResult = #"""
    {"type":"user","uuid":"u1","isSidechain":false,"message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"Workflow launched in background. Task ID: wij583rwd\nRun ID: wf_2ee2eca6-562","is_error":false}]},"toolUseResult":{"status":"async_launched","taskId":"wij583rwd","taskType":"local_workflow","workflowName":"fixture-demo","runId":"wf_2ee2eca6-562","summary":"Tiny two-phase demo for a test fixture","transcriptDir":"/s/subagents/workflows/wf_2ee2eca6-562","scriptPath":"/s/workflows/scripts/fixture-demo-wf_2ee2eca6-562.js"}}
    """#

    private static func agentTranscript(_ id: String, finished: Bool) -> String {
        let user = #"{"type":"user","uuid":"u-\#(id)","isSidechain":true,"agentId":"\#(id)","message":{"role":"user","content":"Go"}}"#
        let assistant = #"{"type":"assistant","uuid":"a-\#(id)","isSidechain":true,"agentId":"\#(id)","message":{"role":"assistant","id":"m-\#(id)","content":[{"type":"text","text":"Reading"}],"stop_reason":"\#(finished ? "end_turn" : "tool_use")"}}"#
        return user + "\n" + assistant + "\n"
    }

    private static func meta(label: String, phase: String, stoppedByUser: Bool = false) -> String {
        #"{"agentType":"workflow-subagent","isBuiltIn":true,"description":"\#(label)","workflowPhase":"\#(phase)","model":"haiku","stoppedByUser":\#(stoppedByUser)}"#
    }

    private func write(_ text: String, to path: String) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// A session transcript with the run's files beside it, all but the run
    /// record unless `finished`.
    private func makeSession(
        finished: Bool,
        journal: String = journal,
        withoutFiles: Set<String> = [],
        stoppedByUser: Set<String> = []
    ) -> (root: URL, transcriptPath: String) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let transcriptPath = root.appending(path: "session.jsonl").path
        let session = root.appending(path: "session").path
        let run = session + "/subagents/workflows/wf_2ee2eca6-562"
        write(Self.workflowToolUse + "\n" + Self.workflowResult + "\n", to: transcriptPath)
        write(journal, to: run + "/journal.jsonl")
        for (id, label, phase) in [("aa89", "count-words", "Survey"), ("af63", "list-files", "Survey"), ("a2ec", "summarize", "Summarize")]
        where !withoutFiles.contains(id) {
            write(Self.agentTranscript(id, finished: id != "a2ec"), to: run + "/agent-\(id).jsonl")
            write(Self.meta(label: label, phase: phase, stoppedByUser: stoppedByUser.contains(id)), to: run + "/agent-\(id).meta.json")
        }
        write(Self.script, to: session + "/workflows/scripts/fixture-demo-wf_2ee2eca6-562.js")
        if finished { write(Self.record, to: session + "/workflows/wf_2ee2eca6-562.json") }
        return (root, transcriptPath)
    }

    private func readRun(
        transcriptPath: String,
        notification: SubagentParentSignal? = nil,
        isListedLive: Bool = false,
        now: Date = Date()
    ) -> WorkflowRun? {
        let launch = WorkflowLaunch(runID: "wf_2ee2eca6-562", taskID: "wij583rwd")
        guard let located = WorkflowRunReader.locate(launch, transcriptPath: transcriptPath) else { return nil }
        var cache = SubagentTranscriptCache()
        return WorkflowRunReader.read(
            located,
            transcriptPath: transcriptPath,
            notification: notification,
            isListedLive: isListedLive,
            now: now,
            transcript: { cache.transcript(atPath: $0) },
            descriptor: { cache.descriptor(forSubagentPath: $0) }
        )
    }

    // MARK: Launch

    @Test func aWorkflowCallCarriesTheRunItsResultLaunched() throws {
        let transcript = TranscriptParser.parse(Data((Self.workflowToolUse + "\n" + Self.workflowResult).utf8))
        guard case .toolCall(let call) = try #require(transcript.messages.first?.blocks.first) else {
            Issue.record("expected a tool call")
            return
        }
        #expect(call.workflowLaunch == WorkflowLaunch(
            runID: "wf_2ee2eca6-562",
            taskID: "wij583rwd",
            name: "fixture-demo",
            summary: "Tiny two-phase demo for a test fixture",
            transcriptDirectory: "/s/subagents/workflows/wf_2ee2eca6-562",
            scriptPath: "/s/workflows/scripts/fixture-demo-wf_2ee2eca6-562.js"
        ))
        #expect(call.summary == ToolCallSummary(
            name: "Workflow", detail: "fixture-demo", detailStyle: .prose, description: "Run the fixture-demo workflow", specificsStyle: .prose
        ))
    }

    @Test func theScannerFindsEachLaunchOnceAsEntriesArrive() {
        var scanner = WorkflowLaunch.Scanner()
        for entry in TranscriptParser.decodedEntries(in: Data(Self.workflowToolUse.utf8)) { scanner.consume(entry) }
        #expect(scanner.launches.isEmpty)
        for entry in TranscriptParser.decodedEntries(in: Data((Self.workflowResult + "\n" + Self.workflowResult).utf8)) {
            scanner.consume(entry)
        }
        #expect(scanner.launches.map(\.runID) == ["wf_2ee2eca6-562"])
        #expect(scanner.launches.first?.name == "fixture-demo")
    }

    /// An empty name or summary in the result is no name: the run takes the
    /// call's own, which this script's `meta` gives when the input has none.
    @Test func anEmptyNameFallsBackToTheCallsName() throws {
        let result = Self.workflowResult
            .replacingOccurrences(of: #""workflowName":"fixture-demo""#, with: #""workflowName":"""#)
            .replacingOccurrences(of: #""summary":"Tiny two-phase demo for a test fixture""#, with: #""summary":" ""#)
        let toolUse = Self.workflowToolUse.replacingOccurrences(of: #""input":{"#, with: #""input":{"name":"from-call","#)
        let transcript = TranscriptParser.parse(Data((toolUse + "\n" + result).utf8))
        guard case .toolCall(let call) = try #require(transcript.messages.first?.blocks.first) else {
            Issue.record("expected a tool call")
            return
        }
        #expect(call.workflowLaunch?.name == "from-call")
        #expect(call.workflowLaunch?.summary == nil)

        var scanner = WorkflowLaunch.Scanner()
        for entry in TranscriptParser.decodedEntries(in: Data((Self.workflowToolUse + "\n" + result).utf8)) {
            scanner.consume(entry)
        }
        #expect(scanner.launches.first?.name == "fixture-demo")
        #expect(scanner.launches.first?.summary == nil)
    }

    @Test func anAgentResultIsNotAWorkflowLaunch() {
        let line = #"{"type":"user","uuid":"u1","toolUseResult":{"status":"completed","agentId":"a1"}}"#
        let entry = Array(TranscriptParser.decodedEntries(in: Data(line.utf8))).first
        #expect(entry?.toolUseResult?.agentID == "a1")
        #expect(entry?.toolUseResult?.workflowLaunch == nil)
    }

    @Test func theSummaryNamesTheWorkflowHoweverTheCallNamesIt() {
        let byName = ToolCallSummary(name: "Workflow", input: ["name": .string("review-pr")])
        let byPath = ToolCallSummary(name: "Workflow", input: [
            "scriptPath": .string("/s/workflows/scripts/fixture-demo-wf_2ee2eca6-562.js"),
        ])
        let byOwnScript = ToolCallSummary(name: "Workflow", input: ["scriptPath": .string("/tmp/audit.js")])
        #expect(byName.detail == "review-pr")
        #expect(byPath.detail == "fixture-demo")
        #expect(byOwnScript.detail == "audit")
        #expect(ToolCallSummary(name: "Workflow", input: [:]).detail == nil)
    }

    // MARK: Files

    @Test func theScriptMetaGivesNameDescriptionAndPhaseOrder() {
        let meta = WorkflowScriptMeta(script: Self.script)
        #expect(meta?.name == "fixture-demo")
        #expect(meta?.description == "Tiny two-phase demo for a test fixture")
        #expect(meta?.phaseTitles == ["Survey", "Summarize"])
    }

    @Test func onlyTheMetaObjectsOwnKeysNameTheWorkflow() {
        let script = """
        export const meta = {
          inputs: { name: 'target', description: 'The branch to review' },
          name: 'review-pr',
          steps: [{ description: 'nested' }],
          description: 'Reviews a pull request',
        }
        """
        let meta = WorkflowScriptMeta(script: script)
        #expect(meta?.name == "review-pr")
        #expect(meta?.description == "Reviews a pull request")
        let nestedOnly = WorkflowScriptMeta(script: "export const meta = { inputs: { name: 'x' }, phases: [{ title: 'A' }] }")
        #expect(nestedOnly?.name == nil)
        #expect(nestedOnly?.phaseTitles == ["A"])
    }

    @Test func aScriptWithNoMetaReadsAsNothing() {
        #expect(WorkflowScriptMeta(script: "phase('A')\nawait agent('x')") == nil)
        #expect(WorkflowScriptMeta(script: "export const meta = { name: 'broken'") == nil)
    }

    @Test func theJournalListsStartsInOrderAndCountsResults() {
        let journal = WorkflowJournal(data: Data((Self.journal + "not json\n").utf8))
        #expect(journal.started.map(\.id) == ["aa89", "af63", "a2ec"])
        #expect(journal.started.map(\.label) == ["count-words", "list-files", "summarize"])
        #expect(journal.started.map(\.phase) == ["Survey", "Survey", "Summarize"])
        #expect(journal.finished == ["aa89", "af63"])
    }

    @Test func theRunRecordDecodes() {
        let record = WorkflowRunRecord.decode(Data(Self.record.utf8))
        #expect(record?.status == "completed")
        #expect(record?.agentCount == 3)
        #expect(record?.phases?.compactMap(\.title) == ["Survey", "Summarize"])
        #expect(WorkflowRunRecord.decode(Data("[]".utf8)) == nil)
    }

    // MARK: Grouping and status

    private func agent(_ id: String) -> SubagentTranscript {
        SubagentTranscript(id: id, transcript: Transcript(), modifiedAt: nil)
    }

    @Test func phasesFollowTheGivenOrderThenFirstAppearance() {
        let phases = WorkflowRun.grouping(
            [(agent("1"), "Build"), (agent("2"), nil), (agent("3"), "Survey"), (agent("4"), "Build")],
            order: ["Survey", "Unused", "Build"]
        )
        #expect(phases.map(\.title) == ["Survey", "Build", nil])
        #expect(phases.map { $0.agents.map(\.id) } == [["3"], ["1", "4"], ["2"]])
    }

    @Test func aPhaseTitleGivenTwiceGroupsOnce() {
        let phases = WorkflowRun.grouping(
            [(agent("1"), "Survey"), (agent("2"), "Build")],
            order: ["Survey", "Build", "Survey"]
        )
        #expect(phases.map(\.title) == ["Survey", "Build"])
        #expect(phases.map(\.id) == ["Survey", "Build"])
        #expect(phases.flatMap(\.agents).map(\.id) == ["1", "2"])
    }

    @Test func theNotificationOutranksTheRecord() {
        #expect(WorkflowRun.status(notification: nil, recordStatus: nil) == .working)
        #expect(WorkflowRun.status(notification: .launched, recordStatus: nil) == .working)
        #expect(WorkflowRun.status(notification: nil, recordStatus: "completed") == .done)
        #expect(WorkflowRun.status(notification: nil, recordStatus: "failed") == .error)
        #expect(WorkflowRun.status(notification: .failed, recordStatus: "completed") == .error)
        #expect(WorkflowRun.status(notification: .stopped, recordStatus: nil) == .interrupted)
    }

    @Test func anUnknownRecordStatusKeepsTheRunGoing() {
        #expect(WorkflowRun.status(notification: nil, recordStatus: "succeeded") == .done)
        #expect(WorkflowRun.status(notification: nil, recordStatus: "cancelled") == .interrupted)
        #expect(WorkflowRun.status(notification: nil, recordStatus: "paused") == .working)
        #expect(WorkflowRun.status(notification: .completed, recordStatus: "paused") == .done)
    }

    @Test func theFinishedCountFollowsTheAgentsStatuses() {
        var run = WorkflowRun(
            id: "wf_1", status: .working,
            phases: [WorkflowRun.Phase(title: nil, agents: [agent("1"), agent("2")])],
            totalCount: 3
        )
        run.phases[0].agents[0].status = .done
        #expect(run.countText == "1/3")
        run.phases[0].agents[1].status = .interrupted
        #expect(run.countText == "2/3")
        run.phases[0].agents[1].status = .working
        #expect(run.finishedCount == 1)
    }

    // MARK: Reading a run

    @Test func aRunningRunGroupsItsAgentsAndCountsTheFinishedOnes() throws {
        let session = makeSession(finished: false)
        defer { try? FileManager.default.removeItem(at: session.root) }

        let run = try #require(readRun(transcriptPath: session.transcriptPath))
        #expect(run.status == .working)
        #expect(run.title == "fixture-demo")
        #expect(run.description == "Tiny two-phase demo for a test fixture")
        #expect(run.countText == "2/3")
        #expect(run.phases.map(\.title) == ["Survey", "Summarize"])
        #expect(run.agents.map(\.title) == ["count-words", "list-files", "summarize"])
        #expect(run.agents.map(\.status) == [.done, .done, .working])
        #expect(run.agents.first?.descriptor?.agentType == nil)
    }

    @Test func aFinishedRunStopsAnAgentThatNeverReported() throws {
        let session = makeSession(finished: true)
        defer { try? FileManager.default.removeItem(at: session.root) }

        let run = try #require(readRun(transcriptPath: session.transcriptPath, notification: .completed))
        #expect(run.status == .done)
        #expect(run.totalCount == 3)
        #expect(run.agents.last?.status == .done)
        #expect(run.finishedCount == 3)
    }

    /// An agent with no `result` of its own takes a settled run's outcome.
    @Test func aSettledRunsOutcomeReachesAnAgentThatNeverReported() throws {
        let session = makeSession(finished: false)
        let stopped = makeSession(finished: false, stoppedByUser: ["a2ec"])
        let unstarted = makeSession(finished: false, withoutFiles: ["a2ec"])
        defer {
            for root in [session.root, stopped.root, unstarted.root] { try? FileManager.default.removeItem(at: root) }
        }

        let failed = try #require(readRun(transcriptPath: session.transcriptPath, notification: .failed))
        #expect(failed.agents.map(\.status) == [.done, .done, .error])
        #expect(failed.countText == "3/3")
        let interrupted = try #require(readRun(transcriptPath: session.transcriptPath, notification: .stopped))
        #expect(interrupted.agents.last?.status == .interrupted)
        #expect(interrupted.finishedCount == 3)
        let stoppedRun = try #require(readRun(transcriptPath: stopped.transcriptPath, notification: .completed))
        #expect(stoppedRun.agents.last?.status == .interrupted)
        let unstartedRun = try #require(readRun(transcriptPath: unstarted.transcriptPath, notification: .completed))
        #expect(unstartedRun.agents.last?.status == .done)

        let running = try #require(readRun(transcriptPath: session.transcriptPath))
        #expect(running.finishedCount == 2)
    }

    /// The sidecar's flag keeps a stopped agent's `result` from reading as a
    /// real finish, as it does for a plain subagent.
    @Test func anAgentTheUserStoppedKeepsItsSidecarsFlag() throws {
        let journal = Self.journal + #"{"type":"result","key":"v2:04","agentId":"a2ec","result":""}"# + "\n"
        let stopped = makeSession(finished: false, journal: journal, stoppedByUser: ["a2ec"])
        let reported = makeSession(finished: false, journal: journal)
        defer {
            try? FileManager.default.removeItem(at: stopped.root)
            try? FileManager.default.removeItem(at: reported.root)
        }

        let stoppedAgent = try #require(readRun(transcriptPath: stopped.transcriptPath)?.agents.last)
        let reportedAgent = try #require(readRun(transcriptPath: reported.transcriptPath)?.agents.last)
        #expect(stoppedAgent.descriptor?.stoppedByUser == true)
        #expect(reportedAgent.status == .done)
        #expect(stoppedAgent.status == .interrupted)
    }

    @Test func anAgentStartedBeforeItsFileExistsShowsAsWorking() throws {
        let session = makeSession(finished: false, withoutFiles: ["a2ec"])
        defer { try? FileManager.default.removeItem(at: session.root) }

        let run = try #require(readRun(transcriptPath: session.transcriptPath))
        let agent = try #require(run.agents.last)
        #expect(agent.id == "a2ec")
        #expect(agent.title == "summarize")
        #expect(agent.status == .working)
        #expect(run.phases.map(\.title) == ["Survey", "Summarize"])
        #expect(run.totalCount == 3)

        var cache = WorkflowRunCache()
        let read = cache.read(
            [WorkflowLaunch(runID: "wf_2ee2eca6-562", taskID: "wij583rwd")],
            transcriptPath: session.transcriptPath,
            spawnResults: SubagentSpawnResults()
        )
        #expect(read.watchPaths.contains { $0.hasSuffix("/wf_2ee2eca6-562/agent-a2ec.jsonl") })
        #expect(read.watchPaths.contains { $0.hasSuffix("/wf_2ee2eca6-562/journal.jsonl") })
    }

    @Test func aRunNotWrittenYetIsWatchedForItsJournal() {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transcriptPath = root.appending(path: "session.jsonl").path
        write(Self.workflowToolUse, to: transcriptPath)

        var cache = WorkflowRunCache()
        let read = cache.read(
            [WorkflowLaunch(runID: "wf_2ee2eca6-562", taskID: "wij583rwd")],
            transcriptPath: transcriptPath,
            spawnResults: SubagentSpawnResults()
        )
        #expect(read.runs.isEmpty)
        #expect(read.watchPaths == [root.appending(path: "session/subagents/workflows/wf_2ee2eca6-562/journal.jsonl").path])
    }

    @Test func aRunNothingHasWrittenToForHalfAnHourReadsAsInterrupted() throws {
        let session = makeSession(finished: false)
        defer { try? FileManager.default.removeItem(at: session.root) }

        let live = try #require(readRun(transcriptPath: session.transcriptPath))
        let staleAt = try #require(live.staleAt)
        #expect(live.status == .working)
        #expect(staleAt > Date().addingTimeInterval(WorkflowRun.staleAfter - 60))

        let stale = try #require(readRun(transcriptPath: session.transcriptPath, now: staleAt))
        #expect(stale.status == .interrupted)
        #expect(stale.agents.map(\.status) == [.done, .done, .interrupted])

        let finished = try #require(readRun(transcriptPath: session.transcriptPath, notification: .completed, now: staleAt))
        #expect(finished.status == .done)
        #expect(finished.staleAt == nil)
    }

    /// A session moved since the launch keeps its runs beside it, so a named
    /// directory or script that is gone falls back to the derived one.
    @Test func theLaunchsOwnDirectoryAndScriptWinWhileTheyExist() throws {
        let session = makeSession(finished: false)
        let elsewhere = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: session.root)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        let derived = session.root.appending(path: "session/subagents/workflows/wf_2ee2eca6-562").path
        let named = elsewhere.appending(path: "run").path
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: derived, toPath: named)
        let script = elsewhere.appending(path: "own.js").path
        write(Self.script.replacingOccurrences(of: "fixture-demo", with: "own-script"), to: script)

        let launch = WorkflowLaunch(runID: "wf_2ee2eca6-562", transcriptDirectory: named, scriptPath: script)
        #expect(WorkflowRunReader.locate(launch, transcriptPath: session.transcriptPath)?.directory == named)
        let sessionDirectory = WorkflowRunReader.sessionDirectory(forTranscriptPath: session.transcriptPath)
        #expect(WorkflowRunReader.scriptMeta(launch, sessionDirectory: sessionDirectory)?.name == "own-script")

        let gone = WorkflowLaunch(runID: "wf_2ee2eca6-562", transcriptDirectory: "/nonexistent/run", scriptPath: "/nonexistent/x.js")
        #expect(WorkflowRunReader.locate(gone, transcriptPath: session.transcriptPath)?.directory == derived)
        #expect(WorkflowRunReader.scriptMeta(gone, sessionDirectory: sessionDirectory)?.name == "fixture-demo")
    }

    @Test func aSettledRunRereadsWhenAnAgentsSidecarChanges() throws {
        let session = makeSession(finished: true)
        defer { try? FileManager.default.removeItem(at: session.root) }
        let launches = [WorkflowLaunch(runID: "wf_2ee2eca6-562", taskID: "wij583rwd")]
        let results = SubagentSpawnResults()

        var cache = WorkflowRunCache()
        let first = cache.read(launches, transcriptPath: session.transcriptPath, spawnResults: results)
        #expect(first.runs.values.first?.agents.last?.status == .done)

        let sidecar = session.root.appending(path: "session/subagents/workflows/wf_2ee2eca6-562/agent-a2ec.meta.json").path
        write(Self.meta(label: "summarize", phase: "Summarize", stoppedByUser: true) + " ", to: sidecar)
        let second = cache.read(launches, transcriptPath: session.transcriptPath, spawnResults: results)
        #expect(second.runs.values.first?.agents.last?.status == .interrupted)
    }

    /// The CLI's live list vouches for a headless run, so silence alone
    /// never stops it; without a list, or off it, the time cap still does.
    @Test func aRunTheLiveListHoldsNeverGoesStale() throws {
        let session = makeSession(finished: false)
        defer { try? FileManager.default.removeItem(at: session.root) }
        let later = Date().addingTimeInterval(WorkflowRun.staleAfter + 60)

        let listed = try #require(readRun(transcriptPath: session.transcriptPath, isListedLive: true, now: later))
        #expect(listed.status == .working)
        #expect(listed.staleAt == nil)
        #expect(listed.agents.last?.status == .working)

        let launches = [WorkflowLaunch(runID: "wf_2ee2eca6-562", taskID: "wij583rwd")]
        var cache = WorkflowRunCache()
        let live = cache.read(
            launches, transcriptPath: session.transcriptPath, spawnResults: SubagentSpawnResults(),
            liveTaskIDs: ["wij583rwd"], now: later
        )
        #expect(live.runs.values.first?.status == .working)
        #expect(live.nextReadAt == nil)
        let unlisted = cache.read(
            launches, transcriptPath: session.transcriptPath, spawnResults: SubagentSpawnResults(),
            liveTaskIDs: [], now: later
        )
        #expect(unlisted.runs.values.first?.status == .interrupted)
        let noList = cache.read(launches, transcriptPath: session.transcriptPath, spawnResults: SubagentSpawnResults(), now: later)
        #expect(noList.runs.values.first?.status == .interrupted)
    }

    @Test func aSettledRunsAgentsAreWatchedOnlyThroughTheGrace() throws {
        let session = makeSession(finished: true)
        defer { try? FileManager.default.removeItem(at: session.root) }
        let launches = [WorkflowLaunch(runID: "wf_2ee2eca6-562", taskID: "wij583rwd")]
        let now = Date()

        var cache = WorkflowRunCache()
        let settled = cache.read(launches, transcriptPath: session.transcriptPath, spawnResults: SubagentSpawnResults(), now: now)
        #expect(settled.watchPaths.contains { $0.hasSuffix("/agent-a2ec.meta.json") })
        #expect(settled.watchPaths.contains { $0.hasSuffix("/agent-a2ec.jsonl") })
        #expect(settled.nextReadAt == now + WorkflowRunCache.settledGrace)

        let after = now + WorkflowRunCache.settledGrace + 1
        let past = cache.read(launches, transcriptPath: session.transcriptPath, spawnResults: SubagentSpawnResults(), now: after)
        #expect(past.watchPaths.isEmpty)
        #expect(past.nextReadAt == nil)
        let sidecar = session.root.appending(path: "session/subagents/workflows/wf_2ee2eca6-562/agent-a2ec.meta.json")
        // In place, since a new file would change the directory's own stamp.
        try (Self.meta(label: "summarize", phase: "Summarize", stoppedByUser: true) + " ")
            .write(to: sidecar, atomically: false, encoding: .utf8)
        let unstamped = cache.read(launches, transcriptPath: session.transcriptPath, spawnResults: SubagentSpawnResults(), now: after)
        #expect(unstamped.runs.values.first?.agents.last?.status == .done)
    }

    @Test func aRunWithNoDirectoryReadsAsNothing() {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        write(Self.workflowToolUse, to: root.appending(path: "session.jsonl").path)

        #expect(readRun(transcriptPath: root.appending(path: "session.jsonl").path) == nil)
        #expect(WorkflowRunReader.locate(WorkflowLaunch(runID: "../x"), transcriptPath: "/s/session.jsonl") == nil)
    }

    @Test func theStoreKeepsWorkflowAgentsOutOfTheSubagentList() async {
        let session = makeSession(finished: false)
        defer { try? FileManager.default.removeItem(at: session.root) }
        let store = TranscriptStore(debounce: .milliseconds(10), isTabLive: { _ in true })
        let tab = UUID()
        defer { store.stopWatching(tabID: tab) }

        store.watch(tabID: tab, transcriptPath: session.transcriptPath)
        await waitUntil(store) { store.transcript(forTab: tab) != nil }

        #expect(store.subagents(forTab: tab).isEmpty)
        #expect(store.workflowRuns(forTab: tab)["wf_2ee2eca6-562"]?.agents.count == 3)
    }

    /// An agent's sidecar can change after the record settles its run, and
    /// the watch kept through the grace reads it.
    @Test func theStoreSeesAnAgentStoppedAfterItsRunSettled() async {
        let session = makeSession(finished: true)
        defer { try? FileManager.default.removeItem(at: session.root) }
        let store = TranscriptStore(debounce: .milliseconds(10), isTabLive: { _ in true })
        let tab = UUID()
        defer { store.stopWatching(tabID: tab) }
        let lastAgent = { store.workflowRuns(forTab: tab)["wf_2ee2eca6-562"]?.agents.last?.status }

        store.watch(tabID: tab, transcriptPath: session.transcriptPath)
        await waitUntil(store) { lastAgent() == .done }
        let sidecar = session.root.appending(path: "session/subagents/workflows/wf_2ee2eca6-562/agent-a2ec.meta.json").path
        write(Self.meta(label: "summarize", phase: "Summarize", stoppedByUser: true) + " ", to: sidecar)
        await waitUntil(store) { lastAgent() == .interrupted }

        #expect(store.workflowRuns(forTab: tab)["wf_2ee2eca6-562"]?.countText == "3/3")
    }

    /// A dormant tab settles a running run's working agent, and the count
    /// follows it.
    @Test func theStoresSettledRunCountsTheAgentsItSettled() async {
        let session = makeSession(finished: false)
        defer { try? FileManager.default.removeItem(at: session.root) }
        let store = TranscriptStore(debounce: .milliseconds(10), isTabLive: { _ in false })
        let tab = UUID()
        defer { store.stopWatching(tabID: tab) }

        store.watch(tabID: tab, transcriptPath: session.transcriptPath)
        await waitUntil(store) { store.workflowRuns(forTab: tab)["wf_2ee2eca6-562"] != nil }
        let run = store.workflowRuns(forTab: tab)["wf_2ee2eca6-562"]
        #expect(run?.status == .interrupted)
        #expect(run?.agents.last?.status == .interrupted)
        #expect(run?.countText == "3/3")
    }

    private func waitUntil(_ store: TranscriptStore, _ condition: @escaping () -> Bool) async {
        guard !condition() else { return }
        await withCheckedContinuation { continuation in
            var resumed = false
            store.didRead = { _ in
                guard !resumed, condition() else { return }
                resumed = true
                continuation.resume()
            }
        }
        store.didRead = nil
    }

    // MARK: Home

    @Test func aWorkflowChipCountsItsFinishedAgents() {
        var done = agent("1")
        done.status = .done
        var alsoDone = agent("2")
        alsoDone.status = .done
        let run = WorkflowRun(
            id: "wf_1", taskID: "wij583rwd", name: "fixture-demo", description: nil,
            status: .working, phases: [WorkflowRun.Phase(title: nil, agents: [done, alsoDone, agent("3")])], totalCount: 3
        )
        let items = HomeSideWork.items(
            subagents: [],
            hasSettled: { _ in false },
            backgroundTasks: [
                BackgroundTaskTracker.Entry(id: "wij583rwd", kind: .workflow, startedAt: Date(), expiresAt: nil),
                BackgroundTaskTracker.Entry(id: "other", kind: .workflow, description: "lint", startedAt: Date(), expiresAt: nil),
            ],
            workflowRuns: [run]
        )
        #expect(items.map(\.detail) == ["fixture-demo · 2/3", "lint"])
    }
}
