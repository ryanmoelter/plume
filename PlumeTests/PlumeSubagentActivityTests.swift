import Foundation
import Testing
@testable import Plume

@MainActor
struct PlumeSubagentActivityTests {
    private let engine = StatusEngine.shared
    private let store = PlumeSubagentStore.shared
    private let taskID = UUID()
    private let parent = TaskTab(kind: .agent, orderIndex: 0)

    @Test func aCodexLaunchAndForcedCloseUpdateTheClaudeParentWithoutStatusEvents() {
        parent.provider = .claudeCode
        engine.register(tabID: parent.id, taskID: taskID, status: .awaitingReply)
        defer { TaskStore.forgetTab(parent) }
        let child = store.add(to: parent, provider: .codex)
        engine.register(tabID: child.id, taskID: taskID, status: .working)
        store.didLaunch(child)
        #expect(engine.agentStatus(forTab: parent.id) == .waitingOnSubagents)
        for pending in [TaskStatus.permissionNeeded, .questionAsked, .planApproval, .working] {
            engine.setStatus(pending, taskID: taskID, tabID: child.id)
            #expect(engine.agentStatus(forTab: parent.id) == .waitingOnSubagents)
        }

        TranscriptStore.shared.stopWatching(tabID: parent.id)
        #expect(engine.agentStatus(forTab: parent.id) == .waitingOnSubagents)
        store.forget(child)
        #expect(engine.agentStatus(forTab: parent.id) == .awaitingReply)
    }

    @Test func aCodexParentWaitsForBothNativeAndPlumeSubagents() {
        parent.provider = .codex
        engine.register(tabID: parent.id, taskID: taskID, status: .awaitingReply)
        defer { TaskStore.forgetTab(parent) }
        let child = store.add(to: parent, provider: .claudeCode)
        func nativeActivity(_ kind: String) {
            _ = CodexSubagentStore.shared.receiveParentItem(
                tabID: parent.id, taskID: taskID, parentThreadID: "parent",
                item: .object([
                    "type": .string("subAgentActivity"), "agentThreadId": .string("native"), "kind": .string(kind)
                ])
            )
        }

        engine.setStatus(.working, taskID: taskID, tabID: child.id)
        #expect(engine.agentStatus(forTab: parent.id) == .waitingOnSubagents)
        nativeActivity("started")
        nativeActivity("completed")
        #expect(engine.agentStatus(forTab: parent.id) == .waitingOnSubagents)
        engine.setStatus(.awaitingReply, taskID: taskID, tabID: child.id)
        #expect(engine.agentStatus(forTab: parent.id) == .awaitingReply)

        nativeActivity("started")
        engine.setStatus(.working, taskID: taskID, tabID: child.id)
        store.forget(child)
        #expect(engine.agentStatus(forTab: parent.id) == .waitingOnSubagents)
        nativeActivity("completed")
        #expect(engine.agentStatus(forTab: parent.id) == .awaitingReply)
    }
}
