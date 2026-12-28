import Foundation
import Testing
@testable import Plume

@MainActor
struct CodexForeignThreadTests {
    @MainActor private final class Harness {
        var client: CodexAppServerClient!
        var lines: [JSONValue] = []
        var parents: [String: String] = [:]
        var delayedReads = false
        var pendingReads: [JSONValue] = []
        var statuses: [String: String] = [:]
        var readErrors: [String: String] = [:]
        var childHistories: [String: [JSONValue]] = [:]
        init(rootID: String = "root", history: [JSONValue] = []) {
            client = CodexAppServerClient { [weak self] line in
                guard let self, let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { return true }
                lines.append(message)
                guard let id = message["id"], let method = message["method"]?.stringValue else { return true }
                if delayedReads && method == "thread/read" {
                    pendingReads.append(message)
                    return true
                }
                let threadID = message["params"]?["threadId"]?.stringValue ?? rootID
                if method == "thread/read", let error = readErrors[threadID] {
                    receive(["id": id, "error": .object(["code": .number(-32600), "message": .string(error)])])
                    return true
                }
                let result: JSONValue
                switch method {
                case "thread/start": result = .object(["thread": .object(["id": .string(rootID)])])
                case "thread/items/list" where threadID == rootID: result = .object(["data": .array(history)])
                case "thread/items/list": result = .object(["data": .array(childHistories[threadID] ?? [])])
                case "thread/read": result = metadata(threadID)
                default: result = .object(["data": .array([])])
                }
                reply(id: id, result: result)
                return true
            }
        }
        func metadata(_ id: String) -> JSONValue {
            var thread: [String: JSONValue] = ["id": .string(id)]
            if let parent = parents[id] {
                thread["source"] = .object(["subAgent": .object(["thread_spawn": .object(["parent_thread_id": .string(parent)])])])
            }
            if let status = statuses[id] { thread["status"] = .object(["type": .string(status)]) }
            return .object(["thread": .object(thread)])
        }
        func receive(_ message: [String: JSONValue]) {
            let data = try! JSONEncoder().encode(JSONValue.object(message))
            client.receive(String(decoding: data, as: UTF8.self))
        }
        func reply(id: JSONValue, result: JSONValue) {
            receive(["id": id, "result": result])
        }
        func notification(_ method: String, threadID: String, fields: [String: JSONValue] = [:]) {
            var params = fields
            params["threadId"] = .string(threadID)
            let data = try! JSONEncoder().encode(JSONValue.object(["method": .string(method), "params": .object(params)]))
            client.receive(String(decoding: data, as: UTF8.self))
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("Expected protocol event did not arrive")
    }

    @Test func unrelatedBroadcastsAndApprovalsDoNotBecomeChildren() async throws {
        let h = Harness()
        let session = CodexSession(tabID: UUID(), taskID: UUID(), client: h.client)
        defer { session.stop(); CodexSubagentStore.shared.forget(tabID: session.tabID) }
        session.start(workingDirectory: nil, resumeThreadID: nil, model: nil, environment: [:])
        try await waitUntil { session.sessionID == "root" }
        h.notification("turn/started", threadID: "unrelated")
        h.client.receive(#"{"id":"foreign-approval","method":"item/commandExecution/requestApproval","params":{"threadId":"unrelated","command":"pwd"}}"#)
        try await waitUntil { h.lines.contains { $0["method"] == .string("thread/read") } }
        for _ in 0..<20 { await Task.yield() }
        #expect(CodexSubagentStore.shared.subagents(forTab: session.tabID).isEmpty)
        #expect(session.pendingPermissions.isEmpty)
        #expect(!h.lines.contains { $0["id"] == .string("foreign-approval") })
        #expect(!h.lines.contains { $0["method"] == .string("thread/backgroundTerminals/list") && $0["params"]?["threadId"] == .string("unrelated") })
    }

    @Test func earlyGrandchildTrafficIsReplayedAfterAncestryVerification() async throws {
        let h = Harness()
        h.parents = ["child": "root", "grandchild": "child"]
        let session = CodexSession(tabID: UUID(), taskID: UUID(), client: h.client)
        defer { session.stop(); CodexSubagentStore.shared.forget(tabID: session.tabID) }
        session.start(workingDirectory: nil, resumeThreadID: nil, model: nil, environment: [:])
        try await waitUntil { session.sessionID == "root" }
        h.notification("turn/started", threadID: "grandchild")
        h.client.receive(#"{"id":"child-approval","method":"item/commandExecution/requestApproval","params":{"threadId":"grandchild","command":"pwd"}}"#)
        try await waitUntil { !session.pendingPermissions.isEmpty }
        #expect(session.pendingPermissions.first?.agentID == "grandchild")
        #expect(CodexSubagentStore.shared.subagents(forTab: session.tabID).contains { $0.id == "grandchild" })
    }

    @Test func childReferencesToRootDoNotKeepEitherChatWorking() async throws {
        let legacyItem: JSONValue = .object([
            "id": .string("legacy"), "type": .string("collabAgentToolCall"), "tool": .string("sendInput"),
            "receiverThreadIds": .array([.string("second-root"), .string("second-root/nested")]),
            "agentsStates": .object([
                "second-root": .object(["status": .string("running")]),
                "second-root/nested": .object(["status": .string("completed")])
            ])
        ])
        let first = Harness()
        let second = Harness(rootID: "second-root", history: [
            .object(["turnId": .string("old-turn"), "item": legacyItem])
        ])
        let root = CodexSession(tabID: UUID(), taskID: UUID(), client: first.client)
        let other = CodexSession(tabID: UUID(), taskID: UUID(), client: second.client)
        let store = CodexSubagentStore.shared
        let engine = StatusEngine.shared
        defer {
            for session in [root, other] {
                session.stop()
                store.forget(tabID: session.tabID)
                session.itemStore.forget(tabID: session.tabID)
                engine.forget(tabID: session.tabID, taskID: session.taskID)
            }
        }
        for session in [root, other] {
            session.start(workingDirectory: nil, resumeThreadID: nil, model: nil, environment: [:])
        }
        try await waitUntil {
            root.sessionID == "root" && store.subagents(forTab: other.tabID).contains { $0.id == "second-root/nested" }
        }

        first.notification("item/completed", threadID: "root", fields: ["item": .object([
            "id": .string("spawn"), "type": .string("subAgentActivity"),
            "agentThreadId": .string("child"), "kind": .string("started")
        ])])
        first.notification("item/completed", threadID: "child", fields: [
            "turnId": .string("child-turn"), "item": .object([
                "id": .string("report"), "type": .string("agentMessage"), "text": .string("Child report")
            ])
        ])
        first.notification("item/completed", threadID: "child", fields: ["item": .object([
            "id": .string("handback"), "type": .string("subAgentActivity"),
            "agentThreadId": .string("root"), "kind": .string("interacted")
        ])])
        second.notification("item/completed", threadID: "second-root/nested", fields: ["item": .object([
            "id": .string("send"), "type": .string("collabAgentToolCall"), "tool": .string("sendInput"),
            "receiverThreadIds": .array([.string("grandchild")]),
            "agentsStates": .object([
                "second-root": .object(["status": .string("running")]),
                "grandchild": .object(["status": .string("completed")])
            ])
        ])])
        for (wire, threadID) in [(first, "child"), (second, "second-root/nested"), (first, "root"), (second, "second-root")] {
            wire.notification("turn/completed", threadID: threadID, fields: [
                "turn": .object(["status": .string("completed")])
            ])
        }

        #expect(store.subagents(forTab: root.tabID).map(\.id) == ["child"])
        #expect(store.subagents(forTab: root.tabID).first?.transcript.messages.first?.blocks == [.markdown("Child report")])
        #expect(root.itemStore.transcript(forTab: root.tabID)?.messages.isEmpty != false)
        let otherChildren = store.subagents(forTab: other.tabID)
        #expect(Set(otherChildren.map(\.id)) == ["second-root/nested", "grandchild"])
        #expect(otherChildren.first { $0.id == "second-root/nested" }?.transcript.messages.map(\.id) == ["send"])
        let active = engine.activeTabs.filter { $0.tabID == root.tabID || $0.tabID == other.tabID }
        let reasons = KeepAwakeCoordinator.deriveReasons(activeTabs: active, remoteControlledTabs: [])
        #expect(reasons.isEmpty)
        #expect(engine.status(forTab: root.tabID) == .awaitingReply)
        #expect(engine.status(forTab: other.tabID) == .awaitingReply)

        try await waitUntil {
            second.lines.contains { $0["method"] == .string("thread/items/list") && $0["params"]?["threadId"] == .string("grandchild") }
        }
        for (wire, rootID) in [(first, "root"), (second, "second-root")] {
            #expect(!wire.lines.contains {
                $0["method"] == .string("thread/read") && $0["params"]?["threadId"] == .string(rootID)
            })
        }
    }

    @Test func stoppingDuringAncestryReadDoesNotResurrectChildActivity() async throws {
        let h = Harness()
        h.parents = ["child": "root"]
        let session = CodexSession(tabID: UUID(), taskID: UUID(), client: h.client)
        defer { CodexSubagentStore.shared.forget(tabID: session.tabID) }
        session.start(workingDirectory: nil, resumeThreadID: nil, model: nil, environment: [:])
        try await waitUntil { session.sessionID == "root" }
        h.delayedReads = true
        h.notification("turn/started", threadID: "child")
        try await waitUntil { !h.pendingReads.isEmpty }
        session.stop()
        if let id = h.pendingReads.first?["id"] { h.reply(id: id, result: h.metadata("child")) }
        for _ in 0..<20 { await Task.yield() }
        #expect(CodexSubagentStore.shared.subagents(forTab: session.tabID).isEmpty)
    }

    /// Unbounded, so a loaded run only makes it slower. `.hangGuard` ends it.
    private func waitForEvent(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(2)) }
    }

    /// A session whose root is at rest and whose child's `turn/completed`
    /// never arrives, with the child's history already loaded.
    private func sessionWithAWorkingChild(_ h: Harness, scheduler: ManualTimeoutScheduler) async throws -> CodexSession {
        h.parents = ["child": "root"]
        h.statuses = ["child": "active"]
        h.childHistories = ["child": [.object(["turnId": .string("old"), "item": .object([
            "id": .string("loaded"), "type": .string("agentMessage"), "text": .string("Loaded")
        ])])]]
        let session = CodexSession(tabID: UUID(), taskID: UUID(), client: h.client)
        session.childStatusScheduler = scheduler
        session.start(workingDirectory: nil, resumeThreadID: nil, model: nil, environment: [:])
        try await waitForEvent { session.sessionID == "root" }
        h.notification("item/completed", threadID: "root", fields: ["item": .object([
            "id": .string("spawn"), "type": .string("subAgentActivity"),
            "agentThreadId": .string("child"), "kind": .string("started")
        ])])
        h.notification("turn/started", threadID: "child")
        h.notification("turn/completed", threadID: "root", fields: ["turn": .object(["status": .string("completed")])])
        try await waitForEvent {
            CodexSubagentStore.shared.subagents(forTab: session.tabID).first?.transcript.messages.isEmpty == false
        }
        #expect(StatusEngine.shared.status(forTab: session.tabID) == .waitingOnSubagents)
        return session
    }

    private func close(_ session: CodexSession) {
        session.stop()
        CodexSubagentStore.shared.forget(tabID: session.tabID)
        session.itemStore.forget(tabID: session.tabID)
        StatusEngine.shared.forget(tabID: session.tabID, taskID: session.taskID)
    }

    @Test(.hangGuard) func lostChildCompletionClearsFromTheThreadsOwnStatus() async throws {
        let h = Harness()
        let scheduler = ManualTimeoutScheduler()
        let session = try await sessionWithAWorkingChild(h, scheduler: scheduler)
        defer { close(session) }

        try await scheduler.advanceOnceScheduled(by: CodexSession.childStatusCheckInterval)
        await scheduler.waitUntilScheduled()
        #expect(StatusEngine.shared.status(forTab: session.tabID) == .waitingOnSubagents)

        h.statuses["child"] = "idle"
        scheduler.advance(by: CodexSession.childStatusCheckInterval)
        try await waitForEvent { StatusEngine.shared.status(forTab: session.tabID) == .awaitingReply }
        #expect(CodexSubagentStore.shared.subagents(forTab: session.tabID).map(\.status) == [.done])
        #expect(scheduler.pendingCount == 0)
    }

    @Test(.hangGuard) func childTheServerUnloadedStopsCountingAsWork() async throws {
        let h = Harness()
        let scheduler = ManualTimeoutScheduler()
        let session = try await sessionWithAWorkingChild(h, scheduler: scheduler)
        defer { close(session) }

        h.readErrors["child"] = "internal error"
        try await scheduler.advanceOnceScheduled(by: CodexSession.childStatusCheckInterval)
        await scheduler.waitUntilScheduled()
        #expect(StatusEngine.shared.status(forTab: session.tabID) == .waitingOnSubagents)

        h.readErrors["child"] = "thread not loaded: child"
        scheduler.advance(by: CodexSession.childStatusCheckInterval)
        try await waitForEvent { StatusEngine.shared.status(forTab: session.tabID) == .awaitingReply }
    }

    @Test(.hangGuard) func turnStartedDuringAStatusReadWins() async throws {
        let h = Harness()
        let scheduler = ManualTimeoutScheduler()
        let session = try await sessionWithAWorkingChild(h, scheduler: scheduler)
        defer { close(session) }

        h.delayedReads = true
        try await scheduler.advanceOnceScheduled(by: CodexSession.childStatusCheckInterval)
        try await waitForEvent { !h.pendingReads.isEmpty }
        h.statuses["child"] = "idle"
        let stale = h.metadata("child")
        h.notification("turn/started", threadID: "child")
        h.reply(id: try #require(h.pendingReads.first?["id"]), result: stale)
        await scheduler.waitUntilScheduled()
        #expect(StatusEngine.shared.status(forTab: session.tabID) == .waitingOnSubagents)
    }

    /// A follow-up whose `turn/started` was lost, or a message to a child
    /// that kept running across a reconnect.
    @Test(.hangGuard) func messageToAChildTheServerReportsActiveCountsAsWork() async throws {
        let h = Harness()
        let scheduler = ManualTimeoutScheduler()
        let session = try await sessionWithAWorkingChild(h, scheduler: scheduler)
        defer { close(session) }
        h.notification("turn/completed", threadID: "child", fields: ["turn": .object(["status": .string("completed")])])
        #expect(StatusEngine.shared.status(forTab: session.tabID) == .awaitingReply)

        h.notification("item/completed", threadID: "root", fields: ["item": .object([
            "id": .string("follow-up"), "type": .string("subAgentActivity"),
            "agentThreadId": .string("child"), "kind": .string("interacted")
        ])])
        try await waitForEvent { StatusEngine.shared.status(forTab: session.tabID) == .waitingOnSubagents }
    }

    @Test(.hangGuard) func outputDuringAStatusReadKeepsTheReadsAnswer() async throws {
        let h = Harness()
        let scheduler = ManualTimeoutScheduler()
        let session = try await sessionWithAWorkingChild(h, scheduler: scheduler)
        defer { close(session) }
        h.notification("turn/completed", threadID: "child", fields: ["turn": .object(["status": .string("completed")])])

        h.delayedReads = true
        h.notification("item/completed", threadID: "root", fields: ["item": .object([
            "id": .string("follow-up"), "type": .string("subAgentActivity"),
            "agentThreadId": .string("child"), "kind": .string("interacted")
        ])])
        try await waitForEvent { !h.pendingReads.isEmpty }
        h.notification("item/agentMessage/delta", threadID: "child", fields: [
            "itemId": .string("reply"), "turnId": .string("follow-up-turn"), "delta": .string("Working")
        ])
        h.reply(id: try #require(h.pendingReads.first?["id"]), result: h.metadata("child"))
        try await waitForEvent { StatusEngine.shared.status(forTab: session.tabID) == .waitingOnSubagents }
    }

    @Test(.hangGuard) func messageToAFinishedChildDoesNotReviveTheChat() async throws {
        let h = Harness()
        let scheduler = ManualTimeoutScheduler()
        let session = try await sessionWithAWorkingChild(h, scheduler: scheduler)
        defer { close(session) }

        h.statuses["child"] = "idle"
        h.notification("turn/completed", threadID: "child", fields: ["turn": .object(["status": .string("completed")])])
        h.delayedReads = true
        for (method, kind) in [("item/started", "completed"), ("item/completed", "completed"),
                               ("item/started", "interacted"), ("item/completed", "interacted")] {
            h.notification(method, threadID: "root", fields: ["item": .object([
                "id": .string(kind), "type": .string("subAgentActivity"),
                "agentThreadId": .string("child"), "kind": .string(kind)
            ])])
        }
        #expect(StatusEngine.shared.status(forTab: session.tabID) == .awaitingReply)
        try await waitForEvent { h.pendingReads.count == 2 }
        for read in h.pendingReads { h.reply(id: try #require(read["id"]), result: h.metadata("child")) }
        for _ in 0..<20 { await Task.yield() }
        #expect(StatusEngine.shared.status(forTab: session.tabID) == .awaitingReply)
    }
}
