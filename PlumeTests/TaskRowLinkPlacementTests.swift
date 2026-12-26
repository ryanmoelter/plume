import Testing
import Foundation
import SwiftData
@testable import Plume

/// Where a task row shows each agent's Linear issues and pinned pull
/// requests: the task level holds what every top-level agent has, each
/// top-level agent adds what the others lack, and a child shows its whole set
/// only when it differs from its immediate parent's.
@MainActor
struct TaskRowLinkPlacementTests {
    private func issue(_ id: String) -> LinkedLinearIssue {
        LinkedLinearIssue(identifier: id, role: .working, sources: [.manual], subagents: [], touchedByMainAgent: false)
    }

    private func pr(_ number: Int) -> PullRequestReference {
        PullRequestReference(owner: "a", repo: "b", number: number)
    }

    private func set(_ issues: [String], _ pins: [Int] = []) -> TaskRowDetails.LinkSet {
        TaskRowDetails.LinkSet(issues: issues.map(issue), pinned: pins.map(pr))
    }

    @Test func aSoleAgentShowsItsLinksAtTheTaskLevel() {
        let placement = TaskRowDetails.linkPlacement([set(["A-1"], [1])], parents: [nil])
        #expect(placement.task == set(["A-1"], [1]))
        #expect(placement.agents == [set([])])
    }

    @Test func aSoleTopLevelAgentWithChildrenKeepsItsLinksAtTheTaskLevel() {
        let placement = TaskRowDetails.linkPlacement([set(["A-1"]), set(["A-1"])], parents: [nil, 0])
        #expect(placement.task == set(["A-1"]))
        #expect(placement.agents == [set([]), set([])])
    }

    @Test func severalTopLevelAgentsShareTheCommonLinksAndKeepTheirOwn() {
        let placement = TaskRowDetails.linkPlacement(
            [set(["A-1", "A-2"], [1, 2]), set(["A-3", "A-1"], [2])],
            parents: [nil, nil]
        )
        #expect(placement.task == set(["A-1"], [2]))
        #expect(placement.agents == [set(["A-2"], [1]), set(["A-3"])])
    }

    @Test func childSessionsNeverCountTowardWhatIsShared() {
        let placement = TaskRowDetails.linkPlacement(
            [set(["A-1"]), set([]), set(["A-1"])],
            parents: [nil, 0, nil]
        )
        #expect(placement.task == set(["A-1"]))
    }

    @Test func aChildMatchingItsParentShowsNothing() {
        let placement = TaskRowDetails.linkPlacement([set(["A-1"], [1]), set(["a-1"], [1])], parents: [nil, 0])
        #expect(placement.agents[1] == set([]))
    }

    @Test func aChildSharingSomeLinksShowsItsWholeSet() {
        let placement = TaskRowDetails.linkPlacement([set(["A-1"]), set(["A-1", "A-2"])], parents: [nil, 0])
        #expect(placement.agents[1] == set(["A-1", "A-2"]))
    }

    @Test func aDetachedChildMatchingItsParentShowsNothingAndDoesNotCount() {
        let placement = TaskRowDetails.linkPlacement(
            [set(["A-1"]), set(["A-2"]), set(["A-1"])],
            parents: [nil, nil, 0]
        )
        #expect(placement.task == set([]))
        #expect(placement.agents == [set(["A-1"]), set(["A-2"]), set([])])
    }

    @Test func aDetachedChildDifferingFromItsParentShowsItsWholeSetAndDoesNotCount() {
        let placement = TaskRowDetails.linkPlacement(
            [set(["A-1"]), set(["A-2"]), set(["A-1", "A-3"])],
            parents: [nil, nil, 0]
        )
        #expect(placement.task == set([]))
        #expect(placement.agents[2] == set(["A-1", "A-3"]))
    }

    @Test func aDetachedChildKeepsItsParentsLinksUnderTheParentsHeader() {
        let placement = TaskRowDetails.linkPlacement(
            [set(["A-1"]), set([])],
            parents: [nil, 0],
            depths: [0, 0]
        )
        #expect(placement.task == set([]))
        #expect(placement.agents == [set(["A-1"]), set([])])
    }

    @Test func aGrandchildComparesWithItsImmediateParent() {
        let placement = TaskRowDetails.linkPlacement(
            [set(["A-1"]), set(["A-2"]), set(["A-2"]), set(["A-1"])],
            parents: [nil, 0, 1, 1]
        )
        #expect(placement.agents[1] == set(["A-2"]))
        #expect(placement.agents[2] == set([]))
        #expect(placement.agents[3] == set(["A-1"]))
    }

    /// The shape of a migrated task: a detached child first, then the agent
    /// the migration moved the links and pins onto, then a second agent.
    @Test func migratedPinsShowUnderTheirAgentInARepository() {
        let placement = TaskRowDetails.linkPlacement(
            [set([]), set(["A-1"], [10, 11]), set([])],
            parents: [1, nil, nil],
            depths: [0, 0, 0]
        )
        #expect(placement.agents[1] == set(["A-1"], [10, 11]))

        let repository = SidebarLinkedWork.Checkout(
            directory: "/repo",
            pullRequest: InfoPaneFacts.PullRequestFacts(
                state: .pullRequest(PullRequest(number: 99, state: .open, isDraft: false, url: "https://github.com/a/b/pull/99")),
                checkRollup: nil
            )
        )
        let lines = SidebarLinkedWork.lines(
            issues: [], states: { _ in nil }, pinned: placement.agents[1].pinned, details: { _ in nil }, checkouts: [repository]
        ).lines
        #expect(lines == [.pinnedPullRequest(pr(10), detail: nil), .pinnedPullRequest(pr(11), detail: nil)])
    }

    @Test func linkLinesFollowTheirAgentsWorkspaceLines() {
        let first = TaskRowDetails.AgentGroup(
            header: TaskRowDetails.AgentHeader(tabID: UUID(), title: "One", status: .working),
            workspace: TaskRowDetails.DirectoryGroup(directory: "/p", branch: "one"),
            linkLines: [.linearIssue(identifier: "A-2", state: nil)]
        )
        let second = TaskRowDetails.AgentGroup(
            header: TaskRowDetails.AgentHeader(tabID: UUID(), title: "Two", status: .working),
            workspace: TaskRowDetails.DirectoryGroup(directory: "/p", branch: "two"),
            linkLines: [.linearIssue(identifier: "A-2", state: nil)]
        )

        let lines = TaskRowDetails.lines(agents: [first, second], activity: [first.header.tabID])
        let owners = TaskRowDetails.owningAgentLabels(lines)
        let keys = TaskRowDetails.wipeKeys(lines)

        #expect(lines[3] == .linearIssue(identifier: "A-2", state: nil))
        #expect(lines[4] == .activity(tabID: first.header.tabID))
        #expect(lines.last == .linearIssue(identifier: "A-2", state: nil))
        #expect(owners[3] == "One")
        #expect(owners.last == "Two")
        #expect(keys[3] != keys.last)
    }

    @Test func aParentCycleHasOneTopLevelAgentAndKeepsItsLinks() throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let first = try #require(task.tabs.first)
        let second = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)
        first.parentTabID = second.id
        second.parentTabID = first.id

        let tabs = [first, second]
        let parents = TaskRowDetails.parentIndices(of: tabs, topLevel: TaskStore.topLevelAgentTabs(of: task))
        let placement = TaskRowDetails.linkPlacement([set(["A-1"]), set(["A-1"])], parents: parents)

        #expect(parents == [nil, 0])
        #expect(placement.task == set(["A-1"]))
    }
}
