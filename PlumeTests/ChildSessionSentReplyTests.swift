import Foundation
import SwiftData
import Testing
@testable import Plume

/// A child's turn reply is tagged as sent to its parent only once its
/// report is written to the parent's CLI: a wake, or the user's next message
/// carrying held notes. A held report that a newer one replaces never gets
/// there, and notes the parent's session hands back or cannot write lose
/// their tag.
@MainActor
struct ChildSessionSentReplyTests {
    private let context: ModelContext

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
    }

    private struct Family {
        let parent: HeadlessSession
        let child: HeadlessSession
        let parentTab: TaskTab
        let childTab: TaskTab
        let wakesParent: Bool
    }

    /// With `wakesParent`, the parent's session is the manager's, so a wake
    /// reaches it. Otherwise nothing can wake it, and notes wait for its
    /// user's next message.
    private func family(wakesParent: Bool = false) throws -> Family {
        let task = TaskStore.createTask(in: context, siblings: [])
        let parentTab = try #require(task.tabs.first)
        let childTab = TaskStore.addTab(to: task, kind: .agent, in: context)
        childTab.parentTabID = parentTab.id
        try context.save()
        let parent = wakesParent
            ? try #require(AgentSessionManager.shared.session(for: parentTab.id, taskID: task.id) as? HeadlessSession)
            : HeadlessSession(tabID: parentTab.id, taskID: task.id)
        parent.debugLineSink = { _ in }
        parent.queuedMessageDelivery = { .endOfTurn }
        let child = HeadlessSession(tabID: childTab.id, taskID: task.id)
        child.queuedMessageDelivery = { .endOfTurn }
        child.debugLineSink = { _ in }
        ChildSessionCoordinator.shared.attach(to: parent, task: task, tab: parentTab)
        ChildSessionCoordinator.shared.attach(to: child, task: task, tab: childTab)
        return Family(parent: parent, child: child, parentTab: parentTab, childTab: childTab, wakesParent: wakesParent)
    }

    private func forget(_ family: Family) {
        if family.wakesParent { _ = AgentSessionManager.shared.detachSession(for: family.parentTab.id) }
        [family.parentTab, family.childTab].forEach { ChildSessionCoordinator.shared.tabForgotten($0.id) }
    }

    /// One turn in the child that ends with a reply in message `replyID`.
    private func childTurn(_ family: Family, replyID: String, fromParent: Bool = true, interrupted: Bool = false) {
        if fromParent {
            family.child.submitFromHost(blocks: [.text("brief")], origin: .fromParent(text: "brief"))
        } else {
            family.child.submit(text: "typed")
        }
        family.child.handle(StreamJSONDecoder.decode(
            line: #"{"type":"assistant","message":{"id":"\#(replyID)","role":"assistant","content":[{"type":"text","text":"Reply"}]}}"#
        )!)
        if interrupted { family.child.interrupt() }
        family.child.handle(StreamJSONDecoder.decode(line: interrupted
            ? #"{"type":"result","subtype":"error_during_execution","is_error":true,"result":"Reply"}"#
            : #"{"type":"result","subtype":"success","is_error":false,"result":"Reply"}"#
        )!)
    }

    private func sent(_ family: Family) -> [String] {
        RepliesSentToParent(raw: family.childTab.repliesSentToParentRaw).ids
    }

    @Test func aReplyThatWakesTheParentIsTagged() throws {
        let family = try family(wakesParent: true)
        defer { forget(family) }

        childTurn(family, replyID: "msg_A")

        #expect(sent(family) == ["msg_A"])
    }

    @Test func aHeldReplyIsTaggedOnlyWhenTheUsersMessageCarriesIt() throws {
        let family = try family()
        defer { forget(family) }

        childTurn(family, replyID: "msg_A")
        #expect(sent(family).isEmpty)

        family.parent.submit(text: "next")

        #expect(sent(family) == ["msg_A"])
    }

    @Test func aHeldReplyANewerReportReplacesIsNeverTagged() throws {
        let family = try family()
        defer { forget(family) }

        childTurn(family, replyID: "msg_A")
        childTurn(family, replyID: "msg_B")
        family.parent.submit(text: "next")

        #expect(sent(family) == ["msg_B"])
    }

    @Test func aHeldReplyWhoseMessageTheCLICannotTakeWaitsForItsWrite() throws {
        let family = try family()
        defer { forget(family) }

        childTurn(family, replyID: "msg_A")
        family.parent.debugLineSink = nil
        family.parent.submit(text: "next")
        #expect(sent(family).isEmpty)

        family.parent.debugLineSink = { _ in }
        family.parent.submit(text: "again")

        #expect(sent(family) == ["msg_A"])
    }

    @Test func aReplyHandedBackLosesItsTagUntilItIsDeliveredAgain() throws {
        let family = try family()
        defer { forget(family) }
        var written: [HostMessage] = []
        let record = family.parent.onHostMessagesWritten
        family.parent.onHostMessagesWritten = { messages in
            written += messages
            record?(messages)
        }

        childTurn(family, replyID: "msg_A")
        family.parent.submit(text: "next")
        #expect(sent(family) == ["msg_A"])
        family.parent.onHostMessagesReturned?(written, .withdrawnByUser)
        #expect(sent(family).isEmpty)

        family.parent.handle(StreamJSONDecoder.decode(
            line: #"{"type":"result","subtype":"success","is_error":false,"result":"Done"}"#
        )!)
        family.parent.submit(text: "again")

        #expect(sent(family) == ["msg_A"])
    }

    @Test func anInterruptedReplyItsReportQuotesIsTagged() throws {
        let family = try family()
        defer { forget(family) }

        childTurn(family, replyID: "msg_A", interrupted: true)
        family.parent.submit(text: "next")

        #expect(sent(family) == ["msg_A"])
    }

    @Test func anInterruptedReplyFollowedByAToolCallTagsTheMessageWithItsText() throws {
        let family = try family()
        defer { forget(family) }

        family.child.submitFromHost(blocks: [.text("brief")], origin: .fromParent(text: "brief"))
        family.child.handle(StreamJSONDecoder.decode(
            line: #"{"type":"assistant","message":{"id":"msg_A","role":"assistant","content":[{"type":"text","text":"Reply"}]}}"#
        )!)
        family.child.handle(StreamJSONDecoder.decode(
            line: #"{"type":"assistant","message":{"id":"msg_B","role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}"#
        )!)
        family.child.interrupt()
        family.child.handle(StreamJSONDecoder.decode(
            line: #"{"type":"result","subtype":"error_during_execution","is_error":true,"result":"Reply"}"#
        )!)
        family.parent.submit(text: "next")

        #expect(sent(family) == ["msg_A"])
    }

    @Test func aTurnTheUserDroveIsNeverTagged() throws {
        let family = try family()
        defer { forget(family) }

        childTurn(family, replyID: "msg_A", fromParent: false)
        family.parent.submit(text: "next")

        #expect(sent(family).isEmpty)
    }
}
