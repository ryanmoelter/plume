import Foundation
import Testing
@testable import Plume

@MainActor
struct AntigravitySubagentStoreTests {
    private func makeStore() -> (
        store: AntigravitySubagentStore,
        statusEngine: StatusEngine,
        overrides: SubagentStatusOverrides,
        completionTracker: SubagentCompletionTracker
    ) {
        let suiteName = "AntigravitySubagentStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let statusEngine = StatusEngine(
            backgroundTasks: BackgroundTaskTracker(),
            drafts: DraftStore(),
            hasLiveProcess: { _ in false }
        )
        let overrides = SubagentStatusOverrides(defaults: defaults)
        let completionTracker = SubagentCompletionTracker(linger: .neverInATest)
        let store = AntigravitySubagentStore(
            statusEngine: statusEngine,
            overrides: overrides,
            completionTracker: completionTracker,
            pollInterval: .neverInATest
        )
        return (store, statusEngine, overrides, completionTracker)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ag-subagent-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func invokeSubagentPromotesToolCallIDToConversationIDAndTracksLiveTranscript() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logURL = dir.appendingPathComponent("child-1/.system_generated/logs/transcript.jsonl")
        let (store, statusEngine, _, _) = makeStore()
        let tabID = UUID()
        let taskID = UUID()
        statusEngine.register(tabID: tabID, taskID: taskID, status: .awaitingReply)

        // 1. Initial pending invoke_subagent keyed by toolCallId.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-1"),
            "name": .string("invoke_subagent"),
            "status": .string("pending"),
            "rawInput": .object([
                "Role": .string("Parser Worker"),
                "TypeName": .string("self"),
                "Prompt": .string("Parse the transcript"),
                "Model": .string("gemini-helium-medium")
            ])
        ]))

        var list = store.subagents(forTab: tabID)
        #expect(list.count == 1)
        #expect(list[0].id == "tc-1")
        #expect(list[0].status == .working)
        #expect(list[0].provider == .antigravity)
        #expect(list[0].descriptor?.name == "Parser Worker")
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == true)

        // 2. Write an in-progress transcript file and emit launch result with conversationId.
        let workingLine = #"""
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-19T09:29:24Z","content":"<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-19T09:29:24Z sender=root content=Parse the transcript\n</SYSTEM_MESSAGE>"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:25Z","model":"gemini-helium-medium","tool_calls":[{"name":"read_file","args":{"Path":"/repo/a.swift"}}]}
        """#
        try write(workingLine, to: logURL)

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-1"),
            "name": .string("invoke_subagent"),
            "status": .string("completed"),
            "rawOutput": .string("Created the following subagent:\n{\"conversationId\":\"conv-1\",\"logAbsoluteUri\":\"\(logURL.absoluteString)\"}")
        ]))
        await store.refreshNow(tabID: tabID)

        list = store.subagents(forTab: tabID)
        #expect(list.count == 1)
        #expect(list[0].id == "conv-1")
        #expect(list[0].status == .working)
        #expect(list[0].transcript.model == "gemini-helium-medium")
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == true)

        // 3. Append tool result + final reply and refresh.
        let finishedLines = workingLine + "\n" + #"""
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"created_at":"2026-12-19T09:29:26Z","content":"struct A {}"}
        {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:27Z","model":"gemini-helium-medium","output_tokens":42,"content":"Done parsing."}
        """#
        try write(finishedLines, to: logURL)
        await store.refreshNow(tabID: tabID)

        list = store.subagents(forTab: tabID)
        #expect(list.count == 1)
        #expect(list[0].id == "conv-1")
        #expect(list[0].status == .done)
        #expect(list[0].transcript.messages.last?.blocks == [.markdown("Done parsing.")])
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == false)

        store.forget(tabID: tabID)
    }

    @Test func sendMessageRewakesSettledSubagentUntilTranscriptChanges() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logURL = dir.appendingPathComponent("child-wake/transcript.jsonl")
        let initial = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:25Z","content":"First pass done."}
        """#
        try write(initial, to: logURL)

        let (store, statusEngine, _, _) = makeStore()
        let tabID = UUID()
        statusEngine.register(tabID: tabID, taskID: UUID(), status: .awaitingReply)

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-wake"),
            "name": .string("invoke_subagent"),
            "status": .string("completed"),
            "rawInput": .object(["Role": .string("Worker"), "Prompt": .string("Do task")]),
            "rawOutput": .string("{\"conversationId\":\"conv-wake\",\"logAbsoluteUri\":\"\(logURL.absoluteString)\"}")
        ]))
        await store.refreshNow(tabID: tabID)
        #expect(store.subagents(forTab: tabID).first?.status == .done)

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-msg"),
            "name": .string("send_message"),
            "status": .string("completed"),
            "rawInput": .object([
                "Recipient": .string("conv-wake"),
                "Message": .string("Do one more thing")
            ])
        ]))
        #expect(store.subagents(forTab: tabID).first?.status == .working)
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == true)

        // Unchanged file must keep it working.
        await store.refreshNow(tabID: tabID)
        #expect(store.subagents(forTab: tabID).first?.status == .working)

        // Appending a new completed response settles it again.
        let updated = initial + "\n" + #"""
        {"step_index":1,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-19T09:30:00Z","content":"Do one more thing"}
        {"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:30:01Z","content":"Second pass done."}
        """#
        try write(updated, to: logURL)
        await store.refreshNow(tabID: tabID)
        #expect(store.subagents(forTab: tabID).first?.status == .done)
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == false)

        store.forget(tabID: tabID)
    }

    @Test func manageSubagentsKillAndKillAllMarkChildrenInterrupted() {
        let (store, statusEngine, _, _) = makeStore()
        let tabID = UUID()
        statusEngine.register(tabID: tabID, taskID: UUID(), status: .awaitingReply)

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-a"),
            "name": .string("invoke_subagent"),
            "status": .string("pending"),
            "rawInput": .object(["Role": .string("A"), "Prompt": .string("Work A")]),
            "rawOutput": .string(#"{"conversationId":"conv-a"}"#)
        ]))
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-b"),
            "name": .string("invoke_subagent"),
            "status": .string("pending"),
            "rawInput": .object(["Role": .string("B"), "Prompt": .string("Work B")]),
            "rawOutput": .string(#"{"conversationId":"conv-b"}"#)
        ]))

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-kill-a"),
            "name": .string("manage_subagents"),
            "status": .string("completed"),
            "rawInput": .object([
                "Action": .string("kill"),
                "ConversationIds": .array([.string("conv-a")])
            ])
        ]))

        let afterSingle = Dictionary(uniqueKeysWithValues: store.subagents(forTab: tabID).map { ($0.id, $0.status) })
        #expect(afterSingle["conv-a"] == .interrupted)
        #expect(afterSingle["conv-b"] == .working)

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-kill-all"),
            "name": .string("manage_subagents"),
            "status": .string("completed"),
            "rawInput": .object(["Action": .string("kill_all")])
        ]))

        let afterAll = Dictionary(uniqueKeysWithValues: store.subagents(forTab: tabID).map { ($0.id, $0.status) })
        #expect(afterAll["conv-a"] == .interrupted)
        #expect(afterAll["conv-b"] == .interrupted)
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == false)

        store.forget(tabID: tabID)
    }

    @Test func discoversNestedSubagentWithParentAgentID() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let grandChildURL = dir.appendingPathComponent("grandchild/transcript.jsonl")
        let childURL = dir.appendingPathComponent("child/transcript.jsonl")

        let grandChildJSONL = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:28Z","content":"Grandchild finished."}
        """#
        try write(grandChildJSONL, to: grandChildURL)

        let childJSONL = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:25Z","tool_calls":[{"id":"nested-tc","name":"invoke_subagent","args":{"Role":"\"Leaf\"","TypeName":"\"research\"","Prompt":"\"Check leaf\""}}]}
        {"step_index":1,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"created_at":"2026-12-19T09:29:26Z","content":"Created the following subagent:\n{\"conversationId\":\"conv-grandchild\",\"logAbsoluteUri\":\"\#(grandChildURL.absoluteString)\"}"}
        {"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:30Z","content":"Child finished."}
        """#
        try write(childJSONL, to: childURL)

        let (store, _, _, _) = makeStore()
        let tabID = UUID()

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-parent"),
            "name": .string("invoke_subagent"),
            "status": .string("completed"),
            "rawInput": .object(["Role": .string("Parent"), "Prompt": .string("Delegate")]),
            "rawOutput": .string("{\"conversationId\":\"conv-child\",\"logAbsoluteUri\":\"\(childURL.absoluteString)\"}")
        ]))
        await store.refreshNow(tabID: tabID)

        let byID = Dictionary(uniqueKeysWithValues: store.subagents(forTab: tabID).map { ($0.id, $0) })
        #expect(byID.count == 2)
        #expect(byID["conv-child"]?.status == .done)
        #expect(byID["conv-grandchild"]?.descriptor?.parentAgentID == "conv-child")
        #expect(byID["conv-grandchild"]?.descriptor?.name == "Leaf")
        #expect(byID["conv-grandchild"]?.status == .done)

        store.forget(tabID: tabID)
    }

    @Test func setOverrideOverridesWorkingAndClearsCleanly() {
        let (store, statusEngine, _, _) = makeStore()
        let tabID = UUID()
        statusEngine.register(tabID: tabID, taskID: UUID(), status: .awaitingReply)

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-stuck"),
            "name": .string("invoke_subagent"),
            "status": .string("in_progress"),
            "rawInput": .object(["Role": .string("Stuck"), "Prompt": .string("Run forever")])
        ]))
        #expect(store.subagents(forTab: tabID).first?.status == .working)
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == true)

        store.setOverride(tabID: tabID, subagentID: "tc-stuck", status: .done)
        #expect(store.subagents(forTab: tabID).first?.status == .done)
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == false)

        store.setOverride(tabID: tabID, subagentID: "tc-stuck", status: .interrupted)
        #expect(store.subagents(forTab: tabID).first?.status == .interrupted)

        store.setOverride(tabID: tabID, subagentID: "tc-stuck", status: nil)
        #expect(store.subagents(forTab: tabID).first?.status == .working)
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == true)

        store.forget(tabID: tabID)
    }

    @Test func runWorkflowExtractsPhasesAndTracksLifecycleAndConnectionCloseAndForget() throws {
        let (store, statusEngine, _, _) = makeStore()
        let tabID = UUID()
        statusEngine.register(tabID: tabID, taskID: UUID(), status: .awaitingReply)

        let script = #"""
        phase("Survey")
        files = await parallel([agent("a"), agent("b")])
        phase('Summarize')
        summary = await agent("c")
        """#

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("wf-tc-1"),
            "name": .string("run_workflow"),
            "status": .string("in_progress"),
            "rawInput": .object([
                "Description": .string("Analyze repo"),
                "Script": .string(script)
            ])
        ]))

        var run = try #require(store.workflowRuns(forTab: tabID)["wf-tc-1"])
        #expect(run.name == "Analyze repo")
        #expect(run.status == .working)
        #expect(run.phases.map(\.title) == ["Survey", "Summarize"])
        #expect(run.totalCount == 0)
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == true)

        // Complete workflow via bare tool_call_update omitting name/title.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("wf-tc-1"),
            "status": .string("completed"),
            "rawOutput": .string("Workflow finished")
        ]))

        run = try #require(store.workflowRuns(forTab: tabID)["wf-tc-1"])
        #expect(run.status == .done)
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == false)

        // Start a second workflow and a subagent, then test connectionClosed.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("wf-tc-2"),
            "name": .string("run_workflow"),
            "status": .string("in_progress"),
            "rawInput": .object(["Description": .string("Second workflow")])
        ]))
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-live"),
            "name": .string("invoke_subagent"),
            "status": .string("in_progress"),
            "rawInput": .object(["Role": .string("Live"), "Prompt": .string("Keep going")])
        ]))
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == true)

        store.connectionClosed(tabID: tabID)
        #expect(store.workflowRuns(forTab: tabID)["wf-tc-2"]?.status == .interrupted)
        #expect(store.subagents(forTab: tabID).first?.status == .interrupted)
        #expect(statusEngine.hasWorkingSubagents(tabID: tabID) == false)

        store.forget(tabID: tabID)
        #expect(store.subagents(forTab: tabID).isEmpty)
        #expect(store.workflowRuns(forTab: tabID).isEmpty)
    }

    @Test func fallbackWithoutLogPathSynthesizesTranscriptFromPromptAndOutput() throws {
        let (store, _, _, _) = makeStore()
        let tabID = UUID()

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-syn"),
            "title": .string("Subagent: Researcher"),
            "status": .string("completed"),
            "rawInput": .object(["Role": .string("Researcher"), "Prompt": .string("Find call sites")]),
            "content": .array([
                .object([
                    "type": .string("content"),
                    "content": .object(["type": .string("text"), "text": .string("Found 3 call sites.")])
                ])
            ])
        ]))

        let child = try #require(store.subagents(forTab: tabID).first)
        #expect(child.status == .done)
        #expect(child.transcript.messages.count == 2)
        #expect(child.transcript.messages[0].role == .user)
        #expect(child.transcript.messages[0].blocks == [.markdown("Find call sites")])
        #expect(child.transcript.messages[1].role == .assistant)
        #expect(child.transcript.messages[1].blocks == [.markdown("Found 3 call sites.")])

        store.forget(tabID: tabID)
    }

    @Test func sendMessageIgnoresDuplicatesFailuresReplayAndMissingLogPath() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logURL = dir.appendingPathComponent("child-msg/transcript.jsonl")
        let initial = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:25Z","content":"First pass."}
        """#
        try write(initial, to: logURL)

        let (store, _, _, _) = makeStore()
        let tabID = UUID()

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-child"),
            "name": .string("invoke_subagent"),
            "status": .string("completed"),
            "rawInput": .object(["Role": .string("Worker")]),
            "rawOutput": .object([
                "conversationId": .string("conv-msg"),
                "logAbsoluteUri": .string(logURL.absoluteString)
            ])
        ]))
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-nolog"),
            "name": .string("invoke_subagent"),
            "status": .string("completed"),
            "rawInput": .object(["Role": .string("NoLog")]),
            "rawOutput": .object(["conversationId": .string("conv-nolog")])
        ]))
        await store.refreshNow(tabID: tabID)
        #expect(store.subagents(forTab: tabID).first(where: { $0.id == "conv-msg" })?.status == .done)
        #expect(store.subagents(forTab: tabID).first(where: { $0.id == "conv-nolog" })?.status == .done)

        // Failed / error / cancelled send_message must not wake.
        for badStatus in ["failed", "error", "cancelled"] {
            store.receiveToolCall(tabID: tabID, update: .object([
                "toolCallId": .string("tc-bad-\(badStatus)"),
                "name": .string("send_message"),
                "status": .string(badStatus),
                "rawInput": .object(["Recipient": .string("conv-msg"), "Message": .string("Nope")])
            ]))
        }
        #expect(store.subagents(forTab: tabID).first(where: { $0.id == "conv-msg" })?.status == .done)

        // Child without logPath must not wake.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-wake-nolog"),
            "name": .string("send_message"),
            "status": .string("completed"),
            "rawInput": .object(["Recipient": .string("conv-nolog"), "Message": .string("Wake")])
        ]))
        #expect(store.subagents(forTab: tabID).first(where: { $0.id == "conv-nolog" })?.status == .done)

        // Duplicate 2-frame send_message must not re-snapshot disk after file already updated.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-dup"),
            "name": .string("send_message"),
            "status": .string("in_progress"),
            "rawInput": .object(["Recipient": .string("conv-msg"), "Message": .string("Second pass")])
        ]))
        #expect(store.subagents(forTab: tabID).first(where: { $0.id == "conv-msg" })?.status == .working)

        let updated = initial + "\n" + #"""
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:30:00Z","content":"Second pass done."}
        """#
        try write(updated, to: logURL)

        // Second frame arrives after disk already holds updated transcript.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-dup"),
            "name": .string("send_message"),
            "status": .string("completed"),
            "rawInput": .object(["Recipient": .string("conv-msg"), "Message": .string("Second pass")])
        ]))
        await store.refreshNow(tabID: tabID)
        #expect(store.subagents(forTab: tabID).first(where: { $0.id == "conv-msg" })?.status == .done)

        // Replay must suppress send_message re-awakening.
        store.beginReplay(tabID: tabID)
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-replayed-wake"),
            "name": .string("send_message"),
            "status": .string("completed"),
            "rawInput": .object(["Recipient": .string("conv-msg"), "Message": .string("Old")])
        ]))
        store.restoreReplay(tabID: tabID)
        #expect(store.subagents(forTab: tabID).first(where: { $0.id == "conv-msg" })?.status == .done)

        store.forget(tabID: tabID)
    }

    @Test func promotionMergesPreexistingTargetWithoutDuplicatesAndPreservesOverrides() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let parentLogURL = dir.appendingPathComponent("parent/transcript.jsonl")
        let targetLogURL = dir.appendingPathComponent("target/transcript.jsonl")
        try write(#"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"id":"nested-1","name":"invoke_subagent","args":{"Role":"\"Leaf\"","Prompt":"\"Nested work\""}}]}
        {"step_index":1,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"content":"{\"conversationId\":\"conv-target\",\"logAbsoluteUri\":\"\#(targetLogURL.absoluteString)\"}"}
        {"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Parent done."}
        """#, to: parentLogURL)
        try write(#"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"RUNNING","content":"Still running."}
        """#, to: targetLogURL)

        let (store, _, overrides, _) = makeStore()
        let tabID = UUID()

        // 1. Top-level entry initially keyed by toolCallId, with user override set.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-old"),
            "name": .string("invoke_subagent"),
            "status": .string("in_progress"),
            "rawInput": .object(["Role": .string("Original")])
        ]))
        store.setOverride(tabID: tabID, subagentID: "tc-old", status: .done)
        #expect(overrides.override(tabID: tabID, subagentID: "tc-old") == .done)

        // 2. Discover conv-target first via a parent's nested spawn.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-parent"),
            "name": .string("invoke_subagent"),
            "status": .string("completed"),
            "rawInput": .object(["Role": .string("Parent")]),
            "rawOutput": .object([
                "conversationId": .string("conv-parent"),
                "logAbsoluteUri": .string(parentLogURL.absoluteString)
            ])
        ]))
        await store.refreshNow(tabID: tabID)

        // 3. Now tc-old resolves to conv-target (which already exists).
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-old"),
            "name": .string("invoke_subagent"),
            "status": .string("in_progress"),
            "rawOutput": .object([
                "content": .string("Launched"),
                "conversationId": .string("conv-target"),
                "logAbsoluteUri": .string(targetLogURL.absoluteString)
            ])
        ]))

        let ids = store.subagents(forTab: tabID).map(\.id)
        #expect(!ids.contains("tc-old"))
        #expect(ids.contains("conv-target"))
        #expect(ids.count == 2)
        #expect(overrides.override(tabID: tabID, subagentID: "tc-old") == nil)
        #expect(overrides.override(tabID: tabID, subagentID: "conv-target") == .done)
        #expect(store.subagents(forTab: tabID).first(where: { $0.id == "conv-target" })?.status == .done)

        // Nested spawn's synthetic toolUseID must not hijack top-level idByToolCallID.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("nested-1"),
            "status": .string("failed"),
            "rawOutput": .string("Unrelated")
        ]))
        #expect(store.subagents(forTab: tabID).first(where: { $0.id == "conv-target" })?.status == .done)

        store.forget(tabID: tabID)
    }

    @Test func workflowPromotionAndStructuredSiblingMetadataExtractCleanly() throws {
        let (store, _, _, _) = makeStore()
        let tabID = UUID()

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("wf-tc-a"),
            "name": .string("run_workflow"),
            "status": .string("in_progress"),
            "rawInput": .object(["Description": .string("Initial")])
        ]))
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("wf-tc-b"),
            "name": .string("run_workflow"),
            "status": .string("in_progress"),
            "rawInput": .object(["Description": .string("Existing target")]),
            "rawOutput": .object([
                "content": .string("Running"),
                "runId": .string("wf_42")
            ])
        ]))
        // Now wf-tc-a resolves to wf_42 which already exists.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("wf-tc-a"),
            "status": .string("completed"),
            "rawOutput": .object([
                "content": .string("Done"),
                "runId": .string("wf_42")
            ])
        ]))

        let runs = store.workflowRuns(forTab: tabID)
        #expect(runs["wf-tc-a"] == nil)
        #expect(runs["wf_42"]?.status == .done)
        #expect(runs.count == 1)

        store.forget(tabID: tabID)
    }

    @Test func replaySuppressesPublishRestoresDiscardsAndSettlesMissingLogs() throws {
        let (store, _, _, _) = makeStore()
        let tabID = UUID()

        // Seed existing entry before replay.
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-orig"),
            "name": .string("invoke_subagent"),
            "status": .string("completed"),
            "rawInput": .object(["Role": .string("Original")])
        ]))
        #expect(store.subagents(forTab: tabID).map(\.id) == ["tc-orig"])

        // 1. beginReplay suppresses publish; restoreReplay brings original back.
        store.beginReplay(tabID: tabID)
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-partial"),
            "name": .string("invoke_subagent"),
            "status": .string("in_progress"),
            "rawInput": .object(["Role": .string("Partial")])
        ]))
        #expect(store.subagents(forTab: tabID).map(\.id) == ["tc-orig"])
        store.restoreReplay(tabID: tabID)
        #expect(store.subagents(forTab: tabID).map(\.id) == ["tc-orig"])

        // 2. discardReplayAndClear wipes state on fallback.
        store.beginReplay(tabID: tabID)
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-leaked"),
            "name": .string("invoke_subagent"),
            "status": .string("in_progress")
        ]))
        store.discardReplayAndClear(tabID: tabID)
        #expect(store.subagents(forTab: tabID).isEmpty)

        // 3. commitReplay settles missing-log entries according to tool status.
        store.beginReplay(tabID: tabID)
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-done-missing"),
            "name": .string("invoke_subagent"),
            "status": .string("completed"),
            "rawInput": .object(["Role": .string("DoneMissing")]),
            "rawOutput": .object([
                "conversationId": .string("conv-done-missing"),
                "logAbsoluteUri": .string("/nonexistent/done/transcript.jsonl")
            ])
        ]))
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-err-missing"),
            "name": .string("invoke_subagent"),
            "status": .string("failed"),
            "rawInput": .object(["Role": .string("ErrMissing")]),
            "rawOutput": .object([
                "conversationId": .string("conv-err-missing"),
                "logAbsoluteUri": .string("/nonexistent/err/transcript.jsonl")
            ])
        ]))
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-prog-missing"),
            "name": .string("invoke_subagent"),
            "status": .string("in_progress"),
            "rawInput": .object(["Role": .string("ProgMissing")]),
            "rawOutput": .object([
                "conversationId": .string("conv-prog-missing"),
                "logAbsoluteUri": .string("/nonexistent/prog/transcript.jsonl")
            ])
        ]))
        #expect(store.subagents(forTab: tabID).isEmpty)

        store.commitReplay(tabID: tabID)
        let byID = Dictionary(uniqueKeysWithValues: store.subagents(forTab: tabID).map { ($0.id, $0.status) })
        #expect(byID["conv-done-missing"] == .done)
        #expect(byID["conv-err-missing"] == .error)
        #expect(byID["conv-prog-missing"] == .interrupted)

        store.forget(tabID: tabID)
    }

    @Test func workflowAgentPacersOverridesSettlementAndScriptPathAsyncLoad() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let scriptURL = dir.appendingPathComponent("wf.py")
        try write("phase(\"Collect\")\nphase(\"Verify\")\n", to: scriptURL)

        let (store, statusEngine, _, _) = makeStore()
        let tabID = UUID()
        defer { ChatActivityPacing.forget(tabID: tabID) }
        statusEngine.register(tabID: tabID, taskID: UUID(), status: .awaitingReply)

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("wf-pacer"),
            "name": .string("run_workflow"),
            "status": .string("in_progress"),
            "rawInput": .object([
                "Description": .string("Async script workflow"),
                "ScriptPath": .string(scriptURL.path)
            ]),
            "rawOutput": .object([
                "runId": .string("wf_pacer"),
                "content": .string(#"{"conversationId":"wf-agent-1"}"#)
            ])
        ]))
        await store.refreshNow(tabID: tabID)

        var run = try #require(store.workflowRuns(forTab: tabID)["wf_pacer"])
        #expect(run.phases.map(\.title) == ["Collect", "Verify"])
        #expect(run.totalCount == 1)

        let agent = try #require(run.phases.flatMap(\.agents).first)
        #expect(agent.status == .working)
        _ = ChatActivityPacing.forTab(tabID).pacer(for: agent)
        #expect(ChatActivityPacing.existing(tabID: tabID)?.subagentPacers[agent.id] != nil)

        // Re-publishing while workflow agent is working must keep its pacer alive.
        await store.refreshNow(tabID: tabID)
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("wf-pacer"),
            "status": .string("in_progress")
        ]))
        #expect(ChatActivityPacing.existing(tabID: tabID)?.subagentPacers[agent.id] != nil)

        // Overriding stuck workflow agent drops its pacer.
        store.setOverride(tabID: tabID, subagentID: agent.id, status: .done)
        #expect(ChatActivityPacing.existing(tabID: tabID)?.subagentPacers[agent.id] == nil)

        // Clear override and finish workflow -> non-logged working agent settles to workflow status.
        store.setOverride(tabID: tabID, subagentID: agent.id, status: nil)
        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("wf-pacer"),
            "status": .string("completed")
        ]))
        run = try #require(store.workflowRuns(forTab: tabID)["wf_pacer"])
        #expect(run.status == .done)
        #expect(run.phases.flatMap(\.agents).first?.status == .done)

        store.forget(tabID: tabID)
    }

    @Test func roleOnlySubagentFallsBackDescriptionToRole() throws {
        let (store, _, _, _) = makeStore()
        let tabID = UUID()

        store.receiveToolCall(tabID: tabID, update: .object([
            "toolCallId": .string("tc-role-only"),
            "name": .string("invoke_subagent"),
            "status": .string("in_progress"),
            "rawInput": .object(["Role": .string("Code Reviewer")])
        ]))

        let child = try #require(store.subagents(forTab: tabID).first)
        #expect(child.descriptor?.name == "Code Reviewer")
        #expect(child.descriptor?.description == "Code Reviewer")

        store.forget(tabID: tabID)
    }
}
