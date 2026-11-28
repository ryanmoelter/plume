import Foundation
import SwiftData
import Testing
@testable import Plume

/// `close_session` closes only a session the caller started. It refuses one
/// in the middle of a turn unless `force` is set, which interrupts the turn
/// and closes the tab once the turn ends. The child's worktree stays.
@MainActor
struct ChildSessionCloseTests {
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

    private static let result = #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#

    private func makeFamily() throws -> (WorkTask, parent: TaskTab, child: TaskTab) {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        return (task, parent, child)
    }

    /// A child session mid-turn, whose control lines land in `lines`.
    private func workingSession(of child: TaskTab, in task: WorkTask, lines: Lines) throws -> HeadlessSession {
        let session = try #require(AgentSessionManager.shared.session(for: child.id, taskID: task.id) as? HeadlessSession)
        session.debugLineSink = { lines.all.append($0) }
        session.submit(text: "work")
        try #require(session.isWorking)
        return session
    }

    @Test func parsingNeedsASessionIDAndDefaultsForceToFalse() {
        #expect(CloseSessionRequest.parse([:]) == .failure(.invalid("session_id is required")))
        #expect(CloseSessionRequest.parse(["session_id": .string("  ")]) == .failure(.invalid("session_id is required")))
        #expect(CloseSessionRequest.parse(["session_id": .string(" abc ")]) == .success(.init(sessionID: "abc")))
        #expect(CloseSessionRequest.parse(["session_id": .string("abc"), "force": .bool(true)])
            == .success(.init(sessionID: "abc", force: true)))
    }

    @Test func anUnknownOrUnrelatedSessionIsRefused() async throws {
        let (task, parent, child) = try makeFamily()
        let unrelated = TaskStore.addTab(to: task, kind: .agent, in: context)
        try context.save()
        let coordinator = ChildSessionCoordinator()

        let unknown = UUID().uuidString
        #expect(await coordinator.closeSession(.init(sessionID: unknown), from: parent) == .failure(.unknownSession(unknown)))
        #expect(await coordinator.closeSession(.init(sessionID: "nonsense"), from: parent) == .failure(.unknownSession("nonsense")))
        let sideways = unrelated.id.uuidString
        #expect(await coordinator.closeSession(.init(sessionID: sideways), from: parent) == .failure(.notRelated(sideways)))
        #expect(await coordinator.closeSession(.init(sessionID: parent.id.uuidString), from: child)
            == .failure(.failed("This session cannot close sessions.")))
        #expect(unrelated.isLive)
        #expect(parent.isLive)
    }

    @Test func anIdleChildClosesAndKeepsItsWorktree() async throws {
        let (task, parent, child) = try makeFamily()
        child.workspace = TabWorkspace(kind: .worktree, directory: "/wt/fix", repoPath: "/repo", branchName: "fix")
        child.title = "Fix"
        TitleStore.shared.setTitle("Fix", forTab: child.id, source: .custom)

        let closed = await ChildSessionCoordinator().closeSession(.init(sessionID: child.id.uuidString), from: parent)

        #expect(closed == .success(ChildSessionFormats.closed(title: "Fix", worktree: "/wt/fix")))
        #expect(!task.liveTabs.contains { $0.id == child.id })
    }

    @Test func aWorkingChildIsRefusedWithoutForce() async throws {
        let (task, parent, child) = try makeFamily()
        let lines = Lines()
        let session = try workingSession(of: child, in: task, lines: lines)
        defer { TaskStore.closeTab(child, in: context) }

        let refused = await ChildSessionCoordinator().closeSession(.init(sessionID: child.id.uuidString), from: parent)

        guard case .failure(.failed(let text)) = refused else {
            Issue.record("expected a refusal, got \(refused)")
            return
        }
        #expect(text.contains("force: true"))
        #expect(child.isLive)
        #expect(session.isWorking)
        #expect(!lines.all.contains { $0.contains(#""subtype":"interrupt""#) })
    }

    @Test func forceInterruptsTheTurnThenCloses() async throws {
        let (task, parent, child) = try makeFamily()
        let lines = Lines()
        let session = try workingSession(of: child, in: task, lines: lines)

        let closing = Task { await ChildSessionCoordinator().closeSession(.init(sessionID: child.id.uuidString, force: true), from: parent) }
        for _ in 0..<1000 where !lines.all.contains(where: { $0.contains(#""subtype":"interrupt""#) }) {
            await Task.yield()
        }
        #expect(child.isLive)
        session.handle(try #require(StreamJSONDecoder.decode(line: Self.result)))

        guard case .success = await closing.value else {
            Issue.record("expected the close to succeed")
            return
        }
        #expect(!task.liveTabs.contains { $0.id == child.id })
    }

    @Test func aForcedCloseGivesUpWhenTheTurnNeverEnds() async throws {
        let (task, parent, child) = try makeFamily()
        let session = try workingSession(of: child, in: task, lines: Lines())
        defer { TaskStore.closeTab(child, in: context) }

        let result = await ChildSessionCoordinator().closeSession(
            .init(sessionID: child.id.uuidString, force: true), from: parent, timeout: .milliseconds(100)
        )

        guard case .failure(.failed(let text)) = result else {
            Issue.record("expected a timeout, got \(result)")
            return
        }
        #expect(text.contains("was interrupted"))
        #expect(child.isLive)
        #expect(session.isWorking)
    }
}
