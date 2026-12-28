import Testing
import Foundation
import SwiftData
import Synchronization
@testable import Plume

@MainActor
struct TranscriptStoreTests {
    private func makeTempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to url: URL) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func append(_ text: String, to url: URL) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(text.data(using: .utf8) ?? Data())
    }

    private func userLine(_ text: String) -> String {
        "{\"type\":\"user\",\"uuid\":\"\(UUID().uuidString)\",\"isSidechain\":false,\"message\":{\"role\":\"user\",\"content\":\"\(text)\"}}\n"
    }

    /// Waits on the store's own read signal rather than a wall clock. The
    /// corpus suites saturate every core for tens of seconds, so any deadline
    /// short enough to be useful is one a parallel run can blow through.
    private func waitUntil(
        _ store: TranscriptStore,
        _ condition: @escaping () -> Bool
    ) async {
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

    @Test func watchingAFileReadsItsParsedTranscript() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(userLine("Hello there"), to: path)

        let store = TranscriptStore(debounce: .milliseconds(10))
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)

        await waitUntil(store) { store.transcript(forTab: tab)?.messages.count == 1 }
        #expect(store.transcript(forTab: tab)?.messages.count == 1)
    }

    @Test func aMissingFileIsReportedUntilItIsWritten() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "\(UUID().uuidString).jsonl")
        let store = TranscriptStore(debounce: .milliseconds(10), projectsDirectory: dir)
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)

        await waitUntil(store) { store.missingTranscripts.contains(tab) }
        #expect(store.transcript(forTab: tab) == nil)

        store.stopWatching(tabID: tab)
        write(userLine("Hello there"), to: path)
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.transcript(forTab: tab) != nil }
        #expect(!store.missingTranscripts.contains(tab))
    }

    @Test func linearToolCallsReachTheActivitySinkAndAreForgottenOnStop() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(
            "{\"type\":\"assistant\",\"uuid\":\"a1\",\"isSidechain\":false,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"mcp__linear__get_issue\",\"input\":{\"id\":\"PLUME-102\"}}]}}\n",
            to: path
        )
        let sink = RecordingLinearSink()
        let store = TranscriptStore(debounce: .milliseconds(10), linearActivity: sink)
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)

        await waitUntil(store) { sink.evidence[tab] != nil }
        #expect(sink.evidence[tab]?.map(\.identifier) == ["PLUME-102"])

        store.stopWatching(tabID: tab)
        #expect(sink.evidence[tab] == nil)
    }

    @Test func proseReferencesReachTheirStores() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(userLine("Look at PLUME-318 and https://github.com/ryanmoelter/plume/pull/7"), to: path)
        let sink = RecordingLinearSink()
        let pulls = LinkedPullRequestStore(run: { _ in Data() })
        let store = TranscriptStore(debounce: .milliseconds(10), linearActivity: sink, linkedPullRequests: pulls)
        let task = WorkTask(title: "T", orderIndex: 0)
        let taskTab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        task.tabs = [taskTab]
        store.watch(tabID: taskTab.id, transcriptPath: path.path)

        await waitUntil(store) { sink.mentions[taskTab.id] != nil }
        #expect(sink.mentions[taskTab.id] == ["PLUME-318"])
        #expect(pulls.references(for: taskTab) == [PullRequestReference(owner: "ryanmoelter", repo: "plume", number: 7)])

        store.stopWatching(tabID: taskTab.id)
        #expect(sink.mentions[taskTab.id] == nil)
        #expect(pulls.references(for: taskTab).isEmpty)
    }

    @Test func appendingALineUpdatesTheTranscriptAfterTheDebounce() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(userLine("First"), to: path)

        let store = TranscriptStore(debounce: .milliseconds(10))
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.transcript(forTab: tab)?.messages.count == 1 }
        #expect(store.transcript(forTab: tab)?.messages.count == 1)

        append(userLine("Second"), to: path)

        await waitUntil(store) { store.transcript(forTab: tab)?.messages.count == 2 }
        #expect(store.transcript(forTab: tab)?.messages.count == 2)
    }

    @Test func rePointingATabReplacesTheWatch() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let firstPath = dir.appending(path: "first.jsonl")
        let secondPath = dir.appending(path: "second.jsonl")
        write(userLine("From first"), to: firstPath)
        write(userLine("From second") + userLine("Also second"), to: secondPath)

        let changesSeen = Mutex(0)
        let store = TranscriptStore(debounce: .milliseconds(10), sleep: { _ in changesSeen.withLock { $0 += 1 } })
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: firstPath.path)
        await waitUntil(store) { store.transcript(forTab: tab)?.messages.count == 1 }
        #expect(store.transcript(forTab: tab)?.messages.count == 1)

        store.watch(tabID: tab, transcriptPath: secondPath.path)
        await waitUntil(store) { store.transcript(forTab: tab)?.messages.count == 2 }
        #expect(store.transcript(forTab: tab)?.messages.count == 2)

        // Another watch of the old file reports each change. Once it has
        // reported a second one, a leaked watch has seen the first.
        for _ in 0..<2 {
            let watcher = await withCheckedContinuation { continuation in
                var watcher: FileWatcher?
                watcher = FileWatcher(url: firstPath, createsFile: false) {
                    guard let reported = watcher else { return }
                    watcher = nil
                    continuation.resume(returning: reported)
                }
                watcher?.start()
                append(userLine("Ignored"), to: firstPath)
            }
            watcher.stop()
        }
        #expect(changesSeen.withLock { $0 } == 0)
        #expect(store.transcript(forTab: tab)?.messages.count == 2)
    }

    /// `watch` is called again on every hook event for a tab. Re-reading on
    /// those calls bypassed the debounce and kept a core busy re-parsing a
    /// file nothing had written to.
    @Test func rewatchingTheSamePathDoesNotReparse() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "session.jsonl")
        write(userLine("first"), to: url)

        let store = TranscriptStore(debounce: .milliseconds(50))
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: url.path)
        await waitUntil(store) { store.transcript(forTab: tab)?.messages.count == 1 }
        #expect(store.transcript(forTab: tab)?.messages.count == 1)

        // Change the file behind the store's back, then re-watch the same
        // path. A re-parse here would pick the new line up immediately.
        write(userLine("first") + "\n" + userLine("second"), to: url)
        for _ in 0..<20 {
            store.watch(tabID: tab, transcriptPath: url.path)
        }
        #expect(
            store.transcript(forTab: tab)?.messages.count == 1,
            "re-watching the same path re-parsed instead of leaving it to the watcher"
        )

        // The watcher still delivers it, on the debounce.
        await waitUntil(store) { store.transcript(forTab: tab)?.messages.count == 2 }
        #expect(store.transcript(forTab: tab)?.messages.count == 2)
    }

    @Test func stopWatchingDropsTheTranscript() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(userLine("Hello"), to: path)

        let store = TranscriptStore(debounce: .milliseconds(10))
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.transcript(forTab: tab) != nil }
        #expect(store.transcript(forTab: tab) != nil)

        store.stopWatching(tabID: tab)
        #expect(store.transcript(forTab: tab) == nil)
    }

    /// Rows shaped like Claude Code's: the CLI stamps each one with its shell's
    /// persistent directory, so a `cd` that outlives its Bash call shows up as
    /// a new `cwd` on the rows after it.
    private func rowLine(type: String, cwd: String) -> String {
        "{\"type\":\"\(type)\",\"uuid\":\"\(UUID().uuidString)\",\"isSidechain\":false,\"cwd\":\"\(cwd)\",\"message\":{\"role\":\"\(type)\",\"content\":\"x\"}}\n"
    }

    @Test func aHiddenTabFollowsItsTranscriptCwdIntoAWorktreeAndBack() async throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let task = TaskStore.createTask(in: ModelContext(container), siblings: [])
        task.tabs[0].workingDirectoryPath = "/repo"
        let tab = task.tabs[0]

        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(rowLine(type: "user", cwd: "/repo"), to: path)

        let directories = TabDirectoryStore()
        let store = TranscriptStore(debounce: .milliseconds(10))
        store.onWorkingDirectoryChanged = { _, directory in directories.setDirectory(directory, forTab: tab) }
        store.watch(tabID: tab.id, transcriptPath: path.path)
        await waitUntil(store) { directories.directory(for: tab) == "/repo" }

        append(rowLine(type: "assistant", cwd: "/repo/.worktrees/feature"), to: path)
        await waitUntil(store) { directories.directory(for: tab) == "/repo/.worktrees/feature" }
        #expect(tab.workingDirectoryPath == "/repo/.worktrees/feature")

        append(rowLine(type: "assistant", cwd: "/repo"), to: path)
        await waitUntil(store) { directories.directory(for: tab) == "/repo" }
        #expect(tab.workingDirectoryPath == "/repo")
    }

    @Test func anUnwatchedTabReturnsNil() {
        let store = TranscriptStore(debounce: .milliseconds(10))
        #expect(store.transcript(forTab: UUID()) == nil)
    }

    @Test func subagentsAreEnumeratedFromTheSubagentsDirectory() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(userLine("Main session"), to: path)

        let subagentsDir = dir.appending(path: "session/subagents")
        let firstSubagent = subagentsDir.appending(path: "agent-abc123.jsonl")
        let secondSubagent = subagentsDir.appending(path: "agent-def456.jsonl")
        write(userLine("Subagent one"), to: firstSubagent)
        write(userLine("Subagent two") + userLine("More"), to: secondSubagent)

        let store = TranscriptStore(debounce: .milliseconds(10))
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.subagents(forTab: tab).count == 2 }

        let subagents = store.subagents(forTab: tab)
        #expect(subagents.count == 2)
        #expect(Set(subagents.map(\.id)) == ["abc123", "def456"])

        let second = subagents.first { $0.id == "def456" }
        #expect(second?.transcript.messages.count == 2)
        #expect(subagents.allSatisfy { $0.modifiedAt != nil })
    }

    @Test func aTabWithNoTranscriptHasNoSubagents() {
        let store = TranscriptStore(debounce: .milliseconds(10))
        #expect(store.subagents(forTab: UUID()).isEmpty)
    }

    /// The subagent transcript is all sidechain lines, so this also covers the
    /// store parsing them with `includeSidechain`.
    @Test func aSubagentIsDescribedAndScoredFromItsSidecar() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(userLine("Main session"), to: path)

        let subagentsDir = dir.appending(path: "session/subagents")
        write(
            "{\"type\":\"assistant\",\"uuid\":\"a1\",\"isSidechain\":true,\"message\":{\"role\":\"assistant\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"Here is the report.\"}]}}\n",
            to: subagentsDir.appending(path: "agent-abc123.jsonl")
        )
        write(
            "{\"agentType\":\"Explore\",\"description\":\"Find the leak\",\"toolUseId\":\"toolu_1\"}",
            to: subagentsDir.appending(path: "agent-abc123.meta.json")
        )

        let store = TranscriptStore(debounce: .milliseconds(10))
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.subagents(forTab: tab).count == 1 }

        let subagent = store.subagents(forTab: tab).first
        #expect(subagent?.title == "Explore: Find the leak")
        #expect(subagent?.status == .done)
        #expect(subagent?.transcript.messages.count == 1)
    }

    /// A subagent writes only its own file, so without a watcher per subagent
    /// the list would go stale until the main transcript happened to change.
    @Test func aSubagentsOwnWriteRefreshesTheList() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(userLine("Main session"), to: path)

        let subagentPath = dir.appending(path: "session/subagents/agent-abc123.jsonl")
        let working = "{\"type\":\"assistant\",\"uuid\":\"a1\",\"isSidechain\":true,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{}}]}}\n"
        write(working, to: subagentPath)

        let store = TranscriptStore(debounce: .milliseconds(10), isTabLive: { _ in true })
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.subagents(forTab: tab).first?.status == .working }
        #expect(store.subagents(forTab: tab).first?.status == .working)

        // Only the subagent's file changes — the main transcript is untouched.
        append(
            "{\"type\":\"assistant\",\"uuid\":\"a2\",\"isSidechain\":true,\"message\":{\"role\":\"assistant\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"Report.\"}]}}\n",
            to: subagentPath
        )

        await waitUntil(store) { store.subagents(forTab: tab).first?.status == .done }
        #expect(
            store.subagents(forTab: tab).first?.status == .done,
            "a subagent's own write did not refresh the list"
        )
    }

    @Test func aSubagentsWriteReparsesOnlyThatSubagent() async throws {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = SubagentFixture(directory: dir, subagentCount: 20, linesPerSubagent: 6, parentLines: 6)
        try fixture.write()

        let store = TranscriptStore(debounce: .milliseconds(10), isTabLive: { _ in true })
        let tab = UUID()
        var reads: [(stats: SubagentTranscriptCache.Stats, reusedParent: Bool)] = []
        store.didParseSubagents = { _, stats, reusedParent in reads.append((stats, reusedParent)) }
        store.watch(tabID: tab, transcriptPath: fixture.parentPath.path)
        await waitUntil(store) { store.subagents(forTab: tab).count == 20 }
        #expect(reads.first?.stats.fullParses == 20)

        reads.removeAll()
        try fixture.append(SubagentFixture.assistantText("fresh"), to: fixture.subagentPath(7))
        await waitUntil(store) {
            store.subagents(forTab: tab).first { $0.id == "a00007" }?.transcript.messages.last?.blocks
                .contains(.markdown("fresh")) ?? false
        }

        let read = try #require(reads.last)
        #expect(read.stats == .init(reused: 19, appended: 1, fullParses: 0))
        #expect(read.reusedParent)
        store.stopAll()
    }

    /// Without a sidecar the description comes from the parent's spawning
    /// tool call, matched to the agent id its result reports.
    @Test func aSubagentWithNoSidecarIsDescribedFromTheParent() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        let spawn = "{\"type\":\"assistant\",\"uuid\":\"a1\",\"isSidechain\":false,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"Task\",\"input\":{\"description\":\"Check the parser\",\"subagent_type\":\"Explore\"}}]}}\n"
        let launched = "{\"type\":\"user\",\"uuid\":\"u1\",\"isSidechain\":false,\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":\"Async agent launched successfully.\\nagentId: abc123\"}]}}\n"
        write(spawn + launched, to: path)

        write(
            "{\"type\":\"assistant\",\"uuid\":\"s1\",\"isSidechain\":true,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{}}]}}\n",
            to: dir.appending(path: "session/subagents/agent-abc123.jsonl")
        )

        let store = TranscriptStore(debounce: .milliseconds(10), isTabLive: { _ in true })
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.subagents(forTab: tab).count == 1 }

        let subagent = store.subagents(forTab: tab).first
        #expect(subagent?.title == "Explore: Check the parser")
        // The launch acknowledgement is not completion.
        #expect(subagent?.status == .working)
    }

    /// Reading subagents must not touch the disk: a SwiftUI view asks for them
    /// from `body`, which re-evaluates on every scroll frame. A subagent file
    /// appearing after the last transcript read is therefore invisible until
    /// the transcript changes again.
    @Test func subagentsComeFromTheCacheRatherThanTheDisk() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(userLine("Main session"), to: path)

        let store = TranscriptStore(debounce: .milliseconds(10))
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.transcript(forTab: tab) != nil }
        #expect(store.subagents(forTab: tab).isEmpty)

        write(userLine("Late subagent"), to: dir.appending(path: "session/subagents/agent-late.jsonl"))
        #expect(store.subagents(forTab: tab).isEmpty)
    }

    /// A subagent the user killed is not running, so the tab it belongs to
    /// settles instead of reading working forever.
    @Test func anInterruptedSubagentReleasesItsTab() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        write(userLine("Main session"), to: path)
        write(
            "{\"type\":\"assistant\",\"uuid\":\"a1\",\"isSidechain\":true,\"message\":{\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{}}]}}\n"
                + "{\"type\":\"user\",\"uuid\":\"u1\",\"isSidechain\":true,\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"[Request interrupted by user]\"}]}}\n",
            to: dir.appending(path: "session/subagents/agent-abc123.jsonl")
        )

        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        engine.register(tabID: tab, taskID: task)
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)

        let store = TranscriptStore(debounce: .milliseconds(10), statusEngine: engine)
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.subagents(forTab: tab).count == 1 }

        #expect(store.subagents(forTab: tab).first?.status == .interrupted)
        #expect(engine.status(forTab: tab) == .awaitingReply)
    }

    /// The shapes a real auto-compaction writes: the boundary restarts the
    /// chain, and a `task_status` snapshot follows for each background agent
    /// still running.
    private func compaction(agentID: String) -> String {
        [
            #"{"type":"system","subtype":"compact_boundary","uuid":"c1","parentUuid":null,"logicalParentUuid":"p2","content":"Conversation compacted","compactMetadata":{"trigger":"auto","preTokens":266491}}"#,
            #"{"type":"user","uuid":"c2","parentUuid":"c1","isCompactSummary":true,"message":{"role":"user","content":"Summary of the conversation so far."}}"#,
            #"{"type":"attachment","uuid":"c3","parentUuid":"c2","attachment":{"type":"task_status","taskId":"\#(agentID)","taskType":"local_agent","description":"Fix","status":"running","deltaSummary":null}}"#,
            #"{"type":"user","uuid":"c4","parentUuid":"c3","isSidechain":false,"message":{"role":"user","content":"Carry on."}}"#,
        ].joined(separator: "\n") + "\n"
    }

    @Test func aBackgroundSubagentKeepsWorkingThroughACompaction() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "session.jsonl")
        let spawn = [
            #"{"type":"assistant","uuid":"p1","parentUuid":null,"isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_X","name":"Agent","input":{"description":"Fix","run_in_background":true}}]}}"#,
            #"{"type":"user","uuid":"p2","parentUuid":"p1","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_X","content":"Async agent launched successfully.\nagentId: aX"}]},"toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"aX"}}"#,
        ].joined(separator: "\n") + "\n"
        write(spawn, to: path)
        write(
            #"{"type":"assistant","uuid":"a1","isSidechain":true,"message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}"# + "\n",
            to: dir.appending(path: "session/subagents/agent-aX.jsonl")
        )

        let engine = StatusEngine()
        let store = TranscriptStore(debounce: .milliseconds(10), statusEngine: engine, isTabLive: { _ in true })
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.subagents(forTab: tab).first?.status == .working }

        append(compaction(agentID: "aX"), to: path)
        await waitUntil(store) { store.transcript(forTab: tab)?.messages.last?.id == "c4" }

        #expect(store.subagents(forTab: tab).first?.status == .working)
        #expect(engine.hasWorkingSubagents(tabID: tab))

        // A relaunch parses the compacted file from the top, not as an append.
        let fresh = TranscriptStore(debounce: .milliseconds(10), statusEngine: engine, isTabLive: { _ in true })
        let freshTab = UUID()
        engine.setStatus(.working, taskID: UUID(), tabID: freshTab)
        fresh.watch(tabID: freshTab, transcriptPath: path.path)
        await waitUntil(fresh) { !fresh.subagents(forTab: freshTab).isEmpty }

        #expect(fresh.subagents(forTab: freshTab).first?.status == .working)
    }
}

/// The linger that hides a finished subagent is driven by the store, not by a
/// mounted view — a subagent that finishes while the user is looking at
/// another task still disappears on its own.
@MainActor
struct SubagentLingerIsDrivenByTheStoreTests {
    private func waitUntil(
        _ store: TranscriptStore,
        _ condition: @escaping () -> Bool
    ) async {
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

    /// The reported bug: a subagent left mid-step when the app quit came back
    /// reading as working, because the deriver parses files with no idea
    /// whether a process is alive.
    @Test func aDormantTabsSubagentsAreNotStillWorking() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let path = dir.appending(path: "session.jsonl")
        try FileManager.default.createDirectory(
            at: dir.appending(path: "session/subagents"),
            withIntermediateDirectories: true
        )
        try Data().write(to: path)
        // Ends on an unanswered tool call, which is what "still working" looks
        // like on disk.
        try Data(
            "{\"type\":\"assistant\",\"uuid\":\"a1\",\"isSidechain\":true,\"message\":{\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{}}]}}\n".utf8
        ).write(to: dir.appending(path: "session/subagents/agent-abc123.jsonl"))

        let engine = StatusEngine()
        let store = TranscriptStore(debounce: .milliseconds(10), statusEngine: engine)
        let (task, tab) = (UUID(), UUID())
        engine.restore(tabID: tab, taskID: task)
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { !store.subagents(forTab: tab).isEmpty }

        #expect(store.subagents(forTab: tab).first?.status == .interrupted)
        #expect(engine.status(forTab: tab) == .notStarted)
    }

    /// A live tab is untouched — the correction is only for tabs with no
    /// process behind them.
    @Test func aLiveTabsSubagentsStillReadAsWorking() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let path = dir.appending(path: "session.jsonl")
        try FileManager.default.createDirectory(
            at: dir.appending(path: "session/subagents"),
            withIntermediateDirectories: true
        )
        try Data().write(to: path)
        try Data(
            "{\"type\":\"assistant\",\"uuid\":\"a1\",\"isSidechain\":true,\"message\":{\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{}}]}}\n".utf8
        ).write(to: dir.appending(path: "session/subagents/agent-abc123.jsonl"))

        let engine = StatusEngine()
        let store = TranscriptStore(
            debounce: .milliseconds(10),
            statusEngine: engine,
            isTabLive: { _ in true }
        )
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { !store.subagents(forTab: tab).isEmpty }

        #expect(store.subagents(forTab: tab).first?.status == .working)
    }

    @Test func aSidecarToolUseIDJoinsTheParentsInterruptedResultToItsSubagent() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let path = dir.appending(path: "session.jsonl")
        let subagents = dir.appending(path: "session/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        let spawn = #"{"type":"assistant","uuid":"u1","isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_X","name":"Agent","input":{"description":"Fix"}}]}}"#
        let interrupted = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"[Tool call interrupted: the session ended before this call's result was recorded, so its outcome is unknown.]","is_error":true,"tool_use_id":"toolu_X"}]},"toolUseResult":"[Tool call interrupted]","toolDenialKind":"interrupted","uuid":"u2","parentUuid":"u1","timestamp":"2026-11-24T02:24:32.035Z"}"#
        try Data((spawn + "\n" + interrupted + "\n").utf8).write(to: path)
        let midStep = #"{"type":"assistant","uuid":"a1","isSidechain":true,"message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}"#
        try Data((midStep + "\n").utf8).write(to: subagents.appending(path: "agent-aX.jsonl"))
        let meta = #"{"agentType":"general-purpose","description":"Fix","toolUseId":"toolu_X","spawnDepth":1,"requestShape":"foreground"}"#
        try Data(meta.utf8).write(to: subagents.appending(path: "agent-aX.meta.json"))

        let engine = StatusEngine()
        let store = TranscriptStore(
            debounce: .milliseconds(10),
            statusEngine: engine,
            isTabLive: { _ in true }
        )
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { !store.subagents(forTab: tab).isEmpty }

        #expect(store.subagents(forTab: tab).first?.descriptor?.toolUseID == "toolu_X")
        #expect(store.subagents(forTab: tab).first?.status == .interrupted)
    }

    /// The reported bug's actual trigger: a tab that ran this session (never
    /// restored, so not dormant) loses its process — sleep, a quit mid-turn —
    /// leaving a subagent transcript stuck mid-step with nothing behind it.
    @Test func aTabWhoseProcessDiedSettlesItsWorkingSubagent() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let path = dir.appending(path: "session.jsonl")
        try FileManager.default.createDirectory(
            at: dir.appending(path: "session/subagents"),
            withIntermediateDirectories: true
        )
        try Data().write(to: path)
        try Data(
            "{\"type\":\"assistant\",\"uuid\":\"a1\",\"isSidechain\":true,\"message\":{\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{}}]}}\n".utf8
        ).write(to: dir.appending(path: "session/subagents/agent-abc123.jsonl"))

        let engine = StatusEngine()
        let store = TranscriptStore(
            debounce: .milliseconds(10),
            statusEngine: engine,
            isTabLive: { _ in false }
        )
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { store.subagents(forTab: tab).first?.status == .interrupted }

        #expect(store.subagents(forTab: tab).first?.status == .interrupted)
        #expect(!engine.isDormant(tabID: tab), "this tab was never restored from disk")
    }

    @Test func readingATranscriptObservesItsSubagents() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let path = dir.appending(path: "session.jsonl")
        try FileManager.default.createDirectory(
            at: dir.appending(path: "session/subagents"),
            withIntermediateDirectories: true
        )
        try Data().write(to: path)
        try Data(
            "{\"type\":\"assistant\",\"uuid\":\"a1\",\"isSidechain\":true,\"message\":{\"role\":\"assistant\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"Report.\"}]}}\n".utf8
        ).write(to: dir.appending(path: "session/subagents/agent-abc123.jsonl"))

        let tracker = SubagentCompletionTracker(linger: .zero)
        let store = TranscriptStore(debounce: .milliseconds(10), completionTracker: tracker)
        let tab = UUID()
        store.watch(tabID: tab, transcriptPath: path.path)
        await waitUntil(store) { !store.subagents(forTab: tab).isEmpty }

        let subagent = try #require(store.subagents(forTab: tab).first)
        #expect(subagent.status == .done)
        // No view was ever mounted, so only the store can have observed this.
        #expect(tracker.hasSettled(subagent, tabID: tab))
    }
}

private final class RecordingLinearSink: LinearActivitySink {
    var evidence: [UUID: [LinearEvidence]] = [:]
    var mentions: [UUID: [String]] = [:]

    func replaceActivity(tabID: UUID, evidence: [LinearEvidence]) {
        self.evidence[tabID] = evidence
    }

    func replaceMentions(tabID: UUID, identifiers: [String]) {
        mentions[tabID] = identifiers
    }

    func forgetActivity(tabID: UUID) {
        evidence.removeValue(forKey: tabID)
        mentions.removeValue(forKey: tabID)
    }
}
