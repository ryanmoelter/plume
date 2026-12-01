import Foundation
import SwiftData
import Testing
@testable import Plume

/// A child's turn reply is tagged as sent to its parent only once its
/// report reaches the parent's session: a wake, or the user's next message
/// carrying held notes. A held report that a newer one replaces never gets
/// there, and notes the parent's session hands back lose their tag.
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
    private func childTurn(_ family: Family, replyID: String, fromParent: Bool = true) {
        if fromParent {
            family.child.submitFromHost(blocks: [.text("brief")], origin: .fromParent(text: "brief"))
        } else {
            family.child.submit(text: "typed")
        }
        family.child.handle(StreamJSONDecoder.decode(
            line: #"{"type":"assistant","message":{"id":"\#(replyID)","role":"assistant","content":[{"type":"text","text":"Reply"}]}}"#
        )!)
        family.child.handle(StreamJSONDecoder.decode(
            line: #"{"type":"result","subtype":"success","is_error":false,"result":"Reply"}"#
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

        _ = family.parent.userMessagePreamble?()

        #expect(sent(family) == ["msg_A"])
    }

    @Test func aHeldReplyANewerReportReplacesIsNeverTagged() throws {
        let family = try family()
        defer { forget(family) }

        childTurn(family, replyID: "msg_A")
        childTurn(family, replyID: "msg_B")
        _ = family.parent.userMessagePreamble?()

        #expect(sent(family) == ["msg_B"])
    }

    @Test func aReplyHandedBackLosesItsTagUntilItIsDeliveredAgain() throws {
        let family = try family()
        defer { forget(family) }

        childTurn(family, replyID: "msg_A")
        let preamble = try #require(family.parent.userMessagePreamble?())
        family.parent.onHostMessagesReturned?([preamble])
        #expect(sent(family).isEmpty)

        _ = family.parent.userMessagePreamble?()

        #expect(sent(family) == ["msg_A"])
    }

    @Test func aTurnTheUserDroveIsNeverTagged() throws {
        let family = try family()
        defer { forget(family) }

        childTurn(family, replyID: "msg_A", fromParent: false)
        _ = family.parent.userMessagePreamble?()

        #expect(sent(family).isEmpty)
    }
}
