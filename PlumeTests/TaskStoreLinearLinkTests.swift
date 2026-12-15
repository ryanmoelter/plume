import Testing
import Foundation
import SwiftData
@testable import Plume

/// The link helpers round-trip `LinearTaskLinks` through
/// `TaskTab.integrationsData` and leave it untouched when nothing changes.
/// Task-level calls land on the primary agent tab, and a task-level unlink
/// touches only the tabs where the issue is working.
@MainActor
struct TaskStoreLinearLinkTests {
    private func makeTask() throws -> (WorkTask, ModelContext) {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        return (TaskStore.createTask(in: context, siblings: []), context)
    }

    @Test func linkingNormalizesAndPersists() throws {
        let (task, context) = try makeTask()
        _ = context
        let tab = try #require(task.tabs.first)

        #expect(TaskStore.linkLinearIssue("https://linear.app/x/issue/plume-102/some-title", to: tab))
        #expect(!TaskStore.linkLinearIssue("not an issue", to: tab))

        #expect(TaskStore.linearLinks(for: tab).manual == [LinearIssueRef(identifier: "PLUME-102")])
        #expect(task.integrationsData == nil)
    }

    @Test func unlinkingRecordsUnlinkedAndRelinkingClearsIt() throws {
        let (task, context) = try makeTask()
        _ = context
        let tab = try #require(task.tabs.first)
        TaskStore.linkLinearIssue("PLUME-1", to: tab)
        TaskStore.promoteLinearIssue("PLUME-2", in: tab)

        TaskStore.unlinkLinearIssue("PLUME-1", from: tab)
        #expect(TaskStore.linearLinks(for: tab).manual.isEmpty)
        #expect(TaskStore.linearLinks(for: tab).unlinked == ["PLUME-1"])
        #expect(TaskStore.linearLinks(for: tab).promoted == [LinearIssueRef(identifier: "PLUME-2")])

        TaskStore.linkLinearIssue("PLUME-1", to: tab)
        #expect(TaskStore.linearLinks(for: tab).unlinked.isEmpty)
    }

    @Test func agentStartedIssuesLandOnTheTabThatStartedThem() throws {
        let (task, context) = try makeTask()
        let other = TaskStore.createTask(in: context, siblings: [task])
        let tab = try #require(task.tabs.first)

        #expect(TaskStore.recordAgentStartedLinearIssues(["PLUME-3"], inTab: tab.id, among: [other, task]))
        let data = tab.integrationsData
        TaskStore.recordAgentStartedLinearIssues(["PLUME-3"], inTab: tab.id, among: [other, task])

        #expect(TaskStore.linearLinks(for: tab).agentStarted == [LinearIssueRef(identifier: "PLUME-3")])
        #expect(tab.integrationsData == data)
        #expect(other.tabs.allSatisfy { $0.integrationsData == nil })
        #expect(!TaskStore.recordAgentStartedLinearIssues(["PLUME-3"], inTab: UUID(), among: [task]))
    }

    @Test func aChildsStartedIssueStaysOnTheChild() throws {
        let (task, context) = try makeTask()
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)

        TaskStore.recordAgentStartedLinearIssues(["PLUME-4"], inTab: child.id, among: [task])

        #expect(TaskStore.linearLinks(for: child).agentStarted == [LinearIssueRef(identifier: "PLUME-4")])
        #expect(parent.integrationsData == nil)
    }

    @Test func aTaskLevelLinkLandsOnTheFirstTopLevelAgentTab() throws {
        let (task, context) = try makeTask()
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        child.orderIndex = -1

        #expect(TaskStore.primaryAgentTab(of: task)?.id == parent.id)
        #expect(TaskStore.linkLinearIssue("PLUME-5", to: task))
        #expect(TaskStore.linearLinks(for: parent).manual == [LinearIssueRef(identifier: "PLUME-5")])
        #expect(child.integrationsData == nil)
    }

    @Test func aTaskWithNoAgentTabRefusesATaskLevelLink() throws {
        let (task, context) = try makeTask()
        let agent = try #require(task.tabs.first)
        TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.closeTab(agent, in: context)

        #expect(TaskStore.primaryAgentTab(of: task) == nil)
        #expect(!TaskStore.linkLinearIssue("PLUME-6", to: task))
    }

    @Test func aTaskLevelUnlinkWithNoWorkingTabRecordsOnThePrimaryTab() throws {
        let (task, context) = try makeTask()
        let primary = try #require(task.tabs.first)
        let other = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)

        TaskStore.unlinkLinearIssue("plume-9", from: task)

        #expect(TaskStore.linearLinks(for: primary).unlinked == ["PLUME-9"])
        #expect(other.integrationsData == nil)
    }

    @Test func anOrphanedChildIsTheTopLevelAgentTab() throws {
        let (task, context) = try makeTask()
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        #expect(TaskStore.topLevelAgentTabs(of: task).map(\.id) == [parent.id])
        #expect(TaskStore.primaryAgentTab(of: task)?.id == parent.id)

        child.parentTabID = UUID()
        TaskStore.closeTab(parent, in: context)

        #expect(TaskStore.topLevelAgentTabs(of: task).map(\.id) == [child.id])
        #expect(TaskStore.primaryAgentTab(of: task)?.id == child.id)
        #expect(TaskStore.linkLinearIssue("PLUME-8", to: task))
        #expect(TaskStore.linearLinks(for: child).manual == [LinearIssueRef(identifier: "PLUME-8")])
    }

    @Test func aTaskLevelUnlinkTouchesOnlyTabsWhereTheIssueIsWorking() throws {
        let (task, context) = try makeTask()
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        let bystander = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)
        TaskStore.linkLinearIssue("PLUME-7", to: parent)
        TaskStore.linkLinearIssue("PLUME-7", to: child)

        TaskStore.unlinkLinearIssue("PLUME-7", from: task)

        #expect(TaskStore.linearLinks(for: parent).unlinked == ["PLUME-7"])
        #expect(TaskStore.linearLinks(for: child).unlinked == ["PLUME-7"])
        #expect(bystander.integrationsData == nil)
    }
}
