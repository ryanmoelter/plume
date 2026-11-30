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
                let result: JSONValue
                switch method {
                case "thread/start": result = .object(["thread": .object(["id": .string(rootID)])])
                case "thread/items/list" where threadID == rootID: result = .object(["data": .array(history)])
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
            return .object(["thread": .object(thread)])
        }
        func reply(id: JSONValue, result: JSONValue) {
            let data = try! JSONEncoder().encode(JSONValue.object(["id": id, "result": result]))
            client.receive(String(decoding: data, as: UTF8.self))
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
}
