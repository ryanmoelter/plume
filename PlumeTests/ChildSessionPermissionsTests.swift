import Foundation
import SwiftData
import Testing
@testable import Plume

/// A child gets the mode it asks for, or its parent's when it asks for none.
/// Bypass needs the setting; without it the child gets auto. A parent in plan
/// mode starts nothing. A subagent can only message its parent.
@MainActor
struct ChildSessionPermissionsTests {
    private let context: ModelContext

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
    }

    private func mode(_ requested: PermissionMode?, parent: PermissionMode, bypass: Bool = true) -> PermissionMode {
        ChildSessionPermissions.mode(requested: requested, parent: parent, showsBypassPermissions: bypass)
    }

    @Test func aChildGetsTheModeItAsksForOrItsParents() {
        #expect(mode(.auto, parent: .acceptEdits) == .auto)
        #expect(mode(.plan, parent: .auto) == .plan)
        #expect(mode(.bypassPermissions, parent: .auto) == .bypassPermissions)
        #expect(mode(nil, parent: .acceptEdits) == .acceptEdits)
        #expect(mode(nil, parent: .bypassPermissions) == .bypassPermissions)
    }

    @Test func bypassNeedsTheSetting() {
        #expect(mode(.bypassPermissions, parent: .bypassPermissions, bypass: false) == .auto)
        #expect(mode(nil, parent: .bypassPermissions, bypass: false) == .auto)
    }

    @Test func aParentInPlanModeStartsNothing() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let parent = try #require(task.tabs.first)
        parent.permissionMode = .plan
        let request = try StartSessionRequest.parse([
            "title": .string("Fix"), "prompt": .string("Go"), "initiation": .string("user_asked"),
            "use_worktree": .bool(false)
        ]).get()

        let result = await ChildSessionCoordinator.shared.startSession(request, from: parent)

        guard case .failure(let error) = result else {
            Issue.record("expected a refusal")
            return
        }
        #expect(error.message.contains("Exit plan mode first"))
        #expect(task.tabs.count == 1)
    }

    @Test func aChildWhoseParentClosedCanStillStartItsOwnSessions() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let orphan = try #require(task.tabs.first)
        orphan.parentTabIDRaw = UUID().uuidString
        let session = HeadlessSession(tabID: orphan.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: session, task: task, tab: orphan)
        let server = try #require(session.mcpServer)

        let list = await server.handle(.object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/list")]))
        let names = list?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        #expect(names == PlumeMCPTool.allCases.map(\.rawValue))

        let reply = await server.handle(.object([
            "jsonrpc": .string("2.0"), "id": .number(2), "method": .string("tools/call"),
            "params": .object(["name": .string("send_message"), "arguments": .object([
                "to": .string("parent"), "message": .string("hi")
            ])])
        ]))
        #expect(reply?["result"]?["isError"]?.boolValue == true)
        let text = reply?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.contains("is closed"))
    }

    @Test func theDeepestTabCanStartOnlySubagentsAndSubagentsCannotDelegate() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        var parent = try #require(task.tabs.first)
        let coordinator = ChildSessionCoordinator.shared
        var request = StartSessionRequest(title: "Inspect", prompt: "Check login", initiation: .userAsked)
        for depth in 1...3 {
            _ = try coordinator.propose(request, from: parent).get()
            parent = TaskStore.addChildTab(to: task, parent: parent, in: context)
            #expect(parent.effectiveChildSessionDepth == depth)
        }
        parent.permissionMode = .manual
        let refusal = try #require(coordinator.raiseOffer(request, from: parent, toolUseID: UUID().uuidString))
        #expect(refusal.message.contains("depth limit"))
        #expect(coordinator.propose(request, from: parent) == .failure(refusal))
        #expect(await coordinator.startSession(request, from: parent) == .failure(refusal))
        request.presentation = .subagent
        _ = try coordinator.propose(request, from: parent).get()
        let child = PlumeSubagentStore.shared.add(to: parent, provider: .claudeCode)
        defer { TaskStore.closeTab(parent, in: context) }
        let session = HeadlessSession(tabID: child.id, taskID: task.id)
        coordinator.attach(to: session, task: task, tab: child)
        let server = try #require(session.mcpServer)
        let list = await server.handle(.object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/list")]))
        #expect(list?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["send_message"])
        #expect(await coordinator.startSession(request, from: child)
            == .failure(.failed("A subagent cannot start sessions of its own.")))
    }
}
