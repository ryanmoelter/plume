import Testing
@testable import Plume

@MainActor
struct LinearIssueGroupsTests {
    private func issue(
        _ id: String,
        role: LinearLinkRole = .working,
        sources: Set<LinearLinkSource> = [],
        createdByAgent: Bool = false
    ) -> InfoPaneFacts.LinearIssueFacts {
        InfoPaneFacts.LinearIssueFacts(identifier: id, role: role, sources: sources, createdByAgent: createdByAgent)
    }

    @Test func manualBranchAndPromotedSourcesArePinned() {
        for source: LinearLinkSource in [.manual, .branch, .promoted] {
            let groups = InfoPaneLinearIssueGroups(main: [issue("PLUME-1", sources: [source])], mentioned: [])
            #expect(groups.pinned.map(\.identifier) == ["PLUME-1"], "\(source)")
        }
    }

    @Test func agentStartedIsStartedNotPinned() {
        let groups = InfoPaneLinearIssueGroups(main: [issue("PLUME-1", sources: [.agentStarted])], mentioned: [])
        #expect(groups.started.map(\.identifier) == ["PLUME-1"])
        #expect(groups.pinned.isEmpty)
    }

    @Test func createdByAgentAndNotStartedIsCreated() {
        let groups = InfoPaneLinearIssueGroups(main: [issue("PLUME-1", sources: [.agent], createdByAgent: true)], mentioned: [])
        #expect(groups.created.map(\.identifier) == ["PLUME-1"])
    }

    @Test func startedTakesPriorityOverCreated() {
        let groups = InfoPaneLinearIssueGroups(
            main: [issue("PLUME-1", sources: [.agentStarted], createdByAgent: true)],
            mentioned: []
        )
        #expect(groups.started.map(\.identifier) == ["PLUME-1"])
        #expect(groups.created.isEmpty)
    }

    @Test func pinnedTakesPriorityOverStartedAndCreated() {
        let groups = InfoPaneLinearIssueGroups(
            main: [issue("PLUME-1", sources: [.manual, .agentStarted], createdByAgent: true)],
            mentioned: []
        )
        #expect(groups.pinned.map(\.identifier) == ["PLUME-1"])
        #expect(groups.started.isEmpty)
        #expect(groups.created.isEmpty)
    }

    @Test func merelyEditedIssuesTakeNoGroup() {
        let groups = InfoPaneLinearIssueGroups(main: [issue("PLUME-1", sources: [.agent])], mentioned: [])
        #expect(groups.pinned.isEmpty)
        #expect(groups.started.isEmpty)
        #expect(groups.created.isEmpty)
    }

    @Test func lingeringMentionedIssuesStayOutOfTheThreeGroups() {
        let lingering = issue("PLUME-2", role: .mentioned)
        let groups = InfoPaneLinearIssueGroups(main: [issue("PLUME-1", sources: [.manual]), lingering], mentioned: [])
        #expect(groups.lingering.map(\.identifier) == ["PLUME-2"])
        #expect(groups.pinned.map(\.identifier) == ["PLUME-1"])
    }

    @Test func aLoneGroupIsUngrouped() {
        for source: LinearLinkSource in [.manual, .agentStarted] {
            let groups = InfoPaneLinearIssueGroups(main: [issue("PLUME-1", sources: [source])], mentioned: [])
            #expect(!groups.isGrouped, "\(source)")
        }
        let created = InfoPaneLinearIssueGroups(main: [issue("PLUME-1", sources: [.agent], createdByAgent: true)], mentioned: [])
        #expect(!created.isGrouped)
    }

    @Test func aLoneMentionedIssueIsGrouped() {
        let groups = InfoPaneLinearIssueGroups(main: [], mentioned: [issue("PLUME-1", role: .mentioned)])
        #expect(groups.isGrouped)
    }

    @Test func twoOrMoreGroupsAreGrouped() {
        let groups = InfoPaneLinearIssueGroups(
            main: [issue("PLUME-1", sources: [.manual]), issue("PLUME-2", sources: [.agentStarted])],
            mentioned: []
        )
        #expect(groups.isGrouped)
    }

    @Test func nothingIsUngrouped() {
        #expect(!InfoPaneLinearIssueGroups(main: [], mentioned: []).isGrouped)
    }
}
