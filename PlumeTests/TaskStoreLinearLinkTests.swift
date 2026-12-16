import Testing
import Foundation
import SwiftData
@testable import Plume

/// The link helpers round-trip `LinearTaskLinks` through
/// `TaskTab.integrationsData` and leave it untouched when nothing changes.
/// Task-level calls land on the primary agent tab, and a task with no agent
/// tab keeps its links in its own data until it gains one.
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

    @Test func theFirstTopLevelAgentTabIsThePrimaryTab() throws {
        let (task, context) = try makeTask()
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        child.orderIndex = -1

        #expect(TaskStore.primaryAgentTab(of: task)?.id == parent.id)
    }

    @Test func aTaskWithNoAgentTabHasNoPrimaryTab() throws {
        let (task, context) = try makeTask()
        let agent = try #require(task.tabs.first)
        TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.closeTab(agent, in: context)

        #expect(TaskStore.primaryAgentTab(of: task) == nil)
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
    }

    @Test func aParentCycleFallsBackToTheFirstNestedRoot() throws {
        let (task, context) = try makeTask()
        let first = try #require(task.tabs.first)
        let second = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)
        first.parentTabID = second.id
        second.parentTabID = first.id

        #expect(TaskStore.topLevelAgentTabs(of: task).map(\.id) == [first.id])
        #expect(TaskStore.primaryAgentTab(of: task)?.id == first.id)
    }

    @Test func legacyPinsOfATaskAreReadFromItsOwnData() throws {
        let (task, _) = try makeTask()
        let reference = PullRequestReference(owner: "a", repo: "b", number: 3)
        task.integrationsData = TaskIntegrations(pullRequests: PullRequestTaskLinks(pinned: [reference])).encoded()

        #expect(TaskStore.legacyPinnedPullRequests(of: task) == [reference])
    }

    private func makeTerminalOnlyTask(withLegacy reference: PullRequestReference) throws -> (WorkTask, ModelContext) {
        let (task, context) = try makeTask()
        let agent = try #require(task.tabs.first)
        TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.closeTab(agent, in: context)
        task.integrationsData = TaskIntegrations(
            linear: LinearTaskLinks(manual: [LinearIssueRef(identifier: "PLUME-7")]),
            pullRequests: PullRequestTaskLinks(pinned: [reference])
        ).encoded()
        return (task, context)
    }

    @Test func aTaskWithNoAgentTabLinksInItsOwnData() throws {
        let (task, _) = try makeTerminalOnlyTask(withLegacy: PullRequestReference(owner: "a", repo: "b", number: 3))

        #expect(TaskStore.linkLegacyLinearIssue("plume-8", to: task))
        #expect(!TaskStore.linkLegacyLinearIssue("not an issue", to: task))

        let manual = TaskIntegrations.decode(task.integrationsData).linear?.manual.map(\.identifier)
        #expect(manual == ["PLUME-7", "PLUME-8"])
    }

    @Test func aTaskWithNoAgentTabUnlinksAndUnpinsInItsOwnData() throws {
        let reference = PullRequestReference(owner: "a", repo: "b", number: 3)
        let (task, _) = try makeTerminalOnlyTask(withLegacy: reference)

        TaskStore.unlinkLinearIssue("plume-7", from: task)
        TaskStore.unpinLegacyPullRequest(reference, from: task)

        let legacy = TaskIntegrations.decode(task.integrationsData)
        #expect(legacy.linear == LinearTaskLinks(unlinked: ["PLUME-7"]))
        #expect(legacy.pullRequests == nil)
        #expect(TaskStore.legacyPinnedPullRequests(of: task).isEmpty)
    }

    @Test func legacyDataMovesOntoTheFirstAgentTabTheTaskGains() throws {
        let reference = PullRequestReference(owner: "a", repo: "b", number: 3)
        let (task, context) = try makeTerminalOnlyTask(withLegacy: reference)

        let agent = TaskStore.addTab(to: task, kind: .agent, in: context)

        #expect(task.integrationsData == nil)
        #expect(TaskStore.linearLinks(for: agent).manual == [LinearIssueRef(identifier: "PLUME-7")])
        #expect(TaskIntegrations.decode(agent.integrationsData).pullRequests?.pinned == [reference])
    }

    @Test func legacyDataMovesOntoAnAgentTabMovedIntoTheTask() throws {
        let reference = PullRequestReference(owner: "a", repo: "b", number: 3)
        let (task, context) = try makeTerminalOnlyTask(withLegacy: reference)
        let source = TaskStore.createTask(in: context, siblings: [task])
        let agent = try #require(source.tabs.first)
        TaskStore.addTab(to: source, kind: .terminal, in: context)

        #expect(TaskStore.moveTab(agent, to: task))

        #expect(task.integrationsData == nil)
        #expect(TaskStore.linearLinks(for: agent).manual == [LinearIssueRef(identifier: "PLUME-7")])
    }

    @Test func aTabOutsideAnyRepositoryIsScopedByItsTasksRepositories() throws {
        let (task, context) = try makeTask()
        let tab = try #require(task.tabs.first)
        let other = TaskStore.addTab(to: task, kind: .terminal, in: context)
        other.repoPath = "/repos/a"

        #expect(LinearStore.scopeRepositories(of: tab) == ["/repos/a"])
        tab.repoPath = "/repos/b"
        #expect(LinearStore.scopeRepositories(of: tab) == ["/repos/b"])
    }
}
