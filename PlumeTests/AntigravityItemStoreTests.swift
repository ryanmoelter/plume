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
}
