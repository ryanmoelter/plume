import Foundation
import Observation
import Synchronization
import Testing
@testable import Plume

@MainActor
struct CodexItemStoreTests {
    @Test func streamingOnlyInvalidatesTheObservedTab() {
        let store = CodexItemStore()
        let first = UUID(), second = UUID()
        for tab in [first, second] {
            store.appendText(tabID: tab, itemID: "a", type: "agentMessage", field: "text", delta: "Hello")
        }
        let changed = Mutex(false)
        withObservationTracking {
            _ = store.transcript(forTab: first)
        } onChange: { changed.withLock { $0 = true } }
        store.append(tabID: second, itemID: "a", field: "text", delta: "!")
        #expect(!changed.withLock { $0 })
        store.append(tabID: first, itemID: "a", field: "text", delta: "?")
        #expect(changed.withLock { $0 })
        #expect(store.transcript(forTab: first)?.messages.first?.blocks == [.markdown("Hello?")])
    }

    @Test func streamingPreservesOrderAcrossHiddenRowsAndTurnEndings() throws {
        let store = CodexItemStore(), tab = UUID()
        func write(_ id: String, _ text: String) {
            store.appendText(tabID: tab, itemID: id, turnID: "turn", type: "agentMessage", field: "text", delta: text)
        }
        write("first", "One")
        store.upsert(tabID: tab, item: .object(["id": .string("middle"), "type": .string("agentMessage")]), turnID: "turn")
        #expect(store.transcript(forTab: tab)?.messages.count == 1)
        write("last", "Three")
        #expect(store.transcript(forTab: tab)?.messages.count == 2)
        write("middle", "Two")
        write("first", "!")
        let live = try #require(store.transcript(forTab: tab))
        #expect(live.messages.map(\.blocks) == [[.markdown("One!")], [.markdown("Two")], [.markdown("Three")]])
        store.completeTurn(tabID: tab, turnID: "turn", items: [])
        #expect(store.transcript(forTab: tab)?.messages.map(\.closesTurn) == [false, false, true])
        write("middle", "!")
        #expect(store.transcript(forTab: tab)?.messages.map(\.closesTurn) == [false, false, true])
        #expect(live.messages.last?.isLive == true)
    }

    @Test func restoreWithNoSavedHistoryReportsNone() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CodexItemStore(cache: CodexHistoryCache(directory: directory))
        let tabID = UUID()
        #expect(!store.restoreFoundNoHistory(forTab: tabID))
        await store.restore(tabID: tabID, threadID: "thread")
        #expect(store.restoreFoundNoHistory(forTab: tabID))
        #expect(store.transcript(forTab: tabID) == nil)

        store.upsert(tabID: tabID, item: item([
            "id": .string("reply"), "type": .string("agentMessage"), "text": .string("Hi")
        ]), turnID: "turn", lifecycle: .completed)
        #expect(!store.restoreFoundNoHistory(forTab: tabID))
    }

    @Test func rebindingClearsARestoreStillWaiting() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CodexItemStore(cache: CodexHistoryCache(directory: directory))
        let tabID = UUID()
        // Run up to the hop to the cache actor before rebinding on the main actor.
        let restore = Task.immediate { await store.restore(tabID: tabID, threadID: "T1") }
        try #require(store.isRestoring(forTab: tabID), "the T1 load finished before the rebind could interrupt it")

        store.bind(tabID: tabID, threadID: "T2")
        #expect(!store.isRestoring(forTab: tabID))
        await restore.value

        #expect(!store.isRestoring(forTab: tabID))
        #expect(!store.restoreFoundNoHistory(forTab: tabID))
    }

    @Test func completedPlanIsDockedAndRemainsInChatHistory() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.upsert(tabID: tabID, item: item([
            "id": .string("proposal"), "type": .string("plan"),
            "text": .string("# Parser\n\nAdd the parser")
        ]), turnID: "turn", lifecycle: .completed)

        #expect(store.transcript(forTab: tabID)?.messages.first?.blocks == [
            .markdown("## Plan\n\n# Parser\n\nAdd the parser")
        ])
        #expect(store.latestPendingPlan(forTab: tabID) == .init(
            id: "turn#proposal", markdown: "# Parser\n\nAdd the parser"
        ))
    }

    @Test func historyPlanWithoutAStatusRestoresAsPending() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.mergeHistory(tabID: tabID, entries: [.object([
            "turnId": .string("planning"),
            "item": .object([
                "id": .string("proposal"),
                "type": .string("plan"),
                "text": .string("# Recovered plan\n\nMake the change")
            ])
        ])], since: store.revision(forTab: tabID))

        #expect(store.latestPendingPlan(forTab: tabID) == .init(
            id: "planning#proposal",
            markdown: "# Recovered plan\n\nMake the change"
        ))
        #expect(store.transcript(forTab: tabID)?.messages.first?.blocks == [
            .markdown("## Plan\n\n# Recovered plan\n\nMake the change")
        ])
    }

    @Test func aLaterUserTurnKeepsAnOldPlanFromResurrecting() {
        let store = CodexItemStore()
        let tabID = UUID()
        store.upsert(tabID: tabID, item: item([
            "id": .string("proposal"), "type": .string("plan"), "text": .string("Do it")
        ]), turnID: "one", lifecycle: .completed)
        store.upsert(tabID: tabID, item: item([
            "id": .string("answer"), "type": .string("userMessage"),
            "content": .array([.object(["type": .string("text"), "text": .string("Implement")])])
        ]), turnID: "two", lifecycle: .completed)

        #expect(store.latestPendingPlan(forTab: tabID) == nil)
    }

    @Test(arguments: ["alert", "peer", "parent's peer message", "parent", "note before the user's text"])
    func onlyTheUserOrTheParentSettlesAPlan(sender: String) {
        let lead = ChildSessionFormats.Participant(sessionID: "lead", title: "Lead", name: nil)
        func peerNote(_ relation: ChildSessionFormats.SenderRelation) -> String {
            ChildSessionFormats.messageFromAgentNote(sender: lead, relation: relation, canReply: true, text: "Schema is final")
        }
        let text = switch sender {
        case "alert":
            ChildSessionFormats.quotaAlertNote(
                [.init(windowID: "5h", label: "5h", percent: 71, resetsAt: nil, threshold: 70)], provider: "Codex", now: .now
            )
        case "peer": peerNote(.unrelated)
        case "parent's peer message": peerNote(.parent)
        case "parent": ChildSessionFormats.messageFromParentNote(parent: lead, text: "Go ahead")
        default: peerNote(.unrelated) + "\n\nImplement"
        }
        let store = CodexItemStore()
        let tabID = UUID()
        for entry in [
            item(["id": .string("proposal"), "type": .string("plan"), "text": .string("Do it")]),
            item(["id": .string("later"), "type": .string("userMessage"), "content": .array([
                .object(["type": .string("text"), "text": .string(text)])
            ])]),
            item(["id": .string("reply"), "type": .string("agentMessage"), "text": .string("Noted")])
        ] {
            store.upsert(tabID: tabID, item: entry, turnID: "turn", lifecycle: .completed)
        }

        let staysPending = ["alert", "peer", "parent's peer message"].contains(sender)
        #expect((store.latestPendingPlan(forTab: tabID) != nil) == staysPending)
    }

    @Test func historyKeepsServerOrderAndReplacesItemsByID() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.replace(tabID: tabID, items: [
            item(["id": .string("u"), "type": .string("userMessage"), "content": .array([
                .object(["type": .string("text"), "text": .string("hello")])
            ])]),
            item(["id": .string("a"), "type": .string("agentMessage"), "text": .string("old")])
        ])
        store.upsert(tabID: tabID, item: item([
            "id": .string("a"), "type": .string("agentMessage"), "text": .string("new")
        ]))

        let transcript = try #require(store.transcript(forTab: tabID))
        #expect(transcript.messages.map(\.id) == ["u", "a"])
        #expect(transcript.messages.last?.blocks == [.markdown("new")])
    }

    @Test func commandAndFileItemsBecomeTypedToolRows() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.replace(tabID: tabID, items: [
            item([
                "id": .string("command"), "type": .string("commandExecution"),
                "command": .string("swift test"), "aggregatedOutput": .string("ok"),
                "exitCode": .number(0)
            ]),
            item([
                "id": .string("edit"), "type": .string("fileChange"),
                "status": .string("completed"), "changes": .array([.object([
                    "path": .string("a.swift"), "kind": .string("update"),
                    "diff": .string("@@ -1 +1 @@\n-old\n+new")
                ])])
            ])
        ])

        let messages = try #require(store.transcript(forTab: tabID)).messages
        guard case .toolCall(let command) = messages[0].blocks[0],
              case .toolCall(let edit) = messages[1].blocks[0],
              case .diff(let diff) = edit.input
        else { Issue.record("Expected typed tool calls"); return }
        #expect(command.name == "Bash")
        #expect(command.result?.contains("ok") == true)
        #expect(diff.addedCount == 1)
        #expect(diff.removedCount == 1)
    }

    @Test func missingFileChangeStillHasSafeEmptyApprovalInput() {
        let store = CodexItemStore()
        #expect(store.fileChangeInput(tabID: UUID(), itemID: "missing").isEmpty)
    }

    @Test func historyUnwrapsEntriesAndPreservesUpdatesDuringPagination() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.upsert(tabID: tabID, item: item([
            "id": .string("a"), "type": .string("agentMessage"), "text": .string("old cache")
        ]))
        let revision = store.revision(forTab: tabID)
        store.upsert(tabID: tabID, item: item([
            "id": .string("b"), "type": .string("agentMessage"), "text": .string("newer live text")
        ]))
        store.upsert(tabID: tabID, item: item([
            "id": .string("tool"), "type": .string("commandExecution"), "command": .string("ls")
        ]))
        store.mergeHistory(tabID: tabID, entries: [
            item(["turnId": .string("turn"), "item": item([
                "id": .string("a"), "type": .string("agentMessage"), "text": .string("restored")
            ])]),
            item(["turnId": .string("turn"), "item": item([
                "id": .string("b"), "type": .string("agentMessage"), "text": .string("older page text")
            ])])
        ], since: revision)
        let transcript = try #require(store.transcript(forTab: tabID))
        #expect(transcript.messages.map(\.id) == ["turn#a", "turn#b", "tool"])
        #expect(transcript.messages[0].blocks == [.markdown("restored")])
        #expect(transcript.messages[1].blocks == [.markdown("newer live text")])
    }

    @Test func startedRowsKeepTheirPositionWhenCompletedInReverseOrder() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.upsert(tabID: tabID, item: item([
            "id": .string("a"), "type": .string("agentMessage"), "text": .string("")
        ]))
        store.upsert(tabID: tabID, item: item([
            "id": .string("tool"), "type": .string("commandExecution"), "command": .string("ls")
        ]))
        store.appendText(tabID: tabID, itemID: "a", type: "agentMessage", field: "text", delta: "Checking")
        store.upsert(tabID: tabID, item: item([
            "id": .string("tool"), "type": .string("commandExecution"), "command": .string("ls"),
            "aggregatedOutput": .string("done")
        ]))
        store.upsert(tabID: tabID, item: item([
            "id": .string("a"), "type": .string("agentMessage"), "text": .string("Checking files")
        ]))
        let transcript = try #require(store.transcript(forTab: tabID))
        #expect(transcript.messages.map(\.id) == ["a", "tool"])
        #expect(transcript.messages[0].blocks == [.markdown("Checking files")])
    }

    @Test func historyMergeKeepsMissingLiveRowsBeforeTheirLaterNeighbors() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        let revision = store.revision(forTab: tabID)
        for id in ["prose", "reasoning", "tool", "final"] {
            store.appendText(tabID: tabID, itemID: id, type: "agentMessage", field: "text", delta: id)
        }
        let liveRevision = store.revision(forTab: tabID)
        store.mergeHistory(tabID: tabID, entries: [
            item(["id": .string("old"), "type": .string("agentMessage"), "text": .string("History")]),
            item(["id": .string("tool"), "type": .string("agentMessage"), "text": .string("Stale")])
        ], since: revision)
        let transcript = try #require(store.transcript(forTab: tabID))
        #expect(transcript.messages.map(\.id) == ["old", "prose", "reasoning", "tool", "final"])
        #expect(transcript.messages[3].blocks == [.markdown("tool")])
        #expect(store.revision(forTab: tabID) == liveRevision)

        // A second pending history request must still recognize the same
        // notifications as newer, even after the first merge finishes, while
        // retaining the history already loaded.
        store.mergeHistory(tabID: tabID, entries: [], since: revision)
        #expect(store.transcript(forTab: tabID)?.messages.map(\.id) == ["old", "prose", "reasoning", "tool", "final"])
        store.appendText(tabID: tabID, itemID: "final", type: "agentMessage", field: "text", delta: " updated")
        #expect(store.revision(forTab: tabID) > liveRevision)
    }

    @Test func itemIDsAreStableWhenTurnsReuseAnItemID() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.upsert(tabID: tabID, item: item([
            "id": .string("same"), "type": .string("agentMessage"), "text": .string("one")
        ]), turnID: "turn-1", lifecycle: .completed)
        store.upsert(tabID: tabID, item: item([
            "id": .string("same"), "type": .string("agentMessage"), "text": .string("two")
        ]), turnID: "turn-2", lifecycle: .completed)

        let messages = try #require(store.transcript(forTab: tabID)).messages
        #expect(messages.map(\.id) == ["turn-1#same", "turn-2#same"])
        #expect(messages.map { $0.blocks } == [[.markdown("one")], [.markdown("two")]])
    }

    @Test func streamBeforeStartAndCompletionRemainsMonotonic() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.appendText(tabID: tabID, itemID: "item", turnID: "turn", type: "agentMessage", field: "text", delta: "partial")
        store.upsert(tabID: tabID, item: item([
            "id": .string("item"), "type": .string("agentMessage"), "text": .string("complete")
        ]), turnID: "turn", lifecycle: .completed)
        // A delayed started event and delta must not rewind a completed row.
        store.upsert(tabID: tabID, item: item([
            "id": .string("item"), "type": .string("agentMessage"), "text": .string("")
        ]), turnID: "turn", lifecycle: .started)
        store.appendText(tabID: tabID, itemID: "item", turnID: "turn", type: "agentMessage", field: "text", delta: " stale")

        let messages = try #require(store.transcript(forTab: tabID)).messages
        #expect(messages.map(\.id) == ["turn#item"])
        #expect(messages.first?.blocks == [.markdown("complete")])
    }

    @Test func onlyUnfinishedLiveItemsAreMarkedForReveal() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        store.upsert(tabID: tabID, item: item([
            "id": .string("live"), "type": .string("agentMessage"), "text": .string("Streaming")
        ]), lifecycle: .started)
        store.upsert(tabID: tabID, item: item([
            "id": .string("done"), "type": .string("agentMessage"), "text": .string("Finished")
        ]), lifecycle: .completed)
        store.mergeHistory(tabID: tabID, entries: [item([
            "turnId": .string("old"), "item": item([
                "id": .string("history"), "type": .string("agentMessage"), "text": .string("Earlier")
            ])
        ])], since: store.revision(forTab: tabID))

        let messages = try #require(store.transcript(forTab: tabID)?.messages)
        #expect(messages.first { $0.id == "live" }?.isLive == true)
        #expect(messages.first { $0.id == "done" }?.isLive == false)
        #expect(messages.first { $0.id == "old#history" }?.isLive == false)
    }

    @Test func historyPagesStayOrderedAroundInterleavedLiveRows() throws {
        let store = CodexItemStore()
        let tabID = UUID()
        let revision = store.revision(forTab: tabID)
        store.mergeHistory(tabID: tabID, entries: [
            item(["turnId": .string("old-1"), "item": item([
                "id": .string("same"), "type": .string("agentMessage"), "text": .string("first")
            ])])
        ], since: revision)
        store.appendText(tabID: tabID, itemID: "live", turnID: "new", type: "agentMessage", field: "text", delta: "live")
        store.mergeHistory(tabID: tabID, entries: [
            item(["turnId": .string("old-2"), "item": item([
                "id": .string("same"), "type": .string("agentMessage"), "text": .string("second")
            ])])
        ], since: revision)

        let messages = try #require(store.transcript(forTab: tabID)).messages
        #expect(messages.map(\.id) == ["old-1#same", "old-2#same", "new#live"])
    }

    @Test(arguments: [true, false])
    func missingSteerPrecedesTheLiveReply(fromHistory: Bool) throws {
        let store = CodexItemStore()
        let tab = UUID()
        func prompt(_ id: String) -> JSONValue {
            .object(["id": .string(id), "type": .string("userMessage"), "content": .array([
                .object(["type": .string("text"), "text": .string(id)])
            ])])
        }
        func reply(_ text: String) -> JSONValue {
            .object(["id": .string("answer"), "type": .string("agentMessage"), "text": .string(text)])
        }
        store.upsert(tabID: tab, item: prompt("prompt"), turnID: "old", lifecycle: .completed)
        store.upsert(tabID: tab, item: prompt("prompt"), turnID: "t", lifecycle: .completed)
        store.upsert(tabID: tab, item: .object([
            "id": .string("live"), "type": .string("reasoning"), "summary": .array([.string("Checking")])
        ]), turnID: "t", lifecycle: .started)
        store.upsert(tabID: tab, item: reply("Done"), turnID: "t", lifecycle: .completed)
        store.upsert(tabID: tab, item: prompt("prompt"), turnID: "next", lifecycle: .completed)

        let fallback: [JSONValue] = [
            prompt("prompt"), prompt("steer"), reply("Stale"),
            .object(["id": .string("child"), "type": .string("subAgentActivity")])
        ]
        if fromHistory {
            store.mergeHistory(tabID: tab, entries: fallback.map {
                .object(["turnId": .string("t"), "item": $0])
            }, since: 0, completedTurns: ["t"])
        } else {
            store.completeTurn(tabID: tab, turnID: "t", items: fallback)
        }

        let snapshot = try #require(store.snapshot(tabID: tab, threadID: "thread"))
        #expect(snapshot.entries.suffix(2).map(\.stableID) == ["t#child", "next#prompt"])
        let messages = try #require(store.transcript(forTab: tab)).messages
        #expect(messages.map(\.id) == ["old#prompt", "t#prompt", "t#live", "t#steer", "t#answer", "next#prompt"])
        #expect(messages.filter(\.closesTurn).map(\.id) == ["t#answer"])
        #expect(messages.first { $0.id == "t#answer" }?.blocks == [.markdown("Done")])
        #expect(ChatTurnCollapse.turnKey(containing: "t#answer", in: messages) == "t#steer")
    }

    @Test func aSteerFoldsCommentaryAndKeepsTheStreamingFinalAnswer() throws {
        let store = CodexItemStore()
        let tab = UUID()
        func prompt(_ id: String) -> JSONValue {
            item(["id": .string(id), "type": .string("userMessage"), "content": .array([
                .object(["type": .string("text"), "text": .string(id)])
            ])])
        }
        func reply(_ id: String, phase: String) -> JSONValue {
            item(["id": .string(id), "type": .string("agentMessage"), "phase": .string(phase), "text": .string(id)])
        }
        let history = [
            prompt("prompt"), reply("before", phase: "commentary"),
            prompt("steer"), reply("after", phase: "commentary"), reply("answer", phase: "final_answer")
        ]
        for item in history.dropLast() {
            store.upsert(tabID: tab, item: item, turnID: "t", lifecycle: .completed)
        }
        store.upsert(tabID: tab, item: try #require(history.last), turnID: "t", lifecycle: .started)
        let live = try #require(store.transcript(forTab: tab)).messages
        let running = ChatTurnCollapse.plan(for: live, status: .working, policy: .init())
        #expect(running.member("t#before")?.isHidden == true)
        #expect(running.member("t#after")?.isHidden == false)
        #expect(running.member("t#answer")?.isHidden == false)
        #expect(running.toggle(before: "t#before")?.turnKey == "t#prompt")
        #expect(running.newest.live?.turnKey == "t#steer")
        #expect(running.toggle(before: "t#after") == nil)

        store.completeTurn(tabID: tab, turnID: "t", items: history)
        let finished = try #require(store.transcript(forTab: tab)).messages
        #expect(finished.filter(\.closesTurn).map(\.id) == ["t#answer"])
        let restored = CodexItemStore()
        restored.mergeHistory(tabID: tab, entries: history.map {
            .object(["turnId": .string("t"), "item": $0])
        }, since: 0, completedTurns: ["t"])
        #expect(restored.transcript(forTab: tab)?.messages == finished)
        let plan = ChatTurnCollapse.plan(for: finished, status: .awaitingReply, policy: .init())
        #expect(plan.hiddenBlocks.keys.sorted() == ["t#after", "t#before"])
        #expect(plan.toggle(before: "t#after")?.activity == nil)
        #expect(plan.member("t#answer")?.turnKey == "t#steer")
    }

    private func item(_ fields: [String: JSONValue]) -> JSONValue { .object(fields) }
}
