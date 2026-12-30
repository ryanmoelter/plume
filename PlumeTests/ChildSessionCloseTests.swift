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
            == .failure(.notRelated(parent.id.uuidString)))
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

    @Test func aChildCanCloseItsOwnChildButTheRootCannot() async throws {
        let (task, parent, child) = try makeFamily()
        let grandchild = TaskStore.addChildTab(to: task, parent: child, in: context)
        try context.save()
        let request = CloseSessionRequest(sessionID: grandchild.id.uuidString)
        let coordinator = ChildSessionCoordinator.shared
        #expect(await coordinator.closeSession(request, from: parent) == .failure(.notRelated(request.sessionID)))
        _ = try await coordinator.closeSession(request, from: child).get()
        #expect(!grandchild.isLive)
        #expect(child.isLive)
    }

    @Test func aSubagentMovesWithItsParentAndIsForgottenWhenTheTaskIsArchived() throws {
        let (task, parent, _) = try makeFamily()
        let store = PlumeSubagentStore.shared
        let subagent = store.add(to: parent, provider: .codex)
        defer { store.forget(subagent) }
        let session = AgentSessionManager.shared.session(for: subagent.id, taskID: task.id, provider: .codex)
        StatusEngine.shared.register(tabID: subagent.id, taskID: task.id, status: .working)
        let elsewhere = TaskStore.createTask(in: context, siblings: [task])
        try #require(TaskStore.moveTab(parent, to: elsewhere))
        #expect(session.taskID == elsewhere.id)
        #expect(StatusEngine.shared.taskID(forTab: subagent.id) == elsewhere.id)
        TaskStore.archive(elsewhere)
        #expect(store.children(of: parent.id).isEmpty)
        #expect(!subagent.isSessionOpen)
        #expect(AgentSessionManager.shared.existingSession(for: subagent.id) == nil)
        #expect(StatusEngine.shared.taskID(forTab: subagent.id) == nil)
    }

    @Test(.hangGuard) func forgettingATablessAntigravitySubagentDeletesItsCachedHistoryFile() async throws {
        let (_, parent, _) = try makeFamily()
        let store = PlumeSubagentStore.shared
        let subagent = store.add(to: parent, provider: .antigravity)
        let cacheFile = AppPaths.applicationSupport
            .appending(path: "antigravity-history")
            .appending(path: "\(subagent.id.uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheFile) }

        AntigravityItemStore.shared.bind(tabID: subagent.id, sessionID: "child-sess")
        AntigravityItemStore.shared.recordUserMessage(tabID: subagent.id, blocks: [.text("Subagent prompt")])
        await AntigravityItemStore.shared.flush(tabID: subagent.id)
        #expect(FileManager.default.fileExists(atPath: cacheFile.path))

        store.forget(subagent)
        await AntigravityItemStore.shared.flush(tabID: subagent.id)

        #expect(!FileManager.default.fileExists(atPath: cacheFile.path))
    }

    @Test func aSubagentRepliesToItsImmediateParentAndTakesFollowUpsWithoutATab() async throws {
        let (task, root, parent) = try makeFamily()
        let coordinator = ChildSessionCoordinator.shared
        let store = PlumeSubagentStore.shared
        let subagent = store.add(to: parent, provider: .claudeCode)
        defer { TaskStore.closeTab(parent, in: context) }
        try context.save()
        #expect(task.tabs.count == 2)
        #expect(subagent.task == nil)
        #expect(subagent.modelContext == nil)
        #expect(TaskStore.openChildren(of: parent).isEmpty)
        #expect(ChildSessionCoordinator.launchDirectories(for: parent) == [AppPaths.sideSessionNotesDirectory(parentTabID: parent.id).path])
        let child = try #require(AgentSessionManager.shared.session(for: subagent.id, taskID: task.id) as? HeadlessSession)
        coordinator.attach(to: child, task: task, tab: subagent)
        let lines = Lines()
        child.debugLineSink = { lines.all.append($0) }
        let parentSession = try workingSession(of: parent, in: task, lines: lines)
        coordinator.attach(to: parentSession, task: task, tab: parent)
        let request = SendMessageRequest(to: subagent.id.uuidString, message: "inspect again")
        #expect(await coordinator.simulateMessage(request, from: root) == .failure(.notRelated(request.to)))
        _ = try await coordinator.simulateMessage(request, from: parent).get()
        #expect(lines.all.last?.contains(request.message) == true)
        child.handle(try #require(StreamJSONDecoder.decode(line: Self.result)))
        #expect(!lines.all.contains { $0.contains("DONE") })
        parentSession.handle(try #require(StreamJSONDecoder.decode(line: Self.result)))
        #expect(lines.all.contains { $0.contains("DONE") })
        #expect(coordinator.simulateUserMessage(in: root) == nil)
        _ = try await coordinator.simulateMessage(request, from: parent).get()
        #expect(child.isWorking)
        child.handle(try #require(StreamJSONDecoder.decode(line: Self.result)))
        _ = try await coordinator.closeSession(.init(sessionID: request.to), from: parent).get()
        #expect(store.child(id: subagent.id) == nil)
        #expect(AgentSessionManager.shared.existingSession(for: subagent.id) == nil)
        #expect(ChildSessionCoordinator.launchDirectories(for: parent).isEmpty)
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
