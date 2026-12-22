import Foundation
import SwiftData
import Testing
@testable import Plume

@MainActor
struct ChildSessionLifetimeTests {
    @Test(arguments: [AgentProviderKind.claudeCode, .codex, .antigravity])
    func aSessionKeepsItsLaunchTabAliveAfterSaving(provider: AgentProviderKind) throws {
        weak var launchTab: TaskTab?
        weak var attachedSession: (any AgentSession)?
        try autoreleasepool {
            let context = ModelContext(try ModelContainer(
                for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            ))
            let session: any AgentSession = try autoreleasepool {
                let task = TaskStore.createTask(in: context, siblings: [])
                let tab = try #require(task.tabs.first)
                tab.provider = provider
                launchTab = tab
                let coordinator = ChildSessionCoordinator.shared
                let session: any AgentSession
                switch provider {
                case .claudeCode:
                    let claude = HeadlessSession(tabID: tab.id, taskID: task.id)
                    coordinator.attach(to: claude, task: task, tab: tab)
                    session = claude
                case .codex:
                    let codex = CodexSession(tabID: tab.id, taskID: task.id)
                    coordinator.attach(to: codex, tab: tab)
                    session = codex
                case .antigravity:
                    let antigravity = AntigravitySession(tabID: tab.id, taskID: task.id)
                    coordinator.attach(to: antigravity, tab: tab)
                    session = antigravity
                }
                try context.save()
                return session
            }
            attachedSession = session
            withExtendedLifetime((context, session)) {
                #expect(launchTab?.isSessionOpen == true)
                #expect(launchTab?.id == session.tabID)
            }
        }
        #expect(attachedSession == nil)
        #expect(launchTab == nil)
    }
}
