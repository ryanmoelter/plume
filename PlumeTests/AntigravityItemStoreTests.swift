import Foundation
import Observation
import os
import Testing

@testable import Plume

@MainActor
struct AntigravityItemStoreTests {
    @Test func recordsUserMessageAndStreamsThoughtAndAssistantChunks() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()
        var latestEvents: [String] = []
        store.onLatestItemChanged = { id, itemID in
            if id == tabID, let itemID { latestEvents.append(itemID) }
        }

        store.recordUserMessage(tabID: tabID, blocks: [.text("Fix the bug")])
        #expect(store.revision(forTab: tabID) == 1)
        #expect(latestEvents.count == 1)

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Checking ")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object(["type": .string("text"), "text": .string("the diff.")])
        ]))

        // Updating the same latest thought item increments revision without re-firing onLatestItemChanged.
        #expect(store.revision(forTab: tabID) == 3)
        #expect(latestEvents.count == 2)

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Hello, ")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("world!")])
        ]))

        let streaming = try #require(store.transcript(forTab: tabID))
        #expect(streaming.messages.count == 3)
        #expect(streaming.messages[0].role == .user)
        #expect(streaming.messages[0].blocks == [.markdown("Fix the bug")])
        #expect(streaming.messages[1].blocks == [.thinking("Checking the diff.")])
        #expect(!streaming.messages[1].isLive)
        #expect(streaming.messages[2].blocks == [.markdown("Hello, world!")])
        #expect(streaming.messages[2].isLive)
        #expect(latestEvents.count == 3)

        store.finishAssistantTurn(tabID: tabID)
        let finished = try #require(store.transcript(forTab: tabID))
        #expect(!finished.messages[2].isLive)
    }

    @Test func mergesToolCallAndIncrementalUpdatesIncludingDiffsAndOutput() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_1"),
            "title": .string("Sources/App.swift"),
            "kind": .string("edit"),
            "status": .string("in_progress"),
            "locations": .array([.object(["path": .string("Sources/App.swift")])])
        ]))

        let liveTranscript = try #require(store.transcript(forTab: tabID))
        #expect(liveTranscript.messages.first?.isLive == true)

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("call_1"),
            "status": .string("completed"),
            "content": .array([
                .object([
                    "type": .string("diff"),
                    "path": .string("Sources/App.swift"),
                    "oldText": .string("let value = 1\nlet keep = true"),
                    "newText": .string("let value = 2\nlet keep = true")
                ]),
                .object([
                    "type": .string("content"),
                    "content": .object(["type": .string("text"), "text": .string("Applied edit cleanly.")])
                ])
            ])
        ]))

        let completed = try #require(store.transcript(forTab: tabID))
        let message = try #require(completed.messages.first)
        #expect(!message.isLive)

        guard case .toolCall(let call)? = message.blocks.first else {
            Issue.record("expected toolCall block")
            return
        }
        #expect(call.name == "Edit")
        #expect(call.summary.detail == "Sources/App.swift")
        #expect(call.result == "Applied edit cleanly.")
        #expect(!call.didFail)

        guard case .diff(let diff) = call.input else {
            Issue.record("expected diff input, got \(call.input)")
            return
        }
        #expect(diff.path == "Sources/App.swift")
        #expect(diff.removedCount == 1)
        #expect(diff.addedCount == 1)

        // Verify execute tool call renders shell code and failed status sets didFail.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_2"),
            "kind": .string("execute"),
            "status": .string("failed"),
            "rawInput": .object(["command": .string("swift test")]),
            "rawOutput": .string("Test failed")
        ]))
        let secondMessage = try #require(store.transcript(forTab: tabID)?.messages.last)
        guard case .toolCall(let bashCall)? = secondMessage.blocks.first else {
            Issue.record("expected execute toolCall block")
            return
        }
        #expect(bashCall.name == "Bash")
        #expect(bashCall.input == .code(language: "sh", text: "swift test"))
        #expect(bashCall.didFail)
        #expect(bashCall.result == "Test failed")
    }

    @Test func rendersAndUpdatesPlanEntriesInPlace() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("plan"),
            "entries": .array([
                .object(["content": .string("Read code"), "status": .string("completed")]),
                .object(["content": .string("Write fix"), "status": .string("in_progress")]),
                .object(["content": .string("Run tests"), "status": .string("pending")])
            ])
        ]))

        let first = try #require(store.transcript(forTab: tabID))
        #expect(first.messages.count == 1)
        #expect(first.messages[0].isLive)
        #expect(first.messages[0].blocks == [.markdown("## Plan\n\n- [x] Read code\n- [ ] **Write fix**\n- [ ] Run tests")])

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("plan"),
            "entries": .array([
                .object(["content": .string("Read code"), "status": .string("completed")]),
                .object(["content": .string("Write fix"), "status": .string("completed")]),
                .object(["content": .string("Run tests"), "status": .string("completed")])
            ])
        ]))

        let updated = try #require(store.transcript(forTab: tabID))
        #expect(updated.messages.count == 1)
        #expect(!updated.messages[0].isLive)
        #expect(updated.messages[0].blocks == [.markdown("## Plan\n\n- [x] Read code\n- [x] Write fix\n- [x] Run tests")])
    }

    @Test func beginReplayBuffersUpdatesUntilCommitAndRestoresPriorTranscript() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()
        var latestEvents: [String] = []
        store.onLatestItemChanged = { id, itemID in
            if id == tabID, let itemID { latestEvents.append(itemID) }
        }

        // Empty tab: beginReplay keeps transcript nil until commitReplay, even as chunks stream in.
        store.beginReplay(tabID: tabID)
        #expect(store.revision(forTab: tabID) == 0)
        #expect(store.transcript(forTab: tabID) == nil)
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Replayed ")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("prompt")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Replayed reply")])
        ]))
        #expect(store.revision(forTab: tabID) == 0)
        #expect(store.transcript(forTab: tabID) == nil)
        #expect(latestEvents.isEmpty)

        // commitReplay publishes all buffered frames atomically in one revision bump and one latest-item event.
        store.commitReplay(tabID: tabID)
        #expect(store.revision(forTab: tabID) == 1)
        #expect(latestEvents.count == 1)
        store.finishAssistantTurn(tabID: tabID)

        let replayed = try #require(store.transcript(forTab: tabID))
        #expect(replayed.messages.count == 2)
        #expect(replayed.messages[0].role == .user)
        #expect(replayed.messages[0].blocks == [.markdown("Replayed prompt")])
        #expect(replayed.messages[1].role == .assistant)
        #expect(replayed.messages[1].blocks == [.markdown("Replayed reply")])
        #expect(!replayed.messages[1].isLive)

        // Populated tab: beginReplay preserves the prior transcript without intermediate revision bumps.
        let revisionBefore = store.revision(forTab: tabID)
        let latestCountBefore = latestEvents.count
        store.beginReplay(tabID: tabID)
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Buffered replacement")])
        ]))
        #expect(store.revision(forTab: tabID) == revisionBefore)
        #expect(latestEvents.count == latestCountBefore)
        #expect(store.transcript(forTab: tabID)?.messages.count == 2)

        // restoreReplay discards staged frames and leaves the prior transcript intact.
        store.restoreReplay(tabID: tabID)
        #expect(store.revision(forTab: tabID) == revisionBefore)
        let restored = try #require(store.transcript(forTab: tabID))
        #expect(restored.messages.count == 2)
        #expect(restored.messages[0].blocks == [.markdown("Replayed prompt")])

        // An empty resumed session resolves to an empty non-nil Transcript on commitReplay.
        let emptyTabID = UUID()
        store.beginReplay(tabID: emptyTabID)
        #expect(store.transcript(forTab: emptyTabID) == nil)
        store.commitReplay(tabID: emptyTabID)
        let emptyCommitted = try #require(store.transcript(forTab: emptyTabID))
        #expect(emptyCommitted.messages.isEmpty)
    }

    @Test func forgetRemovesTabTranscriptRevisionAndLatestItem() {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.recordUserMessage(tabID: tabID, blocks: [.text("Temporary")])
        #expect(store.transcript(forTab: tabID) != nil)
        #expect(store.latestItemID(forTab: tabID) != nil)
        #expect(store.revision(forTab: tabID) > 0)

        store.forget(tabID: tabID)
        #expect(store.transcript(forTab: tabID) == nil)
        #expect(store.latestItemID(forTab: tabID) == nil)
        #expect(store.revision(forTab: tabID) == 0)
    }

    @Test func replaySnapshotSupportsRestoreCommitAndDiscardAndClear() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.recordUserMessage(tabID: tabID, blocks: [.text("Original message")])

        // 1. Begin replay, receive partial chunk, then restore -> original message preserved.
        store.beginReplay(tabID: tabID)
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Partial chunk")])
        ]))
        store.restoreReplay(tabID: tabID)
        let restored = try #require(store.transcript(forTab: tabID))
        #expect(restored.messages.count == 1)
        #expect(restored.messages[0].blocks == [.markdown("Original message")])

        // 2. Begin replay, receive partial chunk, then discardReplayAndClear -> empty transcript.
        store.beginReplay(tabID: tabID)
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Leaked partial")])
        ]))
        store.discardReplayAndClear(tabID: tabID)
        #expect(store.transcript(forTab: tabID)?.messages.isEmpty == true)

        // Subsequent restore after discard is a no-op.
        store.restoreReplay(tabID: tabID)
        #expect(store.transcript(forTab: tabID)?.messages.isEmpty == true)

        // 3. Begin replay, receive replacement chunk, then commit -> new history stays and restore is a no-op.
        store.recordUserMessage(tabID: tabID, blocks: [.text("Before commit")])
        store.beginReplay(tabID: tabID)
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Committed history")])
        ]))
        store.commitReplay(tabID: tabID)
        store.restoreReplay(tabID: tabID)
        let committed = try #require(store.transcript(forTab: tabID))
        #expect(committed.messages.count == 1)
        #expect(committed.messages[0].blocks == [.markdown("Committed history")])
    }

    @Test func mapsSubagentAndWorkflowToolCallsToCanonicalRows() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        // 1. invoke_subagent with generic title and `args` fallback maps to "Agent" with Role detail.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_sub_1"),
            "name": .string("invoke_subagent"),
            "title": .string("invoke_subagent"),
            "status": .string("in_progress"),
            "args": .object([
                "Role": .string("Codebase Researcher"),
                "TypeName": .string("research"),
                "Prompt": .string("Audit providers\nCheck edge cases")
            ])
        ]))
        let subagentSnapshot = try #require(store.toolCall(forTab: tabID, id: "call_sub_1"))
        #expect(subagentSnapshot.rawToolName == "invoke_subagent")

        // 2. invoke_subagent matched by title prefix keeps specific title.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_sub_2"),
            "title": .string("Subagent: Build Auditor"),
            "status": .string("completed")
        ]))

        // 3. invoke_subagent with no title/Role falls back to first line of Prompt.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_sub_3"),
            "name": .string("invoke_subagent"),
            "status": .string("in_progress"),
            "rawInput": .object([
                "Prompt": .string("First line task\nSecond line detail")
            ])
        ]))

        // 4. run_workflow with explicit runId in rawOutput maps to "Workflow" with matching workflowLaunch.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_wf_1"),
            "name": .string("run_workflow"),
            "title": .string("run_workflow"),
            "status": .string("in_progress"),
            "rawInput": .object([
                "Description": .string("Verify integration"),
                "ScriptPath": .string("/tmp/verify.py")
            ])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("call_wf_1"),
            "status": .string("completed"),
            "rawOutput": .object([
                "runId": .string("wf_42")
            ])
        ]))

        // 5. run_workflow without explicit runId falls back to toolCallId.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_wf_2"),
            "title": .string("Workflow: Quick check"),
            "status": .string("in_progress"),
            "args": .object([
                "Description": .string("Quick check")
            ])
        ]))

        let messages = try #require(store.transcript(forTab: tabID)?.messages)
        let calls: [ToolCall] = messages.compactMap { message in
            if case .toolCall(let call)? = message.blocks.first { return call }
            return nil
        }
        #expect(calls.count == 5)

        #expect(calls[0].name == "Agent")
        #expect(calls[0].summary.detail == "Codebase Researcher")

        #expect(calls[1].name == "Agent")
        #expect(calls[1].summary.detail == "Subagent: Build Auditor")

        #expect(calls[2].name == "Agent")
        #expect(calls[2].summary.detail == "First line task")

        #expect(calls[3].name == WorkflowLaunch.toolName)
        #expect(calls[3].summary.detail == "Verify integration")
        #expect(calls[3].workflowLaunch == WorkflowLaunch(
            runID: "wf_42",
            name: "Verify integration",
            summary: "Verify integration",
            scriptPath: "/tmp/verify.py"
        ))

        #expect(calls[4].name == WorkflowLaunch.toolName)
        #expect(calls[4].workflowLaunch?.runID == "call_wf_2")
        #expect(calls[4].workflowLaunch?.name == "Quick check")
    }

    @Test func cachesWorkflowRunIDAcrossUpdatesThatOmitRunIDAndReadsSiblingKeys() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_wf_meta"),
            "name": .string("run_workflow"),
            "status": .string("in_progress"),
            "rawInput": .object(["Description": .string("Deploy")]),
            "rawOutput": .object([
                "content": .string("Starting workflow"),
                "runId": .string("wf_42")
            ])
        ]))

        // Subsequent update replaces rawOutput without runId.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("call_wf_meta"),
            "status": .string("completed"),
            "rawOutput": .string("Workflow finished")
        ]))

        let message = try #require(store.transcript(forTab: tabID)?.messages.first)
        guard case .toolCall(let call)? = message.blocks.first else {
            Issue.record("expected workflow toolCall block")
            return
        }
        #expect(call.workflowLaunch?.runID == "wf_42")
    }

    @Test func normalizesExitPlanModeAndAskQuestionAndRecordsPlanFilePath() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_plan"),
            "name": .string("exit_plan_mode"),
            "kind": .string("switch_mode"),
            "status": .string("pending"),
            "rawInput": .object([
                "plan": .string("# My Plan\n\n1. Do work"),
                "planFilePath": .string("/tmp/plan.md")
            ])
        ]))

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_ask"),
            "name": .string("ask_question"),
            "status": .string("pending")
        ]))

        let transcript = try #require(store.transcript(forTab: tabID))
        #expect(transcript.planFilePath == "/tmp/plan.md")

        guard case .toolCall(let planCall)? = transcript.messages[0].blocks.first else {
            Issue.record("expected ExitPlanMode toolCall block")
            return
        }
        #expect(planCall.name == "ExitPlanMode")
        #expect(planCall.interactive == .plan(markdown: "# My Plan\n\n1. Do work", filePath: "/tmp/plan.md"))

        guard case .toolCall(let askCall)? = transcript.messages[1].blocks.first else {
            Issue.record("expected AskUserQuestion toolCall block")
            return
        }
        #expect(askCall.name == "AskUserQuestion")
    }

    @Test func switchModeWithInlinePlanRendersAsExitPlanModeAndCachesPlanAcrossCompletion() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_switch_plan"),
            "title": .string("Switch mode"),
            "kind": .string("switch_mode"),
            "status": .string("pending"),
            "content": .array([
                .object([
                    "type": .string("content"),
                    "content": .object(["type": .string("text"), "text": .string("# Inline Plan\n\n1. Ship it")])
                ])
            ]),
            "locations": .array([.object(["path": .string("/tmp/inline-plan.md")])])
        ]))

        let initialTranscript = try #require(store.transcript(forTab: tabID))
        #expect(initialTranscript.planFilePath == "/tmp/inline-plan.md")
        guard case .toolCall(let initialCall)? = initialTranscript.messages.first?.blocks.first else {
            Issue.record("expected ExitPlanMode toolCall block")
            return
        }
        #expect(initialCall.name == "ExitPlanMode")
        #expect(initialCall.interactive == .plan(markdown: "# Inline Plan\n\n1. Ship it", filePath: "/tmp/inline-plan.md"))

        // Completion update carrying "Plan approved." must not overwrite the cached plan markdown.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("call_switch_plan"),
            "status": .string("completed"),
            "content": .array([
                .object([
                    "type": .string("content"),
                    "content": .object(["type": .string("text"), "text": .string("Plan approved.")])
                ])
            ])
        ]))

        let completedTranscript = try #require(store.transcript(forTab: tabID))
        guard case .toolCall(let completedCall)? = completedTranscript.messages.first?.blocks.first else {
            Issue.record("expected ExitPlanMode toolCall block after completion")
            return
        }
        #expect(completedCall.name == "ExitPlanMode")
        #expect(completedCall.result == "Plan approved.")
        #expect(completedCall.interactive == .plan(markdown: "# Inline Plan\n\n1. Ship it", filePath: "/tmp/inline-plan.md"))
    }

    @Test func ordinarySwitchModeWithoutPlanDoesNotSetPlanFilePath() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_switch_regular"),
            "title": .string("Switch mode"),
            "kind": .string("switch_mode"),
            "status": .string("in_progress"),
            "rawInput": .object(["mode": .string("code")]),
            "locations": .array([.object(["path": .string("/tmp/not-a-plan.swift")])])
        ]))

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("call_switch_regular"),
            "status": .string("completed"),
            "content": .array([
                .object([
                    "type": .string("content"),
                    "content": .object(["type": .string("text"), "text": .string("Switched to code mode.")])
                ])
            ])
        ]))

        let transcript = try #require(store.transcript(forTab: tabID))
        #expect(transcript.planFilePath == nil)
        guard case .toolCall(let call)? = transcript.messages.first?.blocks.first else {
            Issue.record("expected SwitchMode toolCall block")
            return
        }
        #expect(call.name == "SwitchMode")
        #expect(call.interactive == nil)
    }

    @Test func transcriptCachesStorageAcrossIdleReadsAndPatchesStreamingUpdatesIncrementally() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.recordUserMessage(tabID: tabID, blocks: [.text("Investigate scroll jank")])
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_diff"),
            "title": .string("Sources/View.swift"),
            "kind": .string("edit"),
            "status": .string("completed"),
            "content": .array([
                .object([
                    "type": .string("diff"),
                    "path": .string("Sources/View.swift"),
                    "oldText": .string("a\nb\nc"),
                    "newText": .string("a\nB\nc")
                ])
            ])
        ]))

        let first = try #require(store.transcript(forTab: tabID))
        let second = try #require(store.transcript(forTab: tabID))
        let firstBase = first.messages.withUnsafeBufferPointer(\.baseAddress)
        let secondBase = second.messages.withUnsafeBufferPointer(\.baseAddress)
        #expect(firstBase != nil)
        #expect(firstBase == secondBase)

        // Multiple updates before the next read: thought -> assistant -> tool_call.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Thinking...")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Part 1 ")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Part 2")])
        ]))

        let streamed = try #require(store.transcript(forTab: tabID))
        #expect(streamed.messages.count == 4)
        #expect(streamed.messages[0] == first.messages[0])
        #expect(streamed.messages[1] == first.messages[1])
        #expect(streamed.messages[2].blocks == [.thinking("Thinking...")])
        #expect(!streamed.messages[2].isLive)
        #expect(streamed.messages[3].blocks == [.markdown("Part 1 Part 2")])
        #expect(streamed.messages[3].isLive)

        // A second idle read shares the exact same cached backing buffer again.
        let streamedAgain = try #require(store.transcript(forTab: tabID))
        #expect(streamed.messages.withUnsafeBufferPointer(\.baseAddress) == streamedAgain.messages.withUnsafeBufferPointer(\.baseAddress))

        // Incremental patch on planFilePath and finishAssistantTurn updates cached transcript accurately.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_plan"),
            "name": .string("exit_plan_mode"),
            "kind": .string("switch_mode"),
            "status": .string("pending"),
            "rawInput": .object([
                "plan": .string("# Plan"),
                "planFilePath": .string("/tmp/cached-plan.md")
            ])
        ]))
        let withPlan = try #require(store.transcript(forTab: tabID))
        #expect(withPlan.planFilePath == "/tmp/cached-plan.md")
        #expect(!withPlan.messages[3].isLive)
        #expect(withPlan.messages[4].isLive)

        store.finishAssistantTurn(tabID: tabID)
        let finished = try #require(store.transcript(forTab: tabID))
        #expect(finished.messages.allSatisfy { !$0.isLive })
    }

    @Test func streamingInOneTabDoesNotInvalidateOtherTabObservers() {
        let store = AntigravityItemStore()
        let tabA = UUID()
        let tabB = UUID()

        store.recordUserMessage(tabID: tabA, blocks: [.text("Tab A prompt")])
        _ = store.transcript(forTab: tabA)

        let tabAChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.transcript(forTab: tabA)
            _ = store.revision(forTab: tabA)
        } onChange: {
            tabAChanged.withLock { $0 = true }
        }

        // Creating, streaming into, replaying, and forgetting tabB must not invalidate tabA.
        store.recordUserMessage(tabID: tabB, blocks: [.text("Tab B prompt")])
        store.applySessionUpdate(tabID: tabB, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Streaming in B")])
        ]))
        store.beginReplay(tabID: tabB)
        store.applySessionUpdate(tabID: tabB, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Replayed in B")])
        ]))
        store.commitReplay(tabID: tabB)
        store.forget(tabID: tabB)

        #expect(!tabAChanged.withLock { $0 })

        // Streaming into tabA itself MUST fire its observer.
        store.applySessionUpdate(tabID: tabA, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Reply in A")])
        ]))
        #expect(tabAChanged.withLock { $0 })
    }

    @Test func detectsWriteFileBrainPlanArtifactWithArtifactMetadata() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()
        let planPath = "/Users/tester/.gemini/antigravity-cli/brain/conv-123/implementation_plan.md"

        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_write_plan"),
            "name": .string("write_file"),
            "kind": .string("edit"),
            "status": .string("completed"),
            "rawInput": .object([
                "Path": .string(planPath),
                "Content": .string("# Plan\n\n1. Build it"),
                "ArtifactMetadata": .object([
                    "UserFacing": .bool(true),
                    "RequestFeedback": .bool(true),
                    "Summary": .string("Implementation plan")
                ])
            ])
        ]))

        let transcript = try #require(store.transcript(forTab: tabID))
        #expect(transcript.planFilePath == planPath)
        #expect(store.planFilePath(forTab: tabID) == planPath)

        // Tool call still renders as a normal edit tool call, not ExitPlanMode.
        guard case .toolCall(let call)? = transcript.messages.first?.blocks.first else {
            Issue.record("expected toolCall block")
            return
        }
        #expect(call.name == "Edit")
        #expect(call.interactive == nil)

        // Snake-case artifact_metadata with UserFacing only (no "plan" in filename) also qualifies.
        let tabID2 = UUID()
        let designPath = "/Users/tester/.gemini/antigravity-cli/brain/conv-456/architecture.md"
        store.applySessionUpdate(tabID: tabID2, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_write_design"),
            "name": .string("write_file"),
            "status": .string("completed"),
            "rawInput": .object([
                "file_path": .string(designPath),
                "artifact_metadata": .object([
                    "user_facing": .bool(true),
                    "request_feedback": .bool(false)
                ])
            ])
        ]))
        #expect(store.transcript(forTab: tabID2)?.planFilePath == designPath)
    }

    @Test func editFileOnBrainPlanSetsAndPreservesPlanFilePath() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()
        let planPath = "/Users/tester/.gemini/antigravity-cli/brain/conv-edit/Migration_Plan.md"

        // edit_file with no ArtifactMetadata still matches *plan*.md in brain/<conv>/.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_edit_plan"),
            "name": .string("edit_file"),
            "status": .string("completed"),
            "rawInput": .object([
                "Path": .string(planPath),
                "Target": .string("old"),
                "Replacement": .string("new")
            ])
        ]))
        #expect(store.transcript(forTab: tabID)?.planFilePath == planPath)

        // kind == "edit" with path only in locations also detects *plan*.md.
        let tabID2 = UUID()
        let locationsPlanPath = "/Users/tester/.gemini/antigravity-cli/brain/conv-loc/plan.md"
        store.applySessionUpdate(tabID: tabID2, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_loc_plan"),
            "kind": .string("edit"),
            "status": .string("completed"),
            "locations": .array([.object(["path": .string(locationsPlanPath)])])
        ]))
        #expect(store.transcript(forTab: tabID2)?.planFilePath == locationsPlanPath)

        // Editing an already-tracked non-"plan"-named artifact preserves it.
        let tabID3 = UUID()
        let customPath = "/Users/tester/.gemini/antigravity-cli/brain/conv-custom/spec.md"
        store.applySessionUpdate(tabID: tabID3, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_write_spec"),
            "name": .string("write_file"),
            "status": .string("completed"),
            "rawInput": .object([
                "Path": .string(customPath),
                "ArtifactMetadata": .object(["RequestFeedback": .bool(true)])
            ])
        ]))
        #expect(store.transcript(forTab: tabID3)?.planFilePath == customPath)

        store.applySessionUpdate(tabID: tabID3, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_edit_spec"),
            "name": .string("edit_file"),
            "status": .string("completed"),
            "rawInput": .object(["Path": .string(customPath)])
        ]))
        #expect(store.transcript(forTab: tabID3)?.planFilePath == customPath)
    }

    @Test func ignoresWalkthroughScratchAndSystemGeneratedArtifactsWithoutOverwritingPlan() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()
        let planPath = "/Users/tester/.gemini/antigravity-cli/brain/conv-789/plan.md"

        // Walkthrough before any plan is ignored.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_walkthrough_1"),
            "name": .string("write_file"),
            "status": .string("completed"),
            "rawInput": .object([
                "Path": .string("/Users/tester/.gemini/antigravity-cli/brain/conv-789/walkthrough.md"),
                "ArtifactMetadata": .object(["UserFacing": .bool(true), "RequestFeedback": .bool(true)])
            ])
        ]))
        #expect(store.transcript(forTab: tabID)?.planFilePath == nil)

        // Record a real plan file.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_plan"),
            "name": .string("write_file"),
            "status": .string("completed"),
            "rawInput": .object([
                "Path": .string(planPath),
                "ArtifactMetadata": .object(["UserFacing": .bool(true), "RequestFeedback": .bool(true)])
            ])
        ]))
        #expect(store.transcript(forTab: tabID)?.planFilePath == planPath)

        // Subsequent walkthrough.md, scratch/*.md, and .system_generated/*.md must not overwrite it.
        let ignoredPaths = [
            "/Users/tester/.gemini/antigravity-cli/brain/conv-789/Walkthrough.md",
            "/Users/tester/.gemini/antigravity-cli/brain/conv-789/scratch/plan.md",
            "/Users/tester/.gemini/antigravity-cli/brain/conv-789/.system_generated/plan.md",
            "/Users/tester/.gemini/antigravity-cli/brain/conv-789/.hidden_plan.md"
        ]
        for (index, ignoredPath) in ignoredPaths.enumerated() {
            store.applySessionUpdate(tabID: tabID, update: .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call_ignored_\(index)"),
                "name": .string("write_file"),
                "status": .string("completed"),
                "rawInput": .object([
                    "Path": .string(ignoredPath),
                    "ArtifactMetadata": .object(["UserFacing": .bool(true), "RequestFeedback": .bool(true)])
                ])
            ]))
            #expect(store.transcript(forTab: tabID)?.planFilePath == planPath)
        }
    }

    @Test func nonBrainMarkdownFilesAreNotMisclassifiedAsPlanFiles() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        let nonBrainPaths = [
            "/Users/tester/Development/plume/README.md",
            "/Users/tester/Development/plume/docs/plan.md",
            "/tmp/implementation_plan.md",
            "/Users/tester/.gemini/antigravity-cli/brain/conv-1/notes.txt"
        ]
        for (index, path) in nonBrainPaths.enumerated() {
            store.applySessionUpdate(tabID: tabID, update: .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call_non_brain_\(index)"),
                "name": .string("write_file"),
                "kind": .string("edit"),
                "status": .string("completed"),
                "rawInput": .object([
                    "Path": .string(path),
                    "ArtifactMetadata": .object(["UserFacing": .bool(true), "RequestFeedback": .bool(true)])
                ])
            ]))
        }

        #expect(store.transcript(forTab: tabID)?.planFilePath == nil)
    }

    @Test func setPlanFilePathIfUnsetDoesNotOverwriteDetectedPlan() {
        let store = AntigravityItemStore()
        let tabID = UUID()
        let firstPath = "/Users/tester/.gemini/antigravity-cli/brain/conv-1/first_plan.md"
        let secondPath = "/Users/tester/.gemini/antigravity-cli/brain/conv-1/second_plan.md"

        store.setPlanFilePathIfUnset(firstPath, forTab: tabID)
        #expect(store.transcript(forTab: tabID)?.planFilePath == firstPath)

        store.setPlanFilePathIfUnset(secondPath, forTab: tabID)
        #expect(store.transcript(forTab: tabID)?.planFilePath == firstPath)
    }

    @Test func discoveredPlanFileReachesAnAlreadyRenderedTranscript() {
        let store = AntigravityItemStore()
        let tabID = UUID()
        let planPath = "/Users/tester/.gemini/antigravity-cli/brain/conv-1/plan.md"
        store.recordUserMessage(tabID: tabID, blocks: [.text("Make a plan")])
        #expect(store.transcript(forTab: tabID)?.planFilePath == nil)

        let revision = store.revision(forTab: tabID)
        store.setPlanFilePathIfUnset(planPath, forTab: tabID)

        #expect(store.revision(forTab: tabID) == revision + 1)
        #expect(store.transcript(forTab: tabID)?.planFilePath == planPath)
        #expect(store.transcript(forTab: tabID)?.messages.count == 1)
    }

    @Test func replayReportsItsOwnPlanFileUntilItEnds() {
        let store = AntigravityItemStore()
        let tabID = UUID()
        let brain = "/Users/tester/.gemini/antigravity-cli/brain/conv-1"
        store.setPlanFilePathIfUnset("\(brain)/old_plan.md", forTab: tabID)

        store.beginReplay(tabID: tabID)
        #expect(store.planFilePath(forTab: tabID) == nil)
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call"),
            "toolCallId": .string("call_replayed_plan"),
            "name": .string("write_file"),
            "status": .string("completed"),
            "rawInput": .object(["Path": .string("\(brain)/new_plan.md")])
        ]))
        #expect(store.planFilePath(forTab: tabID) == "\(brain)/new_plan.md")
        #expect(store.transcript(forTab: tabID)?.planFilePath == "\(brain)/old_plan.md")

        store.restoreReplay(tabID: tabID)
        #expect(store.planFilePath(forTab: tabID) == "\(brain)/old_plan.md")
    }

    @Test func offlineCacheRestoresBeforeReconnectAndClearsSavedCopyOnHydration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plume-ag-store-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)
        let tabID = UUID()
        let planPath = "/Users/tester/.gemini/antigravity-cli/brain/sess_cached/plan.md"

        // First launch: bind, record live conversation + plan path, and flush.
        let writer = AntigravityItemStore(cache: cache)
        writer.bind(tabID: tabID, sessionID: "sess_cached")
        writer.recordUserMessage(tabID: tabID, blocks: [.text("Cached question")])
        writer.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Cached answer")])
        ]))
        writer.setPlanFilePathIfUnset(planPath, forTab: tabID)
        #expect(writer.boundSnapshotReader(tabID: tabID, sessionID: "sess_cached") != nil)
        #expect(writer.boundSnapshotReader(tabID: tabID, sessionID: "sess_other") == nil)
        await writer.flush(tabID: tabID)

        // Relaunch: restore before connecting.
        let restored = AntigravityItemStore(cache: cache)
        var latestEvents: [String?] = []
        restored.onLatestItemChanged = { id, itemID in
            if id == tabID { latestEvents.append(itemID) }
        }
        await restored.restore(tabID: tabID, sessionID: "sess_cached")

        #expect(restored.isSavedCopy(forTab: tabID))
        #expect(!restored.isRestoring(forTab: tabID))
        #expect(!restored.restoreFoundNoHistory(forTab: tabID))
        let transcript = try #require(restored.transcript(forTab: tabID))
        #expect(transcript.messages.count == 2)
        #expect(transcript.messages[0].blocks == [.markdown("Cached question")])
        #expect(transcript.messages[1].blocks == [.markdown("Cached answer")])
        #expect(transcript.messages.allSatisfy { !$0.isLive })
        #expect(transcript.planFilePath == planPath)
        #expect(latestEvents == [restored.latestUnreadToken(forTab: tabID)])

        // Appending a new turn after session/resume must not collide with restored IDs.
        restored.historyHydrated(tabID: tabID)
        #expect(!restored.isSavedCopy(forTab: tabID))
        restored.recordUserMessage(tabID: tabID, blocks: [.text("Follow-up after resume")])
        let afterResume = try #require(restored.transcript(forTab: tabID))
        #expect(afterResume.messages.count == 3)
        #expect(afterResume.messages[0].blocks == [.markdown("Cached question")])
        #expect(afterResume.messages[2].blocks == [.markdown("Follow-up after resume")])
        #expect(Set(afterResume.messages.map(\.id)).count == 3)

        // forget(tabID:) removes the on-disk cache file.
        await restored.flush(tabID: tabID)
        restored.forget(tabID: tabID)
        await restored.flush(tabID: tabID)
        #expect(await cache.load(tabID: tabID, sessionID: "sess_cached") == nil)
    }

    @Test func restoreFoundNoHistoryAndHydratedStoreIgnoresLateCacheRestore() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plume-ag-store-miss-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)
        let missingTab = UUID()
        let store = AntigravityItemStore(cache: cache)
        #expect(!store.restoreFoundNoHistory(forTab: missingTab))

        await store.restore(tabID: missingTab, sessionID: "sess_none")
        #expect(store.restoreFoundNoHistory(forTab: missingTab))
        #expect(!store.isSavedCopy(forTab: missingTab))

        // Seed cache for another tab, hydrate live first, then verify restore does not overwrite.
        let hydratedTab = UUID()
        await cache.schedule(tabID: hydratedTab, snapshot: .init(
            sessionID: "sess_live",
            entries: [AntigravityItemStore.Entry(id: "assistant-1", kind: .assistantText(text: "Stale cached", images: []), isLive: false)]
        ))
        await cache.flush(tabID: hydratedTab)

        store.bind(tabID: hydratedTab, sessionID: "sess_live")
        store.beginReplay(tabID: hydratedTab)
        store.applySessionUpdate(tabID: hydratedTab, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Authoritative live")])
        ]))
        store.commitReplay(tabID: hydratedTab)
        store.finishAssistantTurn(tabID: hydratedTab)
        store.historyHydrated(tabID: hydratedTab)

        await store.restore(tabID: hydratedTab, sessionID: "sess_live")
        #expect(!store.isSavedCopy(forTab: hydratedTab))
        #expect(store.transcript(forTab: hydratedTab)?.messages.map(\.blocks) == [[.markdown("Authoritative live")]])
    }

    @Test func preRestoreLiveMessagesRemapCollidingGeneratedIDsAndStayAfterCachedHistory() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        // Pre-restore live entries start from nextSequence == 0, producing user-1 and assistant-2
        // that collide with the cached history's generated IDs, plus a live tool call update
        // for a server-owned toolCallId that also exists in the cached snapshot.
        store.recordUserMessage(tabID: tabID, blocks: [.text("Live prompt")])
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Live reply ")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("call_shared"),
            "kind": .string("execute"),
            "status": .string("completed"),
            "rawOutput": .string("Live output")
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Streaming tail ")])
        ]))

        let cachedTool = AntigravityItemStore.ToolCallSnapshot(
            id: "call_shared",
            title: "Run command",
            rawToolName: nil,
            kind: "execute",
            status: "in_progress",
            content: [],
            diffs: [],
            locations: [],
            rawInput: .object(["command": .string("echo hi")]),
            rawOutput: nil,
            workflowRunID: nil,
            planMarkdown: nil,
            planFilePath: nil
        )
        let snapshot = AntigravityHistoryCache.Snapshot(
            sessionID: "sess_overlap",
            entries: [
                AntigravityItemStore.Entry(id: "user-1", kind: .user(blocks: [.markdown("Cached prompt")]), isLive: false),
                AntigravityItemStore.Entry(id: "assistant-2", kind: .assistantText(text: "Cached reply", images: []), isLive: false),
                AntigravityItemStore.Entry(id: "call_shared", kind: .toolCall(cachedTool), isLive: false),
                AntigravityItemStore.Entry(id: "assistant-3", kind: .assistantText(text: "Cached follow-up", images: []), isLive: false)
            ]
        )

        store.restoreSnapshot(tabID: tabID, snapshot: snapshot)

        // Continuing to stream into the active live assistant message (originally assistant-3)
        // must append to its remapped ID rather than mutating cached assistant-3.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("more")])
        ]))
        // A new user message after restore must receive a fresh ID strictly above all existing IDs.
        store.recordUserMessage(tabID: tabID, blocks: [.text("Post-restore prompt")])

        let transcript = try #require(store.transcript(forTab: tabID))
        let messages = transcript.messages
        #expect(messages.count == 8)
        #expect(Set(messages.map(\.id)).count == 8)

        // Cached history comes first, with the server tool call updated in place by the live entry.
        #expect(messages[0].id == "user-1")
        #expect(messages[0].blocks == [.markdown("Cached prompt")])
        #expect(messages[1].id == "assistant-2")
        #expect(messages[1].blocks == [.markdown("Cached reply")])
        #expect(messages[2].id == "call_shared")
        if case .toolCall(let call)? = messages[2].blocks.first {
            #expect(call.result == "Live output")
            #expect(!call.didFail)
        } else {
            Issue.record("expected live tool call in place for call_shared")
        }
        #expect(messages[3].id == "assistant-3")
        #expect(messages[3].blocks == [.markdown("Cached follow-up")])
        #expect(!messages[3].isLive)

        // Pre-restore live messages follow chronologically with remapped generated IDs.
        #expect(messages[4].id != "user-1")
        #expect(messages[4].blocks == [.markdown("Live prompt")])
        #expect(messages[5].id != "assistant-2")
        #expect(messages[5].blocks == [.markdown("Live reply ")])
        #expect(messages[6].id != "assistant-3")
        #expect(messages[6].blocks == [.markdown("Streaming tail more")])
        #expect(messages[7].blocks == [.markdown("Post-restore prompt")])
    }

    @Test func restoringAnIDWithTheLargestSequenceNumberDoesNotOverflow() {
        let store = AntigravityItemStore()
        let tabID = UUID()
        let largest = "call-\(Int.max)"
        store.restoreSnapshot(tabID: tabID, snapshot: AntigravityHistoryCache.Snapshot(
            sessionID: "sess_overflow",
            entries: [AntigravityItemStore.Entry(id: largest, kind: .user(blocks: [.markdown("Cached")]), isLive: false)]
        ))

        store.recordUserMessage(tabID: tabID, blocks: [.text("Next")])

        #expect(store.transcript(forTab: tabID)?.messages.map(\.id) == [largest, "user-2"])
    }

    @Test func proseMessageExtractsUserAssistantPlanAndSessionNotesSkippingThinkingAndTools() throws {
        let image = ChatImage(mediaType: "image/png", base64: "iVBORw0KGgo=")
        let childNote = ChildSessionFormats.messageFromChildNote(
            child: .init(sessionID: "child-1", title: "Helper", name: "helper"),
            text: "Found the needle"
        )
        let toolSnapshot = AntigravityItemStore.ToolCallSnapshot(
            id: "call_1",
            title: "Run bash",
            rawToolName: "run_command",
            kind: "execute",
            status: "completed",
            content: [],
            diffs: [],
            locations: [],
            rawInput: .object(["command": .string("echo needle")]),
            rawOutput: .string("tool needle output"),
            workflowRunID: nil,
            planMarkdown: nil,
            planFilePath: nil
        )
        let entries: [AntigravityItemStore.Entry] = [
            .init(id: "user-1", kind: .user(blocks: [.markdown("User **prompt**"), .image(image)]), isLive: false),
            .init(id: "user-img", kind: .user(blocks: [.image(image)]), isLive: false),
            .init(id: "user-note", kind: .user(blocks: [.markdown(childNote)]), isLive: false),
            .init(id: "thought-1", kind: .thought(text: "Internal thought needle"), isLive: false),
            .init(id: "call_1", kind: .toolCall(toolSnapshot), isLive: false),
            .init(id: "plan-1", kind: .plan(entries: [
                .init(content: "Inspect index", status: "completed", priority: nil),
                .init(content: "Write tests", status: "in_progress", priority: nil)
            ]), isLive: false),
            .init(id: "plan-empty", kind: .plan(entries: []), isLive: false),
            .init(id: "assistant-1", kind: .assistantText(text: "Final reply", images: [image]), isLive: true),
            .init(id: "assistant-empty", kind: .assistantText(text: "", images: [image]), isLive: false)
        ]

        let messages = entries.compactMap(AntigravityItemStore.proseMessage)
        #expect(messages.map(\.id) == ["user-1", "user-note", "plan-1", "assistant-1"])
        #expect(messages.allSatisfy { !$0.isLive })

        let searchEntries = ConversationSearchText.entries(of: messages)
        #expect(searchEntries.map(\.messageID) == ["user-1", "user-note", "plan-1", "assistant-1"])
        #expect(searchEntries.map(\.role) == [.user, .user, .assistant, .assistant])
        #expect(searchEntries[0].text == "User prompt")
        #expect(searchEntries[1].text == "Found the needle")
        #expect(searchEntries[2].text == "Plan\n[x] Inspect index\n[ ] Write tests")
        #expect(searchEntries[3].text == "Final reply")
    }

    @Test func contentRevisionsTracksMutationsWithoutBreakingPerTabIsolation() {
        let store = AntigravityItemStore()
        let tabA = UUID()
        let tabB = UUID()

        store.recordUserMessage(tabID: tabA, blocks: [.text("Prompt A")])
        _ = store.transcript(forTab: tabA)
        let initialRevA = store.contentRevisions[tabA]
        #expect(initialRevA != nil)

        let tabAViewInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.transcript(forTab: tabA)
            _ = store.revision(forTab: tabA)
        } onChange: {
            tabAViewInvalidated.withLock { $0 = true }
        }

        let revisionsObserved = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.contentRevisions
        } onChange: {
            revisionsObserved.withLock { $0 = true }
        }

        store.recordUserMessage(tabID: tabB, blocks: [.text("Prompt B")])
        #expect(revisionsObserved.withLock { $0 })
        #expect(!tabAViewInvalidated.withLock { $0 })
        #expect(store.contentRevisions[tabA] == initialRevA)
        let revB1 = store.contentRevisions[tabB] ?? 0
        #expect(revB1 > 0)

        store.applySessionUpdate(tabID: tabB, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Reply B")])
        ]))
        let revB2 = store.contentRevisions[tabB] ?? 0
        #expect(revB2 > revB1)

        store.discardReplayAndClear(tabID: tabB)
        let revB3 = store.contentRevisions[tabB] ?? 0
        #expect(revB3 > revB2)

        store.forget(tabID: tabB)
        #expect(store.contentRevisions[tabB] == nil)
        #expect(!tabAViewInvalidated.withLock { $0 })
    }

    /// An unanswered message outlives a relaunch, without a note another
    /// session put in front of it.
    @Test func unansweredMessagesSurviveARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-ag-unanswered-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)
        let tabID = UUID()
        let store = AntigravityItemStore(cache: cache)
        store.bind(tabID: tabID, sessionID: "sess")
        store.recordUserMessage(tabID: tabID, blocks: [.text("A note\n\nMine")], written: [.text("Mine")])
        await store.flush(tabID: tabID)

        let relaunched = AntigravityItemStore(cache: cache)
        await relaunched.restore(tabID: tabID, sessionID: "sess")
        #expect(relaunched.unansweredMessages(forTab: tabID) == [[.text("Mine")]])
        #expect(relaunched.holdsHistoryBeyondUnansweredMessages(forTab: tabID))

        let messageID = try #require(relaunched.latestItemID(forTab: tabID))
        relaunched.markMessageAnswered(tabID: tabID, id: messageID)
        #expect(relaunched.unansweredMessages(forTab: tabID).isEmpty)
        #expect(relaunched.holdsHistoryBeyondUnansweredMessages(forTab: tabID))
    }

    /// Each case is what the tab holds, what the replay holds, and which
    /// unanswered messages go back. `<` marks a reply, `?` an unanswered
    /// message and `#` an image.
    @Test(arguments: [
        (["go", "<one", "?go"], ["go", "<one"], ["go"]),
        (["go", "<two", "?go"], ["go", "<one", "go", "<two", "go"], []),
        (["go", "<two", "?go"], ["go", "<one", "go", "<two"], ["go"]),
        (["Hi", "<Hello", "?A", "?B"], ["Hi", "<Hello", "A"], ["B"]),
        (["?Lost"], [], ["Lost"]),
        (["?yes"], ["yesterday", "<Done"], ["yes"]),
        (["?A\n\nline", "?B"], ["A line", "B"], []),
        (["?A", "B", "<Done"], ["A", "B", "<Done"], []),
        (["?Refactor X", "Refactor X", "<Done"], ["Refactor X", "<Done"], []),
        (["?Refactor X", "?Refactor X"], ["Refactor X"], []),
        (["?Refactor X", "?Refactor X"], [], ["Refactor X"]),
        (["?fix it", "?please fix it"], ["please fix it"], ["fix it"]),
        (["?fix it", "please fix it", "<Done"], ["please fix it", "<Done"], ["fix it"]),
        (["continue", "<one", "#", "<two", "?continue"], ["continue", "<one", "#", "<two"], ["continue"]),
        (["continue", "<one", "#", "<two", "?continue"], ["continue", "<one", "<two"], ["continue"]),
        (["continue", "<one", "#", "<two", "?continue"], ["continue", "<one", "#", "<two", "continue"], []),
        (["X", "<Done", "?A"], ["X", "<Done", "A", "<Done"], []),
    ] as [([String], [String], [String])])
    func onlyMessagesMissingFromTheReplayAreReturned(tab: [String], replay: [String], missing: [String]) {
        let store = AntigravityItemStore()
        let tabID = UUID()
        func apply(_ line: String) {
            let isReply = line.hasPrefix("<")
            store.applySessionUpdate(tabID: tabID, update: .object([
                "sessionUpdate": .string(isReply ? "agent_message_chunk" : "user_message_chunk"),
                "content": line == "#"
                    ? .object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string("abc")])
                    : .object(["type": .string("text"), "text": .string(isReply ? String(line.dropFirst()) : line)]),
            ]))
        }
        for line in tab {
            let isUnanswered = line.hasPrefix("?")
            if line.hasPrefix("<") || line == "#" { apply(line); continue }
            let blocks: [UserContentBlock] = [.text(isUnanswered ? String(line.dropFirst()) : line)]
            store.recordUserMessage(tabID: tabID, blocks: blocks, written: isUnanswered ? blocks : nil)
        }

        store.beginReplay(tabID: tabID)
        replay.forEach(apply)
        #expect(store.takeMessagesMissingFromReplay(tabID: tabID) == missing.map { [.text($0)] })
    }

    /// Notes from other sessions and hidden context reach Antigravity with the
    /// message, so its copy reads differently from what the chat shows.
    @Test func aMessageMatchesByWhatWasSentWithIt() {
        let store = AntigravityItemStore()
        let tabID = UUID()
        store.recordUserMessage(
            tabID: tabID, blocks: [.text("A"), .text("A note"), .text("B")], written: [.text("A"), .text("B")],
            sent: [.text("Hidden context"), .text("A"), .text("A note"), .text("B")]
        )
        store.beginReplay(tabID: tabID)
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Hidden context\nA\nA note\nB")]),
        ]))
        #expect(store.takeMessagesMissingFromReplay(tabID: tabID).isEmpty)
        store.commitReplay(tabID: tabID)
        // Still unanswered in the replay, so a later refusal can return it.
        #expect(store.unansweredMessages(forTab: tabID) == [[.text([UserContentBlock.text("A"), .text("B")].plainText)]])
    }

    /// Each case is what the message says, which of its two images still have
    /// data, which images the replay holds, and whether the message is held.
    @Test(arguments: [
        ("Look", ["one", "two"], ["one", "two"], true), ("Look", ["one", "two"], ["one"], false),
        ("Look", ["one", "two"], [], false), ("Look", ["one", ""], ["one"], true), ("Look", ["", ""], [], true),
        ("", ["one", "two"], ["one", "two"], true), ("", ["one", "two"], ["one"], false),
        ("", ["one", ""], ["one"], true),
    ] as [(String, [String], [String], Bool)])
    func aMessageIsHeldOnlyWithItsImages(text: String, images: [String], replayed: [String], isHeld: Bool) {
        func image(_ data: String) -> ChatImage { ChatImage(mediaType: "image/png", base64: data) }
        func entry(_ images: [String], unanswered: Bool) -> AntigravityItemStore.Entry {
            let blocks = (text.isEmpty ? [] : [AntigravityItemStore.UserBlock.markdown(text)]) + images.map { .image(image($0)) }
            return .init(id: "user-1", kind: .user(blocks: blocks), isLive: false, unanswered: unanswered ? .init() : nil)
        }
        let match = AntigravityReplayMatch(
            current: [entry(images, unanswered: true)], replayed: [entry(replayed, unanswered: false)]
        )
        let returned = (text.isEmpty ? [] : [UserContentBlock.text(text)])
            + images.filter { !$0.isEmpty }.map { .image(image($0)) }
        #expect(match.missing == (isHeld ? [] : [returned]))
        #expect(match.found.isEmpty == !isHeld)
    }

    /// Antigravity runs two messages it never answered into one.
    @Test func messagesJoinedInTheReplayStayUnansweredApart() {
        let store = AntigravityItemStore()
        let tabID = UUID()
        for text in ["First", "Second"] {
            store.recordUserMessage(tabID: tabID, blocks: [.text(text)], written: [.text(text)])
        }
        store.beginReplay(tabID: tabID)
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("FirstSecond")]),
        ]))
        #expect(store.takeMessagesMissingFromReplay(tabID: tabID).isEmpty)
        store.commitReplay(tabID: tabID)
        #expect(store.unansweredMessages(forTab: tabID) == [[.text("First\n\nSecond")]])
    }

    /// Codex and Claude keep their own history, so nothing is lost there.
    @Test func onlyAntigravityHistoryIsDeletedByANewChat() {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        defer { AntigravityItemStore.shared.forget(tabID: tab.id) }
        #expect(!TaskStore.newChatDeletesHistory(of: tab))
        tab.provider = .antigravity
        #expect(!TaskStore.newChatDeletesHistory(of: tab))
        AntigravityItemStore.shared.recordUserMessage(tabID: tab.id, blocks: [.text("Saved")])
        #expect(TaskStore.newChatDeletesHistory(of: tab))
        tab.provider = .claudeCode
        #expect(!TaskStore.newChatDeletesHistory(of: tab))
    }

    @Test func latestUnreadTokenSurvivesSequenceRenumberingAndChangesOnNewReply() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()
        var latestEvents: [String?] = []
        store.onLatestItemChanged = { id, token in
            if id == tabID { latestEvents.append(token) }
        }

        // Turn 1: user + thought + streamed assistant reply -> assistant-3.
        store.recordUserMessage(tabID: tabID, blocks: [.text("Hello")])
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Thinking...")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Final ")])
        ]))
        let countAfterFirstChunk = latestEvents.count
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("answer.")])
        ]))
        // Streaming chunks for the same live entry do not re-emit onLatestItemChanged.
        #expect(latestEvents.count == countAfterFirstChunk)

        store.finishAssistantTurn(tabID: tabID)
        let settledToken = try #require(store.latestUnreadToken(forTab: tabID))
        #expect(latestEvents.last == settledToken)
        #expect(store.latestItemID(forTab: tabID) == "assistant-3")

        // Replay omits the thought so the identical reply renumbers to assistant-2.
        let countBeforeReplay = latestEvents.count
        store.beginReplay(tabID: tabID)
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Hello")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Final answer.")])
        ]))
        store.commitReplay(tabID: tabID)
        store.finishAssistantTurn(tabID: tabID)

        #expect(store.latestItemID(forTab: tabID) == "assistant-2")
        #expect(store.latestUnreadToken(forTab: tabID) == settledToken)
        #expect(latestEvents.count == countBeforeReplay)

        // A genuinely new reply changes the unread token.
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Follow-up answer.")])
        ]))
        store.finishAssistantTurn(tabID: tabID)
        let newerToken = try #require(store.latestUnreadToken(forTab: tabID))
        #expect(newerToken != settledToken)
        #expect(latestEvents.last == newerToken)
    }
}
