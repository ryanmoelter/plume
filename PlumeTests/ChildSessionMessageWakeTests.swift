import Foundation
import SwiftData
import Testing
@testable import Plume

/// A child's `send_message` wakes its idle parent while a sibling still
/// works, `messageDebounce` after the first message, so a burst becomes one
/// turn that ends in the "still working" footer. A turn report from the same
/// state waits for the sibling.
@MainActor
struct ChildSessionMessageWakeTests {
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

    @MainActor private final class Clock {
        struct Check {
            let date: Date
            let run: @MainActor () -> Void
            var isCancelled = false
        }

        var now = Date()
        var checks: [Check] = []

        var pendingDates: [Date] { checks.filter { !$0.isCancelled }.map(\.date) }

        func schedule(_ date: Date, _ run: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
            let index = checks.count
            checks.append(Check(date: date, run: run))
            return { [weak self] in self?.checks[index].isCancelled = true }
        }

        func advance(by seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
            for index in checks.indices where !checks[index].isCancelled && checks[index].date <= now {
                checks[index].isCancelled = true
                checks[index].run()
            }
        }
    }

    private struct Family {
        let parent: TaskTab
        let worker: TaskTab
        let sender: TaskTab
        let senderSession: HeadlessSession
        let lines: Lines
    }

    /// A parent with one child mid-turn and another that sends messages.
    private func family(_ coordinator: ChildSessionCoordinator) throws -> Family {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let worker = TaskStore.addChildTab(to: task, parent: parent, in: context)
        let sender = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let parentSession = try #require(AgentSessionManager.shared.session(for: parent.id, taskID: task.id) as? HeadlessSession)
        let lines = Lines()
        parentSession.debugLineSink = { lines.all.append($0) }
        coordinator.attach(to: parentSession, task: task, tab: parent)
        let workerSession = try #require(AgentSessionManager.shared.session(for: worker.id, taskID: task.id) as? HeadlessSession)
        workerSession.debugLineSink = { _ in }
        workerSession.submit(text: "busy")
        let senderSession = HeadlessSession(tabID: sender.id, taskID: task.id)
        coordinator.attach(to: senderSession, task: task, tab: sender)
        return Family(parent: parent, worker: worker, sender: sender, senderSession: senderSession, lines: lines)
    }

    private func forget(_ family: Family, _ coordinator: ChildSessionCoordinator) {
        _ = AgentSessionManager.shared.detachSession(for: family.parent.id)
        _ = AgentSessionManager.shared.detachSession(for: family.worker.id)
        coordinator.tabForgotten(family.parent.id)
    }

    private func sendToParent(_ message: String, from session: HeadlessSession) async throws -> String {
        let server = try #require(session.mcpServer)
        let reply = await server.handle(.object([
            "jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/call"),
            "params": .object(["name": .string("send_message"), "arguments": .object([
                "to": .string("parent"), "message": .string(message)
            ])])
        ]))
        return reply?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
    }

    @Test func aBurstOfMessagesWakesTheParentOnceWhileASiblingWorks() async throws {
        let clock = Clock()
        let coordinator = ChildSessionCoordinator(now: { clock.now }, scheduleCheck: clock.schedule)
        let family = try family(coordinator)
        defer { forget(family, coordinator) }

        let first = try await sendToParent("Ready to merge", from: family.senderSession)
        #expect(first.hasSuffix("it reads the message in a few seconds, with any other notes that arrive by then."))
        clock.advance(by: 1)
        _ = try await sendToParent("Branch is fix-login", from: family.senderSession)
        #expect(!family.lines.all.contains { $0.contains("Ready to merge") })
        #expect(clock.pendingDates == [clock.now.addingTimeInterval(1)])

        clock.advance(by: 1)

        let woke = family.lines.all.filter { $0.contains("Ready to merge") }
        #expect(woke.count == 1)
        #expect(woke.first?.contains("Branch is fix-login") == true)
        #expect(woke.first?.contains("Some of the sessions you started are still working") == true)
    }

    @Test func aTurnReportWaitsForTheWorkingSibling() throws {
        let clock = Clock()
        let coordinator = ChildSessionCoordinator(now: { clock.now }, scheduleCheck: clock.schedule)
        let family = try family(coordinator)
        defer { forget(family, coordinator) }

        coordinator.simulateTurnFinished(in: family.sender, text: "All green", wakes: true)
        clock.advance(by: 60)

        #expect(!family.lines.all.contains { $0.contains("All green") })
        #expect(clock.pendingDates.allSatisfy { $0 > clock.now.addingTimeInterval(60) })
    }
}
