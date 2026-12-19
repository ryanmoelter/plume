import Foundation
import SwiftData
import Testing
@testable import Plume

/// A parent's `send_message` with `send_now` reaches a working child after
/// its current tool call, as the user's Send Now does. Without it, or to an
/// idle child, delivery is unchanged. Only a parent's tool schema offers it.
@MainActor
struct ChildSessionSendNowTests {
    private let context: ModelContext

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
    }

    private final class Lines {
        var all: [String] = []
    }

    @Test func parsingDefaultsSendNowToFalse() {
        #expect(SendMessageRequest.parse(["message": .string("hi")]) == .failure(.invalid("to is required")))
        #expect(SendMessageRequest.parse(["to": .string("a")]) == .failure(.invalid("message is required")))
        #expect(SendMessageRequest.parse(["to": .string(" a "), "message": .string(" hi ")])
            == .success(.init(to: "a", message: "hi")))
        #expect(SendMessageRequest.parse(["to": .string("a"), "message": .string("hi"), "send_now": .bool(true)])
            == .success(.init(to: "a", message: "hi", sendNow: true)))
    }

    @Test func theDeliveryFollowsWhetherTheChildWorkedAndTookTheMessage() {
        #expect(SendMessageRequest.delivery(working: false, sendNow: true, sentNow: false) == .sent)
        #expect(SendMessageRequest.delivery(working: true, sendNow: false, sentNow: false) == .queued)
        #expect(SendMessageRequest.delivery(working: true, sendNow: true, sentNow: true) == .sentNow)
        #expect(SendMessageRequest.delivery(working: true, sendNow: true, sentNow: false) == .queuedNotSentNow)
        #expect(ChildSessionFormats.delivered(to: "Fix", .sentNow) == "Sent now to \"Fix\"; it reads the message after its current tool call.")
    }

    @Test func onlySessionsThatCanStartChildrenOfferSendNow() {
        let parent = ChildSessionFormats.inputSchema(of: .sendMessage, role: .parent)
        let child = ChildSessionFormats.inputSchema(of: .sendMessage, role: .child(parentID: "p", canStartTabs: false))
        let subagent = ChildSessionFormats.inputSchema(of: .sendMessage, role: .subagent(parentID: "p"))
        #expect(parent["properties"]?["send_now"]?["type"] == .string("boolean"))
        #expect(child["properties"]?["send_now"]?["type"] == .string("boolean"))
        #expect(subagent["properties"]?["send_now"] == nil)
    }

    private func send(_ arguments: [String: JSONValue], from parentSession: HeadlessSession) async throws -> String {
        let server = try #require(parentSession.mcpServer)
        let reply = await server.handle(.object([
            "jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/call"),
            "params": .object(["name": .string("send_message"), "arguments": .object(arguments)])
        ]))
        return reply?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
    }

    @Test(arguments: [false, true])
    func aWorkingChildTakesTheMessageNowOnlyWhenAsked(sendNow: Bool) async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let parentSession = HeadlessSession(tabID: parent.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: parentSession, task: task, tab: parent)
        let childSession = try #require(AgentSessionManager.shared.session(for: child.id, taskID: task.id) as? HeadlessSession)
        defer {
            TaskStore.closeTab(child, in: context)
            ChildSessionCoordinator.shared.tabForgotten(parent.id)
        }
        childSession.queuedMessageDelivery = { .endOfTurn }
        let lines = Lines()
        childSession.debugLineSink = { lines.all.append($0) }
        childSession.submit(text: "work")

        let text = try await send(
            ["to": .string(child.id.uuidString), "message": .string("Also check the docs"), "send_now": .bool(sendNow)],
            from: parentSession
        )

        let sentIntoTurn = lines.all.contains { $0.contains(#""priority":"next""#) && $0.contains("Also check the docs") }
        #expect(sentIntoTurn == sendNow)
        #expect(text.hasPrefix(sendNow ? "Sent now to" : "Queued for"))
        #expect(childSession.queue.isEmpty == sendNow)
    }
}
