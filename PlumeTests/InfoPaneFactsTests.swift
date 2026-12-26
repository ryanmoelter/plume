import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import Plume

@MainActor
struct InfoPaneFactsTests {
    private func subagent(_ id: String, _ status: TaskStatus = .working) -> SubagentTranscript {
        SubagentTranscript(id: id, transcript: Transcript(), modifiedAt: nil, status: status)
    }

    @Test func aChildSessionsCaptionAddsItsBranchOnlyWhenItDiffers() {
        let working = InfoPaneFacts.SessionFacts(id: UUID(), title: "fix", status: .working)
        var elsewhere = working
        elsewhere.branch = "fix-login"

        #expect(working.caption == "Working")
        #expect(elsewhere.caption == "Working · fix-login")
    }

    @Test func theParentSessionLeadsTheChildSessionsAndStaysOutOfTheCollapsedRow() {
        var facts = InfoPaneFacts(tabID: UUID())
        facts.parentSession = InfoPaneFacts.SessionFacts(id: UUID(), title: "parent", status: .awaitingReply)
        #expect(facts.sections == [.parentSession])
        #expect(facts.collapsedSections.isEmpty)

        facts.childSessions = [InfoPaneFacts.SessionFacts(id: UUID(), title: "child", status: .notStarted)]
        #expect(facts.sections == [.parentSession, .childSessions])
        #expect(facts.collapsedSections == [.childSessions])
    }

    @Test func aSessionBadgeIsNeverBlank() {
        for status in TaskStatus.allCases {
            #expect(!StatusBadge.isBlank(status: status, isUnread: false, showsRestingGlyph: true), "\(status)")
        }
        #expect(StatusBadge.isBlank(status: .awaitingReply, isUnread: false))
    }

    @Test func linkedPullRequestsLeaveOutTheBranchsOwn() {
        let own = PullRequestReference(owner: "a", repo: "b", number: 1)
        let other = PullRequestReference(owner: "a", repo: "b", number: 2)
        let entry = MentionCandidate.PullRequestEntry(
            number: 2, title: "Other", url: other.url, state: .open, isDraft: false, updatedAt: nil
        )
        let linked = InfoPaneFacts.linkedPullRequests(
            pinned: [],
            mentioned: [own, other],
            branchPullRequestURL: URL(string: "https://github.com/A/B/pull/1"),
            detail: { $0 == other ? .pullRequest(entry) : nil }
        )
        #expect(linked == [InfoPaneFacts.LinkedPullRequestFacts(reference: other, pullRequest: entry)])

        var facts = InfoPaneFacts(tabID: UUID())
        facts.linkedPullRequests = linked
        #expect(facts.sections == [.pullRequests])
        #expect(facts.collapsedSections.isEmpty)
    }

    @Test func aPinnedPullRequestTheConversationNamesShowsOnceAsPinned() {
        let first = PullRequestReference(owner: "a", repo: "b", number: 1)
        let second = PullRequestReference(owner: "a", repo: "b", number: 2)
        let linked = InfoPaneFacts.linkedPullRequests(
            pinned: [second],
            mentioned: [first, second],
            branchPullRequestURL: nil,
            detail: { _ in nil }
        )
        #expect(linked.map(\.reference) == [second, first])
        #expect(linked.map(\.role) == [.pinned, .mentioned])
    }

    @Test func aPinnedPullRequestThatIsTheBranchsOwnIsLeftOut() {
        let own = PullRequestReference(owner: "a", repo: "b", number: 1)
        let other = PullRequestReference(owner: "a", repo: "b", number: 2)
        let linked = InfoPaneFacts.linkedPullRequests(
            pinned: [own, other],
            mentioned: [own],
            branchPullRequestURL: URL(string: "https://github.com/A/B/pull/1/files"),
            detail: { _ in nil }
        )
        #expect(linked.map(\.reference) == [other])
        #expect(linked.map(\.role) == [.pinned])
    }

    @Test func thePinButtonKeepsAnEmptyPullRequestSection() {
        var facts = InfoPaneFacts(tabID: UUID())
        facts.canPinPullRequests = true
        #expect(facts.sections == [.pullRequests])
        #expect(facts.collapsedSections.isEmpty)
    }

    @Test func aTabWithNothingToSayHasNoSections() {
        #expect(InfoPaneFacts(tabID: UUID()).sections.isEmpty)
    }

    @Test func progressLeadsSessionActivityAndLinksInBothPaneSizes() {
        var facts = InfoPaneFacts(
            tabID: UUID(),
            parentSession: .init(id: UUID(), title: "Parent", status: .working),
            liveSubagents: [subagent("review")],
            turnProgress: CodexTurnProgress(plan: [.object(["step": .string("Edit"), "status": .string("inProgress")])]),
            canPinPullRequests: true
        )
        #expect(facts.sections == [.progress, .parentSession, .subagents, .pullRequests])
        #expect(facts.collapsedSections == [.progress, .subagents])

        facts.turnProgress = nil
        #expect(facts.sections == [.parentSession, .subagents, .pullRequests])
        #expect(facts.collapsedSections == [.subagents])
    }

    @Test func composerShowsTheActiveOrNextStepWhileThePaneDoesNotShowTheChecklist() {
        var progress = CodexTurnProgress(plan: [
            .object(["step": .string("Read"), "status": .string("completed")]),
            .object(["step": .string("Test"), "status": .string("pending")]),
            .object(["step": .string("Edit"), "status": .string("inProgress")])
        ])
        func composer(paneShowsSteps: Bool = false) -> CodexComposerProgress? {
            CodexComposerProgress(progress: progress, paneShowsSteps: paneShowsSteps, maxHeight: 160)
        }

        #expect(composer()?.step.text == "Edit")
        #expect(composer()?.progress.count == "1/3")
        #expect(composer(paneShowsSteps: true) == nil)
        progress.steps[2].status = .completed
        #expect(composer()?.step.text == "Test")
        progress.steps[1].status = .completed
        #expect(composer() == nil)
    }

    @Test func whatNeedsAttentionComesBeforeWhereItRuns() {
        let facts = InfoPaneFacts(
            tabID: UUID(),
            liveSubagents: [subagent("a")],
            backgroundTasks: [.init(id: "t", kind: .monitor, startedAt: Date(), expiresAt: nil)],
            planTitle: "Plan",
            folder: "Plume",
            branch: .init(name: "main", isWorktree: false, ahead: nil, behind: nil, isDirty: false),
            pullRequest: .init(state: .pullRequest(PullRequest(number: 7, state: .open, isDraft: false)), checkRollup: nil)
        )
        #expect(facts.sections == [.subagents, .backgroundTasks, .pullRequests, .plan, .folder, .branch])
    }

    @Test func sideChatsShowOnceAQuestionIsAskedButNotWhenCollapsed() {
        let facts = InfoPaneFacts(tabID: UUID(), planTitle: "Plan", folder: "Plume", sideChatCount: 2)
        #expect(facts.sections == [.plan, .sideChat, .folder])
        #expect(facts.collapsedSections == [.plan])
        #expect(!InfoPaneFacts(tabID: UUID(), sideChatCount: 0).sections.contains(.sideChat))
    }

    @Test func onlyCompletedSubagentsStillShowTheSection() {
        let facts = InfoPaneFacts(tabID: UUID(), completedSubagents: [subagent("a", .done)])
        #expect(facts.sections == [.subagents])
    }

    @Test func aSubagentInsideItsLingerCountsAsLive() {
        let settled = subagent("settled", .done)
        let lingering = subagent("lingering", .done)
        let split = InfoPaneFacts.splitSubagents(
            [settled, lingering, subagent("working")],
            hasSettled: { $0.id == "settled" }
        )
        #expect(split.live.map(\.id) == ["lingering", "working"])
        #expect(split.completed.map(\.id) == ["settled"])
    }

    @Test func completedSubagentsListNewestActivityFirst() {
        func dated(_ id: String, _ seconds: TimeInterval?) -> SubagentTranscript {
            SubagentTranscript(
                id: id, transcript: Transcript(),
                modifiedAt: seconds.map { Date(timeIntervalSince1970: $0) }, status: .done
            )
        }
        let ordered = InfoPaneFacts.newestFirst([
            dated("none1", nil), dated("old", 10), dated("tieA", 50), dated("new", 90), dated("tieB", 50), dated("none2", nil)
        ])
        #expect(ordered.map(\.id) == ["new", "tieA", "tieB", "old", "none1", "none2"])

        let split = InfoPaneFacts.splitSubagents(
            [dated("w2", nil), dated("old", 10), dated("w1", 99), dated("new", 90)],
            hasSettled: { $0.id == "old" || $0.id == "new" }
        )
        #expect(split.live.map(\.id) == ["w2", "w1"])
        #expect(split.completed.map(\.id) == ["new", "old"])
    }

    @Test func theCollapsedFormLeavesOutWhereItRunsAndSettledSubagents() {
        let facts = InfoPaneFacts(
            tabID: UUID(),
            completedSubagents: [subagent("a", .done)],
            planTitle: "Plan",
            folder: "Plume",
            branch: .init(name: "main", isWorktree: false, ahead: nil, behind: nil, isDirty: false),
            pullRequest: .init(state: .noPR, checkRollup: nil)
        )
        #expect(facts.collapsedSections == [.plan])
    }

    @Test func theCollapsedFormMarksAWorktree() {
        let facts = InfoPaneFacts(
            tabID: UUID(),
            branch: .init(name: "feature", isWorktree: true, ahead: nil, behind: nil, isDirty: false)
        )
        #expect(facts.collapsedSections == [.branch])
    }

    @Test func aPullRequestRowNeedsAPullRequest() {
        let open = PullRequest(number: 7, state: .open, isDraft: false)
        let withPR = InfoPaneFacts(tabID: UUID(), pullRequest: .init(state: .pullRequest(open), checkRollup: .success))
        #expect(withPR.collapsedSections == [.pullRequests])
        for state in [PullRequestFetchState.noPR, .localOnly, .loading] {
            let facts = InfoPaneFacts(tabID: UUID(), pullRequest: .init(state: state, checkRollup: nil))
            #expect(facts.sections.isEmpty)
        }
    }

    @Test func aHiddenPaneComesBackCollapsed() {
        #expect(InfoPaneState(rawValue: "hidden") == .collapsed)
        #expect(InfoPaneState(rawValue: "expanded") == .expanded)
    }

    @Test func aForgeThatCannotAnswerShowsNoPullRequestRow() {
        #expect(InfoPaneFacts.pullRequest(state: .forgeUnsupported) { $0.checkRollup() } == nil)
        #expect(InfoPaneFacts.pullRequest(state: nil) { $0.checkRollup() } == nil)
    }

    @Test func aPullRequestCarriesTheStoresRollup() {
        let pullRequest = PullRequest(number: 7, state: .open, isDraft: false)
        let facts = InfoPaneFacts.pullRequest(state: .pullRequest(pullRequest)) { _ in .pending }
        #expect(facts?.checkRollup == .pending)
    }

    // MARK: Linear

    private func link(
        _ identifier: String,
        _ role: LinearLinkRole = .working,
        sources: Set<LinearLinkSource> = [.branch],
        subagents: [String] = [],
        mainAgent: Bool = false
    ) -> LinkedLinearIssue {
        LinkedLinearIssue(
            identifier: identifier,
            role: role,
            sources: sources,
            subagents: subagents.map { LinearSubagentRef(id: $0, label: $0) },
            touchedByMainAgent: mainAgent
        )
    }

    private func linearIssue(_ identifier: String) -> LinearIssue {
        LinearIssue(
            identifier: identifier, title: "Title", url: "https://linear.app/x/issue/\(identifier)",
            stateName: "In Progress", stateType: .started, stateColor: "#f2c94c",
            assigneeName: "Ada", teamKey: "PLUME"
        )
    }

    @Test func linearSectionNeedsTheSettingAndAWorkspace() {
        func facts(enabled: Bool, configured: Bool) -> InfoPaneFacts {
            InfoPaneFacts(tabID: UUID(), linear: InfoPaneFacts.linear(
                isEnabled: enabled, isConfigured: configured, links: [], state: { _ in nil }, hasSettled: { _ in true }
            ))
        }
        #expect(facts(enabled: false, configured: true).sections.isEmpty)
        #expect(facts(enabled: true, configured: false).sections.isEmpty)
        #expect(facts(enabled: true, configured: true).sections == [.linearIssues])
        #expect(facts(enabled: true, configured: true).collapsedSections.isEmpty)
    }

    @Test func linksReplaceBothSectionsOnlyWhenBothWouldShow() {
        var facts = InfoPaneFacts(tabID: UUID(), canPinPullRequests: true)
        #expect(facts.sections == [.pullRequests])
        facts.linear = .init(main: [], mentioned: [])
        #expect(facts.sections == [.links])
        #expect(facts.collapsedSections.isEmpty)
        facts.canPinPullRequests = false
        #expect(facts.sections == [.linearIssues])
    }

    @Test func collapsedFormMarksLinksForEitherHalf() {
        let issues = InfoPaneFacts.linearIssues(links: [link("PLUME-1")], state: { _ in nil })
        var facts = InfoPaneFacts(tabID: UUID(), canPinPullRequests: true, linear: .init(main: issues, mentioned: []))
        #expect(facts.collapsedSections == [.links])
        facts.linear = .init(main: [], mentioned: [])
        let open = PullRequest(number: 7, state: .open, isDraft: false)
        facts.pullRequest = .init(state: .pullRequest(open), checkRollup: .success)
        #expect(facts.collapsedSections == [.links])
    }

    @Test func collapsedFormMarksLinearOnlyWithWorkingIssues() {
        let issues = InfoPaneFacts.linearIssues(links: [link("PLUME-1")], state: { _ in nil })
        let facts = InfoPaneFacts(tabID: UUID(), linear: .init(main: issues, mentioned: []))
        #expect(facts.collapsedSections == [.linearIssues])
    }

    @Test func aMentionedOnlySectionIsNotCollapsed() {
        let issues = InfoPaneFacts.linearIssues(links: [link("PLUME-1", .mentioned)], state: { _ in nil })
        let facts = InfoPaneFacts(tabID: UUID(), linear: .init(main: [], mentioned: issues))
        #expect(facts.linear?.workingCount == 0)
        #expect(!facts.collapsedSections.contains(.linearIssues))
    }

    @Test func settledMentionedIssuesSplitFromTheMainList() throws {
        let facts = try #require(InfoPaneFacts.linear(
            isEnabled: true,
            isConfigured: true,
            links: [link("A-1", .mentioned), link("B-2"), link("C-3", .mentioned)],
            state: { _ in nil },
            hasSettled: { $0 == "C-3" }
        ))
        #expect(facts.main.map(\.identifier) == ["B-2", "A-1"])
        #expect(facts.mentioned.map(\.identifier) == ["C-3"])
        #expect(facts.workingCount == 1)
        #expect(!facts.isEmpty)
    }

    @Test func workingIssuesComeBeforeMentionedOnes() {
        let issues = InfoPaneFacts.linearIssues(
            links: [link("A-1", .mentioned), link("B-2"), link("C-3", .mentioned), link("D-4")],
            state: { _ in nil }
        )
        #expect(issues.map(\.identifier) == ["B-2", "D-4", "A-1", "C-3"])
    }

    @Test func attributionNamesSubagentsAndTheMainAgent() {
        #expect(InfoPaneFacts.attribution(of: link("A-1")) == nil)
        #expect(InfoPaneFacts.attribution(of: link("A-1", mainAgent: true)) == nil)
        #expect(InfoPaneFacts.attribution(of: link("A-1", subagents: ["Explore"])) == "via Explore")
        #expect(InfoPaneFacts.attribution(of: link("A-1", subagents: ["Explore", "Plan"])) == "via Explore, Plan")
        #expect(
            InfoPaneFacts.attribution(of: link("A-1", subagents: ["Explore"], mainAgent: true))
                == "via Explore and main agent"
        )
    }

    @Test func fetchStatesReadAsWordsNeverAsNoIssue() {
        let issue = linearIssue("A-1")
        #expect(InfoPaneFacts.statusWord(for: .issue(issue)) == nil)
        #expect(InfoPaneFacts.statusWord(for: .stale(issue, reason: "offline")) == nil)
        #expect(InfoPaneFacts.statusWord(for: nil) == "loading")
        #expect(InfoPaneFacts.statusWord(for: .loading) == "loading")
        #expect(InfoPaneFacts.statusWord(for: .notFound) == "not found")
        #expect(InfoPaneFacts.statusWord(for: .noWorkspace) == "no workspace")
        #expect(InfoPaneFacts.statusWord(for: .failed("x")) == "offline")
        #expect(InfoPaneFacts.statusWord(for: .unauthorized) == "key rejected")
        #expect(InfoPaneFacts.statusWord(for: .rateLimited(until: Date())) == "rate limited")
    }

    @Test func aStaleIssueKeepsItsLastGoodValues() {
        let issue = linearIssue("A-1")
        let facts = InfoPaneFacts.linearIssues(
            links: [link("A-1")], state: { _ in .stale(issue, reason: "offline") }
        )
        #expect(facts.first?.title == "Title")
        #expect(facts.first?.stateName == "In Progress")
        #expect(facts.first?.assignee == "Ada")
        #expect(facts.first?.url == URL(string: issue.url))
        #expect(facts.first?.statusWord == nil)
    }

    // MARK: - Nesting under subagents

    private func subagent(_ id: String, parent: String?, _ status: TaskStatus = .working) -> SubagentTranscript {
        var subagent = subagent(id, status)
        subagent.descriptor = SubagentDescriptor(description: id, parentAgentID: parent)
        return subagent
    }

    private func task(_ id: String, parent: String?) -> BackgroundTaskTracker.Entry {
        BackgroundTaskTracker.Entry(id: id, kind: .monitor, startedAt: Date(), expiresAt: nil, parentAgentID: parent)
    }

    @Test func aSubagentsTasksAndSubagentsNestUnderIt() {
        let nesting = InfoPaneFacts.nest(
            live: [subagent("a", parent: nil), subagent("b", parent: "a")],
            completed: [subagent("c", parent: "a", .done)],
            backgroundTasks: [task("t1", parent: "a"), task("t2", parent: nil), task("t3", parent: "b")]
        )

        #expect(nesting.live.map(\.id) == ["a"])
        #expect(nesting.completed.isEmpty)
        #expect(nesting.backgroundTasks.map(\.id) == ["t2"])
        #expect(nesting.children["a"]?.liveSubagents.map(\.id) == ["b"])
        #expect(nesting.children["a"]?.completedSubagents.map(\.id) == ["c"])
        #expect(nesting.children["a"]?.backgroundTasks.map(\.id) == ["t1"])
        #expect(nesting.children["b"]?.backgroundTasks.map(\.id) == ["t3"])

        let facts = InfoPaneFacts(
            tabID: UUID(),
            liveSubagents: nesting.live,
            completedSubagents: nesting.completed,
            backgroundTasks: nesting.backgroundTasks,
            subagentChildren: nesting.children
        )
        #expect(facts.subagentCount == 3)
        #expect(facts.allLiveSubagents.map(\.id) == ["a", "b"])
    }

    @Test func workingSubagentIDsReachNestedSubagentsAndSkipStoppedOnes() {
        let nesting = InfoPaneFacts.nest(
            live: [subagent("a", parent: nil), subagent("b", parent: "a"), subagent("c", parent: nil, .done)],
            completed: [],
            backgroundTasks: []
        )
        let facts = InfoPaneFacts(
            tabID: UUID(),
            liveSubagents: nesting.live,
            completedSubagents: nesting.completed,
            subagentChildren: nesting.children
        )

        #expect(facts.workingSubagentIDs == ["a", "b"])
    }

    @Test func nestedTasksAreCountedAtAnyDepthAndTopLevelOnesAreNot() {
        let nesting = InfoPaneFacts.nest(
            live: [subagent("a", parent: nil), subagent("b", parent: "a")],
            completed: [],
            backgroundTasks: [task("t1", parent: "a"), task("t2", parent: nil), task("t3", parent: "b")]
        )
        let facts = InfoPaneFacts(
            tabID: UUID(),
            liveSubagents: nesting.live,
            completedSubagents: nesting.completed,
            backgroundTasks: nesting.backgroundTasks,
            subagentChildren: nesting.children
        )

        #expect(facts.allNestedBackgroundTasks.map(\.id) == ["t1", "t3"])
    }

    /// A foreground parent never appears in the live list, and one that
    /// ended may be gone from the transcript's subagents too.
    @Test func anUnknownParentLeavesItsChildAtTheTopLevel() {
        let nesting = InfoPaneFacts.nest(
            live: [subagent("b", parent: "gone")],
            completed: [],
            backgroundTasks: [task("t1", parent: "gone")]
        )

        #expect(nesting.live.map(\.id) == ["b"])
        #expect(nesting.backgroundTasks.map(\.id) == ["t1"])
        #expect(nesting.children.isEmpty)
    }

    @Test func runningWorkNeverNestsUnderASettledSubagent() {
        let nesting = InfoPaneFacts.nest(
            live: [subagent("b", parent: "a")],
            completed: [subagent("a", parent: nil, .done), subagent("c", parent: "a", .done)],
            backgroundTasks: [task("t1", parent: "a")]
        )

        #expect(nesting.live.map(\.id) == ["b"])
        #expect(nesting.completed.map(\.id) == ["a"])
        #expect(nesting.backgroundTasks.map(\.id) == ["t1"])
        #expect(nesting.children["a"]?.completedSubagents.map(\.id) == ["c"])
        #expect(nesting.children["a"]?.liveSubagents.isEmpty == true)
    }

    @Test func aParentCycleLeavesItsMembersAtTheTopLevel() {
        let nesting = InfoPaneFacts.nest(
            live: [subagent("a", parent: "b"), subagent("b", parent: "a"), subagent("c", parent: "a"), subagent("d", parent: "d")],
            completed: [],
            backgroundTasks: []
        )

        #expect(nesting.live.map(\.id) == ["a", "b", "d"])
        #expect(nesting.children["a"]?.liveSubagents.map(\.id) == ["c"])
        #expect(nesting.children["b"] == nil)
    }
}

@MainActor
struct InfoPaneLayoutTests {
    private let chatColumn: CGFloat = 672
    private let comfortable: CGFloat = 400

    @MainActor
    @Test func theComfortableMinimumIsTwoThirdsOfTheContentWidth() {
        let dimensions = Dimensions(bodySize: 15)
        #expect(dimensions.contentWidth == 600)
        #expect(dimensions.comfortableContentWidth == 400)
    }
    private let gap: CGFloat = 10
    private let pane = InfoPaneLayout.defaultPaneWidth

    private var reserve: CGFloat { pane + gap }

    private func side(
        width: CGFloat,
        state: InfoPaneState = .expanded,
        wasShown: Bool = true,
        paneWidth: CGFloat = InfoPaneLayout.defaultPaneWidth
    ) -> InfoPaneLayout.SideGeometry {
        InfoPaneLayout.side(
            width: width,
            gap: gap,
            chatColumnWidth: chatColumn,
            comfortableChatWidth: comfortable,
            paneWidth: paneWidth,
            state: state,
            wasShownBeside: wasShown,
            collapsedHeight: 28
        )
    }

    private func showsBeside(chatWidth: CGFloat, isShown: Bool, isPinned: Bool = true) -> Bool {
        InfoPaneLayout.showsBeside(
            availableWidth: chatWidth + reserve,
            chatColumnWidth: chatColumn,
            comfortableChatWidth: comfortable,
            reservedWidth: reserve,
            isShown: isShown,
            isPinned: isPinned
        )
    }

    @Test func wideningOpensThePaneOnlyOnceTheChatKeepsItsFullColumn() {
        #expect(!showsBeside(chatWidth: chatColumn - 1, isShown: false))
        #expect(showsBeside(chatWidth: chatColumn, isShown: false))
    }

    @Test func narrowingClosesThePaneOnlyBelowTheComfortableMinimum() {
        #expect(showsBeside(chatWidth: comfortable, isShown: true))
        #expect(!showsBeside(chatWidth: comfortable - 1, isShown: true))
    }

    @Test func betweenTheThresholdsThePaneKeepsItsState() {
        let deadBand = (comfortable + chatColumn) / 2
        #expect(showsBeside(chatWidth: deadBand, isShown: true))
        #expect(!showsBeside(chatWidth: deadBand, isShown: false))
    }

    @Test func aCollapsedPaneNeverShowsBeside() {
        #expect(!showsBeside(chatWidth: 5000, isShown: true, isPinned: false))
    }

    @Test func sidePinsByTheRatchet() {
        let deadBand = (comfortable + chatColumn) / 2 + reserve
        #expect(side(width: chatColumn + reserve, wasShown: false).isPinned)
        #expect(side(width: deadBand, wasShown: true).isPinned)
        #expect(!side(width: deadBand, wasShown: false).isPinned)
        #expect(side(width: deadBand, wasShown: false).fitsBeside)
        #expect(!side(width: comfortable + reserve - 1).isPinned)
        #expect(!side(width: comfortable + reserve - 1).fitsBeside)
    }

    @Test func aWiderPaneTakesItsWidthFromTheChat() {
        let pinned = side(width: 2000, paneWidth: 400)
        #expect(pinned.paneWidth == 400)
        #expect(pinned.chatTrailingReserve == 400 + gap)
    }

    @Test func thePaneWidthStaysWithinItsBounds() {
        #expect(side(width: 2000, paneWidth: 10).paneWidth == InfoPaneLayout.minimumPaneWidth)
        #expect(side(width: 2000, paneWidth: 10_000).paneWidth == InfoPaneLayout.maximumPaneWidth)
    }

    @Test func aDragNeverPushesTheChatBelowItsComfortableMinimum() {
        let width: CGFloat = comfortable + gap + 300
        #expect(side(width: width).maxPaneWidth == 300)
        #expect(side(width: 2000).maxPaneWidth == InfoPaneLayout.maximumPaneWidth)
        #expect(side(width: 100).maxPaneWidth == InfoPaneLayout.minimumPaneWidth)
    }

    /// Pinning never moves the chat vertically: that would slide every
    /// visible row while the pane animates.
    @Test func aPinnedPaneTakesRoomBesideTheChatAndKeepsTheTopInset() {
        let pinned = side(width: 2000)
        #expect(pinned.chatTrailingReserve == reserve)
        #expect(pinned.chatTopInset == side(width: 2000, state: .collapsed).chatTopInset)
    }

    @Test func aCollapsedPaneTakesRoomAboveTheChatAndNoneBesideIt() {
        let collapsed = side(width: 2000, state: .collapsed)
        #expect(collapsed.fitsBeside)
        #expect(!collapsed.isPinned)
        #expect(collapsed.chatTrailingReserve == 0)
        #expect(collapsed.chatTopInset == 28 + gap)
    }

    @Test func anUnmeasuredChatStartsPinned() {
        #expect(side(width: 0).isPinned)
    }

    @Test func aNarrowWindowNeverPinsEvenWhenExpanded() {
        let narrow = side(width: 600)
        #expect(!narrow.isPinned)
        #expect(narrow.chatTrailingReserve == 0)
        #expect(narrow.trailingInset == gap)
    }

    @Test func remoteControlShowsWithASessionAndMarksTheCollapsedRowOnlyWhenOn() {
        #expect(!InfoPaneFacts(tabID: UUID()).sections.contains(.remoteControl))
        let off = InfoPaneFacts(tabID: UUID(), folder: "Plume", remoteControl: .off)
        #expect(off.sections == [.remoteControl, .folder])
        #expect(off.collapsedSections.isEmpty)
        for status in [RemoteControlStatus.connecting, .failed("x")] {
            #expect(InfoPaneFacts(tabID: UUID(), remoteControl: status).collapsedSections.isEmpty)
        }
        #expect(InfoPaneFacts(tabID: UUID(), remoteControl: .on).collapsedSections == [.remoteControl])
    }

    @Test func remoteControlStatusFollowsClaudeState() {
        #expect(RemoteControlStatus(claude: .disconnected) == .off)
        #expect(RemoteControlStatus(claude: .connecting) == .connecting)
        #expect(RemoteControlStatus(claude: .connected(RemoteControlLink())) == .on)
        #expect(RemoteControlStatus(claude: .failed("nope")) == .failed("nope"))
        #expect(RemoteControlStatus.off.title == "Remote Control is off")
        #expect(RemoteControlStatus.on.title == "Remote Control is on")
    }
}

/// A section's bracket: a stub in the header's icon column while collapsed,
/// which runs left, curls down and grows into a bar ending at the last row's
/// content once expanded. x is measured from the content edge, so the bar
/// sits at a negative x in the padding.
struct InfoPaneBracketGeometryTests {
    private func geometry(
        progress: CGFloat,
        barX: CGFloat = -6,
        bottom: CGFloat = 100
    ) -> InfoPaneBracketGeometry {
        InfoPaneBracketGeometry(
            barX: barX,
            stubStartX: 4,
            stubEndX: 12,
            stubY: 12,
            bottom: bottom,
            progress: progress,
            cornerRadius: 4,
            barEndInset: 5
        )
    }

    private let reach = InfoPaneBracketGeometry.reachShare

    @Test func collapsedIsAStubInTheIconColumn() {
        let collapsed = geometry(progress: 0)
        #expect(collapsed.stubEnd == CGPoint(x: 12, y: 12))
        #expect(collapsed.runEnd == CGPoint(x: 4, y: 12))
        #expect(collapsed.cornerTurn == 0)
        #expect(collapsed.barEnd == collapsed.barStart)
    }

    // The run is 6 long (from 4 to the corner's start at -2), the corner 2π.
    @Test func expandingRunsLeftBeforeTheCorner() {
        let early = geometry(progress: reach * 0.25)
        #expect(early.runEnd.x < 4)
        #expect(early.runEnd.x > -2)
        #expect(early.cornerTurn == 0)
        #expect(early.barEnd == early.barStart)
    }

    @Test func theCornerFinishesBeforeTheBarGrows() {
        let reached = geometry(progress: reach)
        #expect(reached.runEnd == CGPoint(x: -2, y: 12))
        #expect(abs(reached.cornerTurn - 1) < 0.0001)
        #expect(reached.barEnd == reached.barStart)
    }

    // 95 is the section's 100 less the last row's 5 of padding.
    @Test func expandedCurlsIntoABarEndingAtTheLastRow() {
        let expanded = geometry(progress: 1)
        #expect(expanded.runEnd == CGPoint(x: -2, y: 12))
        #expect(expanded.cornerCenter == CGPoint(x: -2, y: 16))
        #expect(abs(expanded.cornerTurn - 1) < 0.0001)
        #expect(expanded.barStart == CGPoint(x: -6, y: 16))
        #expect(expanded.barEnd == CGPoint(x: -6, y: 95))
    }

    // Half of the bar's 79: 95 less the corner's end at 16.
    @Test func halfwayThroughTheBarIsHalfItsLength() {
        let half = geometry(progress: reach + (1 - reach) / 2)
        #expect(abs(half.barEnd.y - (16 + 39.5)) < 0.0001)
    }

    @Test func aShortSectionShrinksTheCorner() {
        let short = geometry(progress: 1, bottom: 19)
        #expect(short.cornerRadius == 2)
        #expect(short.barStart.y == 14)
        #expect(short.barEnd.y == 14)
    }

    // The stub starts only 2 right of this bar, under the radius of 4.
    @Test func aShortRunShrinksTheCorner() {
        let near = geometry(progress: 1, barX: 2)
        #expect(near.cornerRadius == 2)
        #expect(near.runEnd == CGPoint(x: 4, y: 12))
        #expect(near.barStart == CGPoint(x: 2, y: 14))
    }

    @Test func theStrokeFadesWithProgressAndClamps() {
        #expect(InfoPaneBracketGeometry.lineFade(progress: -0.5) == 0)
        #expect(InfoPaneBracketGeometry.lineFade(progress: 0) == 0)
        #expect(InfoPaneBracketGeometry.lineFade(progress: 0.25) == 0.25)
        #expect(InfoPaneBracketGeometry.lineFade(progress: 1) == 1)
        #expect(InfoPaneBracketGeometry.lineFade(progress: 1.2) == 1)
    }

    // Each line's edge is its center ± half the line width.
    @MainActor @Test func barsFitThePaddingClearOfEachOther() {
        let pointSize = Typography(bodySize: AppSettings.defaultChatFontSize).caption.size
        let half = InfoPaneBracketStub(pointSize: pointSize, centerX: 0).lineWidth / 2
        #expect(InfoPaneLayout.sectionBarX + InfoPaneLayout.panePadding == 6)
        #expect(InfoPaneLayout.sectionBarX + half < InfoPaneLayout.nestedBarX - half)
        #expect(InfoPaneLayout.nestedBarX + half < 0)
    }

    // 8.05 long cap to cap at 10 pt: 0.88 of it is the two half caps.
    @Test func theStubMatchesThePlusArm() {
        let stub = InfoPaneBracketStub(pointSize: 10, centerX: 8)
        #expect(abs(stub.lineWidth - 0.88) < 0.0001)
        #expect(abs(stub.startX - (8 - 3.585)) < 0.0001)
        #expect(abs(stub.endX - (8 + 3.585)) < 0.0001)
    }

    // The default chat font's caption.
    @MainActor @Test func theStubSitsInTheIconColumn() {
        let pointSize = Typography(bodySize: AppSettings.defaultChatFontSize).caption.size
        let stub = InfoPaneBracketStub(pointSize: pointSize, centerX: InfoPaneLayout.iconColumnWidth / 2)
        #expect(stub.startX - stub.lineWidth / 2 >= 0)
        #expect(stub.endX + stub.lineWidth / 2 <= InfoPaneLayout.iconColumnWidth)
        #expect(abs((stub.startX + stub.endX) / 2 - InfoPaneLayout.iconColumnWidth / 2) < 0.0001)
    }

    @MainActor @Test func thePlusRatiosMatchTheRenderedSymbol() throws {
        let pointSize: CGFloat = 16
        let arm = try Self.renderedPlusArm(pointSize: pointSize)
        // SF Symbols' stroke shifts between macOS releases: one release draws
        // it 0.007 per point (8%) off the ratio measured on another. A tenth
        // of a point at 16 pt doesn't show, so the stroke allows about 11%;
        // the arm length stays as tight as before.
        #expect(abs(arm.stroke / pointSize - InfoPaneBracketStub.plusStrokeRatio) < 0.01)
        #expect(abs(arm.length / pointSize - InfoPaneBracketStub.plusArmLengthRatio) < 0.01)
    }

    /// Sums the alpha coverage of `plus` drawn at 2x, along the row through
    /// its horizontal arm and down a column a tenth of the way along it.
    @MainActor private static func renderedPlusArm(pointSize: CGFloat) throws -> (length: CGFloat, stroke: CGFloat) {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular, scale: .medium)
        let image = try #require(
            NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        )
        let scale: CGFloat = 2
        let width = Int(ceil(image.size.width * scale))
        let height = Int(ceil(image.size.height * scale))
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()

        func alpha(_ x: Int, _ y: Int) -> CGFloat { bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0 }
        let rowSums = (0..<height).map { y in (0..<width).reduce(0) { $0 + alpha($1, y) } }
        let armRow = try #require(rowSums.indices.max { rowSums[$0] < rowSums[$1] })
        let firstX = try #require((0..<width).first { alpha($0, armRow) >= 0.5 })
        let lastX = try #require((0..<width).last { alpha($0, armRow) >= 0.5 })
        let column = firstX + (lastX - firstX) / 10 + 1
        let columnSum = (0..<height).reduce(0) { $0 + alpha(column, $1) }
        return (rowSums[armRow] / scale, columnSum / scale)
    }
}
