import Foundation
import SwiftData
import Testing
@testable import Plume

/// A second context sees only what the fork saved before launching the CLI.
@MainActor
struct ForkedTabWatchTests {
    private func context() throws -> ModelContext {
        ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
    }

    // At least one source differs from the app's default provider.
    @Test(arguments: [AgentProviderKind.claudeCode, .codex])
    func aForkSavesItsProviderAndSessionBeforeLaunch(provider: AgentProviderKind) throws {
        let context = try context()
        let task = WorkTask(title: "forked", orderIndex: 0)
        context.insert(task)
        let source = TaskStore.addTab(to: task, kind: .agent, provider: provider, in: context)
        let directory = "/tmp/plume-fork-test"
        source.workspace = .directory(directory)
        let sessionID = UUID().uuidString.lowercased()

        let fork = ChatTabView.prepareFork(
            from: source, in: task, resumeSessionID: "parent", newSessionID: sessionID, context: context
        )

        let saved = ModelContext(context.container)
        let tabs = try saved.fetch(FetchDescriptor<TaskTab>())
        let persisted = try #require(tabs.first { $0.id == fork.id })
        #expect(persisted.provider == provider)
        #expect(persisted.agentSessionID == sessionID)
        let expected = provider == .claudeCode
            ? SessionJSONLReader.transcriptPath(workingDirectory: directory, sessionID: sessionID) : nil
        #expect(persisted.sessionJSONLPath == expected)
    }
}
