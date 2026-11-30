import SwiftData
import Testing
@testable import Plume

@MainActor
struct SidebarProviderIconTests {
    private func context() throws -> ModelContext {
        ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
    }

    @discardableResult
    private func addTab(
        _ provider: AgentProviderKind,
        to task: WorkTask,
        in context: ModelContext,
        kind: TabKind = .agent
    ) -> TaskTab {
        let tab = TaskTab(kind: kind, orderIndex: task.tabs.count, task: task)
        tab.provider = provider
        context.insert(tab)
        task.tabs.append(tab)
        return tab
    }

    @Test(arguments: AgentProviderKind.allCases)
    func visibilityFollowsOpenAgentTabs(firstProvider: AgentProviderKind) throws {
        let context = try context()
        let first = WorkTask(title: "First", orderIndex: 0)
        let second = WorkTask(title: "Second", orderIndex: 1)
        context.insert(first)
        context.insert(second)
        let otherProvider: AgentProviderKind = firstProvider == .codex ? .claudeCode : .codex
        let tasks = [first, second]

        #expect(!AgentProviderIcon.hasMixedProviders(in: tasks))
        addTab(firstProvider, to: first, in: context)
        addTab(firstProvider, to: second, in: context)
        addTab(otherProvider, to: first, in: context, kind: .terminal)
        #expect(!AgentProviderIcon.hasMixedProviders(in: tasks))

        let differentAgent = addTab(otherProvider, to: second, in: context)
        #expect(!differentAgent.hasAgentSession)
        #expect(AgentProviderIcon.hasMixedProviders(in: tasks))

        second.isArchived = true
        #expect(!AgentProviderIcon.hasMixedProviders(in: tasks))
        second.isArchived = false
        context.delete(differentAgent)
        #expect(!AgentProviderIcon.hasMixedProviders(in: tasks))
    }

    @Test func taskTitlesShowTheSharedProviderOfTheirTopLevelAgents() {
        let first = TaskTab(kind: .agent, orderIndex: 0)
        let second = TaskTab(kind: .agent, orderIndex: 1)
        first.provider = .codex
        second.provider = .claudeCode

        #expect(TaskRowDetails.titleProvider(in: []) == nil)
        #expect(TaskRowDetails.titleProvider(in: [(first, 0)]) == .codex)
        #expect(TaskRowDetails.titleProvider(in: [(first, 0), (second, 1)]) == .codex)
        #expect(TaskRowDetails.titleProvider(in: [(first, 0), (second, 0)]) == nil)
        second.provider = .codex
        #expect(TaskRowDetails.titleProvider(in: [(first, 0), (second, 0)]) == .codex)
    }
}
