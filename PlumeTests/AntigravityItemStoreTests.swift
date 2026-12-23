import Foundation
import Testing

@testable import Plume

@MainActor
struct AntigravityItemStoreTests {
    @Test func recordsUserMessageAndStreamsThoughtAndAssistantChunks() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()
        var latestEvents: [String] = []
        store.onLatestItemChanged = { id, itemID in
            if id == tabID { latestEvents.append(itemID) }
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

    @Test func beginReplayClearsTranscriptToNilUntilChunksOrCommitAndRestoresSnapshot() throws {
        let store = AntigravityItemStore()
        let tabID = UUID()

        store.recordUserMessage(tabID: tabID, blocks: [.text("Stale message")])
        let revisionBefore = store.revision(forTab: tabID)

        // beginReplay removes the active transcript so readiness waits for replay chunks.
        store.beginReplay(tabID: tabID)
        #expect(store.revision(forTab: tabID) == revisionBefore + 1)
        #expect(store.transcript(forTab: tabID) == nil)

        // restoreReplay before any chunk restores the snapshotted transcript.
        store.restoreReplay(tabID: tabID)
        let restoredBeforeChunks = try #require(store.transcript(forTab: tabID))
        #expect(restoredBeforeChunks.messages.count == 1)
        #expect(restoredBeforeChunks.messages[0].blocks == [.markdown("Stale message")])

        // An empty resumed session resolves to an empty non-nil Transcript on commitReplay.
        store.beginReplay(tabID: tabID)
        #expect(store.transcript(forTab: tabID) == nil)
        store.commitReplay(tabID: tabID)
        let emptyCommitted = try #require(store.transcript(forTab: tabID))
        #expect(emptyCommitted.messages.isEmpty)

        // Replayed chunks immediately make transcript non-nil and replace prior history.
        store.recordUserMessage(tabID: tabID, blocks: [.text("Outdated")])
        store.beginReplay(tabID: tabID)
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
        store.commitReplay(tabID: tabID)
        store.finishAssistantTurn(tabID: tabID)

        let replayed = try #require(store.transcript(forTab: tabID))
        #expect(replayed.messages.count == 2)
        #expect(replayed.messages[0].role == .user)
        #expect(replayed.messages[0].blocks == [.markdown("Replayed prompt")])
        #expect(replayed.messages[1].role == .assistant)
        #expect(replayed.messages[1].blocks == [.markdown("Replayed reply")])
        #expect(!replayed.messages[1].isLive)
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
}
