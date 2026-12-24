import Foundation
import SwiftData
import Testing
@testable import Plume

@MainActor
struct IssuesSurfaceTests {
    private let target = IssueTabTarget(orgID: "one", issueID: "id", identifier: "APP-42")

    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        return ModelContext(container)
    }

    @Test func pinnedListAndSelectedIssueSurviveReopening() throws {
        let context = try makeContext()
        let surface = TaskStore.issuesSurface(in: context)
        let list = try #require(surface.orderedTabs.first)
        #expect(list.isPinned)
        #expect(list.kind == .issueQueue)
        #expect(TaskStore.listed([surface]).isEmpty)
        #expect(!TaskStore.canAddTab(.review, to: surface))
        #expect(TaskStore.canAddTab(.issue, to: surface))
        #expect(TaskStore.reviewsSurface(in: context).id != surface.id)

        let issue = TaskStore.openIssueTab(for: target, in: surface, context: context)
        #expect(surface.paneTabIDs == [list.id, issue.id])
        #expect(issue.displayTitle == target.identifier)
        try context.save()

        let reopened = ModelContext(context.container)
        let restored = TaskStore.issuesSurface(in: reopened)
        #expect(restored.id == surface.id)
        #expect(restored.paneTabIDs == [list.id, issue.id])
        #expect(restored.selectedTabID == issue.id)
        let tab = try #require(restored.liveTabs.first { $0.id == issue.id })
        #expect(tab.issueTarget == target)
        #expect(tab.issueTarget?.identifier == target.identifier)
    }

    @Test func listFindsMovedIssueAndIgnoresArchivedTasks() throws {
        let context = try makeContext()
        let surface = TaskStore.issuesSurface(in: context)
        let task = TaskStore.createTask(in: context, siblings: [], firstTab: .issueQueue)
        let list = try #require(task.orderedTabs.first)
        #expect(!list.isPinned)
        let issue = TaskStore.openIssueTab(for: target, in: surface, context: context)
        #expect(TaskStore.moveTab(issue, to: task))
        TaskStore.selectTab(list, in: task)
        #expect(TaskStore.openIssueTab(for: target, in: surface, context: context).id == issue.id)
        #expect(task.selectedTabID == issue.id)
        #expect(!surface.isSplit)
        task.isArchived = true
        let replacement = TaskStore.openIssueTab(for: target, in: surface, context: context)
        #expect(replacement.id != issue.id)
        #expect(replacement.task?.id == surface.id)
    }

    @Test func taskMatchesStableIDsAcrossRenamesAndSeparatesWorkspaces() throws {
        let context = try makeContext()
        let task = TaskStore.createTask(in: context, siblings: [], firstTab: .issueQueue)
        let original = TaskStore.openIssueTab(for: target, in: task, context: context)
        let other = IssueTabTarget(orgID: "two", issueID: target.issueID, identifier: target.identifier)
        #expect(TaskStore.openIssueTab(for: other, in: task, context: context).id != original.id)
        let renamed = IssueTabTarget(orgID: target.orgID, issueID: target.issueID, identifier: "UI-5")
        let refocused = TaskStore.openIssueTab(for: renamed, in: task, context: context)
        #expect(refocused.id == original.id)
        #expect(refocused.displayTitle == "UI-5")
        #expect(task.selectedTabID == original.id)
        #expect(task.liveTabs.count == 3)
    }

    @Test(arguments: [true, false])
    func issueTabRetainsItsStatusAndEditedTitleAcrossRestoration(inSurface: Bool) throws {
        let context = try makeContext()
        let task = inSurface ? TaskStore.issuesSurface(in: context)
            : TaskStore.createTask(in: context, siblings: [], firstTab: .issueQueue)
        let issue = TaskStore.openIssueTab(for: target, in: task, context: context)
        func status(_ title: String, at time: TimeInterval) -> IssueTabTarget.Status {
            let done = LinearIssue(
                identifier: target.identifier, title: title, url: "https://linear.app/studio/issue/APP-42",
                stateName: "Done", stateType: .completed, stateColor: "#6475cb", assigneeName: nil, teamKey: "APP"
            )
            return IssueTabTarget.Status(done, updatedAt: Date(timeIntervalSince1970: time))
        }
        TaskStore.rememberIssueTabStatus(status("Example", at: 1), in: issue)
        let edited = status("Edited title", at: 2)
        TaskStore.rememberIssueTabStatus(edited, in: issue)
        try context.save()

        let reopened = ModelContext(context.container)
        let restored = try #require(TaskStore.existingTab(in: reopened) { $0.id == issue.id })
        #expect(restored.issueTarget?.lastStatus == edited)
        #expect(restored.issueTarget?.lastStatus?.issueTitle == "Edited title")
        #expect(restored.displayTitle == target.identifier)
    }

    @Test func teamMoveUpdatesTheRestoredIdentifierWithoutChangingTabIdentity() throws {
        let context = try makeContext()
        let task = TaskStore.issuesSurface(in: context)
        let tab = TaskStore.openIssueTab(for: target, in: task, context: context)
        func status(_ identifier: String, at time: TimeInterval) -> IssueTabTarget.Status {
            let issue = LinearIssue(
                identifier: identifier, title: "Example", url: "https://linear.app/studio/issue/\(identifier)",
                stateName: "Done", stateType: .completed, stateColor: "#6475cb", assigneeName: nil,
                teamKey: String(identifier.prefix { $0 != "-" })
            )
            return IssueTabTarget.Status(issue, updatedAt: Date(timeIntervalSince1970: time))
        }
        let original = status(target.identifier, at: 1)
        TaskStore.rememberIssueTabStatus(original, in: tab)
        TaskStore.rememberIssueTabStatus(status("UI-5", at: 2), in: tab)
        #expect(tab.displayTitle == "UI-5")
        var stale = target
        stale.lastStatus = original
        #expect(TaskStore.openIssueTab(for: stale, in: task, context: context).id == tab.id)
        try context.save()

        let reopened = ModelContext(context.container)
        let restored = try #require(TaskStore.existingTab(in: reopened) { $0.id == tab.id })
        #expect(restored.issueTarget == target)
        #expect(restored.displayTitle == "UI-5")
    }

    @Test func disablingIssuesRemovesItFromNavigation() {
        let id = UUID()
        let route = SidebarSelection.task(id).normalized(reviewsSurfaceID: nil, issuesSurfaceID: id)
        #expect(route == .issues)
        #expect(route.available(reviewsEnabled: true, issuesEnabled: false) == .home)
        #expect(SidebarKeyboardNavigation.entries(taskIDs: [], showsReviews: true, showsIssues: false) == [.home, .reviews])
        #expect(SidebarKeyboardNavigation.entries(taskIDs: [], showsReviews: false, showsIssues: false) == [.home])
    }
}
