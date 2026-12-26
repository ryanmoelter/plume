import Foundation
import Testing
@testable import Plume

/// The sidebar pairs issues and pull requests the info pane's way: chips on
/// an issue's line, a line of its own for a pull request with no issue or
/// several, a stack's lines together, each with its place in the graph, and
/// one hard cap of four across issues and pull requests.
@MainActor
struct SidebarLinkedWorkTests {
    private func linked(_ id: String, sources: Set<LinearLinkSource> = [.manual]) -> LinkedLinearIssue {
        LinkedLinearIssue(identifier: id, role: .working, sources: sources, subagents: [], touchedByMainAgent: false)
    }

    private func ref(_ number: Int) -> PullRequestReference {
        PullRequestReference(owner: "a", repo: "b", number: number)
    }

    private func entry(
        _ number: Int, title: String = "T", branch: String? = nil, state: PullRequestState = .open
    ) -> MentionCandidate.PullRequestEntry {
        MentionCandidate.PullRequestEntry(
            number: number, title: title, url: ref(number).url, state: state, isDraft: false, updatedAt: nil, headBranch: branch
        )
    }

    private func pull(_ number: Int, title: String = "T", state: PullRequestState = .open) -> PullRequest {
        PullRequest(number: number, state: state, isDraft: false, url: ref(number).url, title: title)
    }

    private func checkout(
        _ directory: String = "/a",
        number: Int? = nil,
        branch: String? = nil,
        stack: InfoPaneFacts.StackFacts? = nil
    ) -> SidebarLinkedWork.Checkout {
        SidebarLinkedWork.Checkout(
            directory: directory,
            pullRequest: InfoPaneFacts.PullRequestFacts(
                state: number.map { .pullRequest(pull($0)) } ?? .noPR, checkRollup: nil, forge: .github, headBranch: branch
            ),
            stack: stack
        )
    }

    private func issue(_ id: String, _ type: LinearStateType) -> LinearIssueFetchState {
        .issue(LinearIssue(
            identifier: id, title: id, url: "https://linear.app/x/issue/\(id)", stateName: "\(type)", stateType: type,
            stateColor: "#e2e2e2", assigneeName: nil, teamKey: LinearIdentifier.teamKey(of: id)
        ))
    }

    private func stack(_ branches: [(name: String, number: Int?)], merged: Set<Int> = []) throws -> InfoPaneFacts.StackFacts {
        var entries: StackBranches = [:]
        var pulls: [String: PullRequest] = [:]
        var parent = "main"
        for (name, number) in branches {
            entries[name] = StackEntry(parent: parent, base: "1")
            if let number { pulls[name] = pull(number, state: merged.contains(number) ? .merged : .open) }
            parent = name
        }
        let snapshot = StackSnapshot(trunk: "main", current: branches[0].name, branches: entries, pushed: Set(pulls.keys))
        return try #require(InfoPaneFacts.stack(snapshot: snapshot, pullRequests: pulls, forge: .github))
    }

    private func work(
        _ issues: [LinkedLinearIssue],
        states: [String: LinearIssueFetchState] = [:],
        pinned: [PullRequestReference] = [],
        details: [Int: MentionCandidate.PullRequestEntry] = [:],
        checkouts: [SidebarLinkedWork.Checkout] = [],
        otherCheckouts: [SidebarLinkedWork.Checkout] = [],
        teamKeys: Set<String> = [],
        cap: Int = SidebarLinkedWork.cap
    ) -> SidebarLinkedWork.Result {
        SidebarLinkedWork.lines(
            issues: issues,
            states: { states[$0] },
            pinned: pinned,
            details: { details[$0.number].map { .pullRequest($0) } },
            checkouts: checkouts,
            otherCheckouts: otherCheckouts,
            teamKeys: teamKeys,
            cap: cap
        )
    }

    /// `P-1(#1 #2)` is an issue with chips, `^#3{P-1 P-2}` a pull request
    /// line with issue chips, `pin#4` a pinned line, `| ` a line of the stack
    /// and `+2` the overflow.
    private func outline(_ lines: [TaskRowDetails.Line]) -> [String] {
        lines.map { line in
            let indent = line.isInStack ? "| " : ""
            switch line {
            case .linearIssue(let id, _, let requests, _):
                return indent + id + (requests.isEmpty ? "" : "(\(requests.map(\.numberLabel).joined(separator: " ")))")
            case .linkedPullRequest(let item, let issues, _):
                return indent + "^" + item.numberLabel + (issues.isEmpty ? "" : "{\(issues.map(\.identifier).joined(separator: " "))}")
            case .pinnedPullRequest(let reference, _): return "pin" + reference.numberLabel
            case .linkOverflow(let count): return "+\(count)"
            default: return "?"
            }
        }
    }

    @Test func pullRequestsRideAsChipsOnTheirIssue() {
        let result = work(
            [linked("P-1"), linked("P-2")],
            pinned: [ref(2), ref(3)],
            details: [2: entry(2, branch: "p-1-more"), 3: entry(3, title: "P-2: Y")],
            checkouts: [checkout(number: 1, branch: "p-1-x")]
        )
        #expect(outline(result.lines) == ["P-1(#1 #2)", "P-2(#3)"])
        #expect(result.shownDirectories == ["/a"])
    }

    @Test func aPullRequestForNoIssueKeepsItsOwnLine() {
        let result = work(
            [linked("P-1")],
            pinned: [ref(4)],
            details: [4: entry(4, branch: "other")],
            checkouts: [checkout(number: 1, branch: "unrelated")]
        )
        #expect(outline(result.lines) == ["P-1", "pin#4"])
        // The checkout's own stays on its directory lines, under its branch.
        #expect(result.shownDirectories.isEmpty)
    }

    @Test func aPullRequestForSeveralIssuesFlipsAndTakesTheOthersWithIt() {
        let result = work(
            [linked("P-1"), linked("P-2"), linked("P-3")],
            pinned: [ref(5)],
            details: [5: entry(5, branch: "p-2-only")],
            checkouts: [checkout(number: 4, branch: "p-1-p-2-both")]
        )
        #expect(outline(result.lines) == ["^#4{P-1 P-2}", "^#5{P-2}", "P-3"])
        #expect(result.shownDirectories == ["/a"])
    }

    @Test func aStackGroupsItsPullRequestsWithFlippedRowsInside() throws {
        let stack = try stack([
            ("p-1-model", 1), ("p-1-view", 2), ("p-2-p-3-both", 3), ("cleanup", 4), ("p-4-docs", nil),
        ])
        let result = work(
            [linked("P-1"), linked("P-2"), linked("P-3"), linked("P-4"), linked("P-5")],
            checkouts: [checkout(number: 1, branch: "p-1-model", stack: stack)]
        )
        // Graph order is top first, but the checkout's own chip leads.
        // #4 is for no issue, so it folds into the graph's dots.
        #expect(outline(result.lines) == ["| P-4", "| ^#3{P-2 P-3}", "| P-1(#1 #2)", "P-5"])
        #expect(result.shownDirectories == ["/a"])
    }

    @Test func aStackWithOnePullRequestStillShowsItsPlace() throws {
        let stack = try stack([("p-1-model", 1), ("p-1-view", nil)])
        let result = work([linked("P-1")], checkouts: [checkout(number: 1, branch: "p-1-model", stack: stack)])
        #expect(outline(result.lines) == ["| P-1(#1)"])
    }

    @Test func anotherCheckoutsPullRequestKeepsTheStackOut() throws {
        let stack = try stack([("p-1-model", 1), ("p-1-view", 2)])
        let result = work(
            [linked("P-1")],
            checkouts: [checkout("/a", number: 1, branch: "p-1-model", stack: stack), checkout("/b", number: 9, branch: "p-1-other")]
        )
        #expect(outline(result.lines) == ["P-1(#1 #9)"])
        #expect(result.shownDirectories == ["/a", "/b"])
    }

    @Test func theCapCountsIssuesAndPullRequestsTogether() {
        let result = work(
            [linked("P-1", sources: [.agent]), linked("P-2", sources: [.agent])] + (3...5).map { linked("P-\($0)") },
            pinned: [ref(20)],
            details: [20: entry(20, branch: "other")]
        )
        // The pin and the user's issues keep their places; the agent's fold.
        #expect(outline(result.lines) == ["P-3", "P-4", "P-5", "pin#20", "+2"])
    }

    @Test func whatTheInfoPaneNeverFoldsComesBeforeTheRest() {
        let result = work(
            (1...4).map { linked("P-\($0)") },
            pinned: [ref(3), ref(20)],
            details: [3: entry(3, branch: "p-4-x"), 20: entry(20, branch: "other")],
            checkouts: [checkout(number: 1, branch: "p-3-x")]
        )
        #expect(outline(result.lines) == ["P-1", "P-3(#1)", "P-4(#3)", "pin#20", "+1"])
    }

    @Test func finishedIssuesFoldBeforeOpenOnes() {
        let done = Dictionary(uniqueKeysWithValues: (1...4).map { ("P-\($0)", issue("P-\($0)", .completed)) })
        let result = work(
            (1...4).map { linked("P-\($0)") } + [linked("P-5", sources: [.agent])],
            states: done.merging(["P-5": issue("P-5", .started)]) { $1 },
            pinned: (1...4).map(ref),
            details: Dictionary(uniqueKeysWithValues: (1...4).map { ($0, entry($0, branch: "p-\($0)-x", state: .merged)) })
        )
        #expect(outline(result.lines) == ["P-5", "P-1(#1)", "P-2(#2)", "P-3(#3)", "+1"])
    }

    @Test func aFinishedIssueWithAnOpenPullRequestIsOpenWork() {
        func kept(_ request: PullRequestState) -> [String] {
            outline(work(
                [linked("P-1"), linked("P-2", sources: [.agent])],
                states: ["P-1": issue("P-1", .canceled), "P-2": issue("P-2", .started)],
                pinned: [ref(1)],
                details: [1: entry(1, branch: "p-1-x", state: request)],
                cap: 1
            ).lines)
        }
        #expect(kept(.open) == ["P-1(#1)", "+1"])
        #expect(kept(.merged) == ["P-2", "+1"])
    }

    @Test func anIssueThatHasNotLoadedCountsAsOpen() {
        let result = work([linked("P-1"), linked("P-2")], states: ["P-1": issue("P-1", .duplicate)], cap: 1)
        #expect(outline(result.lines) == ["P-2", "+1"])
    }

    @Test func aPullRequestDecidesForItsOwnLine() {
        let result = work(
            [linked("P-1"), linked("P-2")],
            states: ["P-1": issue("P-1", .started), "P-2": issue("P-2", .started)],
            pinned: [ref(1), ref(2), ref(3), ref(4)],
            details: [
                1: entry(1, branch: "p-1-p-2-both", state: .merged),
                2: entry(2, branch: "other", state: .closed),
                3: entry(3, branch: "another"),
            ],
            cap: 2
        )
        #expect(outline(result.lines) == ["pin#3", "pin#4", "+2"], "#4 has not loaded, so it counts as open")
    }

    @Test func theCheckoutsOwnFinishedWorkKeepsItsPlace() throws {
        let stack = try stack([("p-1-a", 1), ("p-2-b", 2), ("p-3-c", 3), ("p-4-d", 4)], merged: [1, 2, 3])
        let result = work(
            (1...4).map { linked("P-\($0)") },
            states: Dictionary(uniqueKeysWithValues: (1...4).map { ("P-\($0)", issue("P-\($0)", $0 == 4 ? .started : .completed)) }),
            checkouts: [checkout(number: 1, branch: "p-1-a", stack: stack)],
            cap: 2
        )
        #expect(outline(result.lines) == ["| P-4(#4)", "| P-1(#1)"])
        #expect(result.lines[0].stackPlace?.edge?.isDotted == true)
    }

    @Test func linesFollowTheInfoPanesOrder() {
        let issues = (1...8).map { linked("P-\($0)") }
        let types: [LinearStateType] = [.completed, .started, .canceled, .unstarted, .completed, .started, .backlog]
        let states = Dictionary(uniqueKeysWithValues: types.enumerated().map { ("P-\($0 + 1)", issue("P-\($0 + 1)", $1)) })
        let details = [
            1: entry(1, branch: "p-1-x", state: .merged),
            2: entry(2, branch: "p-4-p-5-both"),
            3: entry(3, branch: "p-3-x"),
            4: entry(4, branch: "other", state: .merged),
            5: entry(5, branch: "another"),
        ]
        let pinned = (1...6).map(ref)
        let pane = InfoPaneLinkedWork(
            linear: InfoPaneFacts.LinearFacts(main: InfoPaneFacts.linearIssues(links: issues) { states[$0] }, mentioned: []),
            items: InfoPanePullRequestItem.items(branch: nil, linked: pinned.map {
                InfoPaneFacts.LinkedPullRequestFacts(reference: $0, role: .pinned, pullRequest: details[$0.number])
            })
        )
        let paneOrder = pane.rows(showsAll: true, expanded: []).compactMap { row -> String? in
            switch row {
            case .issue(let issue, _, _): issue.id
            case .flipped(let request, _): request.item.numberLabel
            case .pullRequest(let item, _, _): item.numberLabel
            default: nil
            }
        }
        let sidebarOrder = work(issues, states: states, pinned: pinned, details: details, cap: .max).lines.compactMap { line -> String? in
            switch line {
            case .linearIssue(let id, _, _, _): id
            case .linkedPullRequest(let item, _, _): item.numberLabel
            case .pinnedPullRequest(let reference, _): reference.numberLabel
            default: nil
            }
        }
        #expect(sidebarOrder == paneOrder)
        #expect(sidebarOrder == ["P-2", "P-6", "#2", "P-7", "P-1", "P-3", "P-8", "#5", "#6", "#4"])
    }

    @Test func anUnlinkedStackBranchFoldsBeforeALinkedOne() throws {
        let stack = try stack([("p-1-a", 1), ("tidy", 2), ("p-2-b", 3), ("p-3-c", 4), ("p-4-d", 5)])
        let result = work((1...4).map { linked("P-\($0)") }, checkouts: [checkout(number: 1, branch: "p-1-a", stack: stack)])
        // The dots stand for the hidden branch, so nothing counts it.
        #expect(outline(result.lines) == ["| P-4(#5)", "| P-3(#4)", "| P-2(#3)", "| P-1(#1)"])
        #expect(result.lines[2].stackPlace?.edge?.isDotted == true)
        #expect(result.lines[1].stackPlace?.edge?.isDotted == false)
    }

    @Test func anUnpushedBranchForNoIssueShowsOnlyAsDots() throws {
        let stack = try stack([("p-1-a", 1), ("wip", nil)])
        let result = work([linked("P-1")], checkouts: [checkout(number: 1, branch: "p-1-a", stack: stack)])
        #expect(outline(result.lines) == ["| P-1(#1)"])
        #expect(result.lines[0].stackPlace?.hasHiddenAbove == true)
    }

    @Test func drawnPullRequestsBringTheIssuesTheyName() throws {
        let stack = try stack([("p-7-root", 1), ("p-8-top", 2)])
        let result = work(
            [linked("P-1")],
            pinned: [ref(3)],
            details: [3: entry(3, title: "P-9: fix", branch: "fix")],
            checkouts: [checkout(number: 1, branch: "p-7-root", stack: stack)],
            teamKeys: ["P"]
        )
        #expect(outline(result.lines) == ["| P-8(#2)", "| P-7(#1)", "P-1", "P-9(#3)"])
        #expect(result.issueIDs == ["P-1", "P-7", "P-8", "P-9"])
    }

    @Test func anUnpushedStackBranchForSeveralIssuesStillShowsThem() throws {
        let stack = try stack([("p-1-model", 1), ("p-3-view", 2), ("p-1-p-2-docs", nil)])
        let result = work(
            [linked("P-1"), linked("P-2"), linked("P-3")],
            checkouts: [checkout(number: 1, branch: "p-1-model", stack: stack)]
        )
        #expect(outline(result.lines).contains("| P-2"))
    }

    @Test func aCheckoutsOwnPullRequestThatFoldsReturnsToItsDirectoryLine() {
        func lines(cap: Int) -> SidebarLinkedWork.Result {
            SidebarLinkedWork.lines(
                issues: [linked("P-1"), linked("P-2")],
                states: { _ in nil },
                pinned: [],
                details: { _ in nil },
                checkouts: [checkout(number: 1, branch: "p-2-x")],
                cap: cap
            )
        }
        #expect(outline(lines(cap: 1).lines) == ["P-2(#1)", "+1"])
        #expect(lines(cap: 1).shownDirectories == ["/a"])
        #expect(outline(lines(cap: 0).lines) == ["+2"])
        #expect(lines(cap: 0).shownDirectories.isEmpty)
    }

    @Test func aStackLeftOutNamesNoIssues() throws {
        let stack = try stack([("p-7-root", 1), ("p-8-top", 2)])
        let result = work(
            [linked("P-1")],
            checkouts: [checkout("/a", number: 1, branch: "p-7-root", stack: stack), checkout("/b", number: 9, branch: "other")],
            teamKeys: ["P"]
        )
        #expect(result.issueIDs == ["P-1", "P-7"])
    }

    @Test func aPinShownByAnotherCheckoutNamesNoIssue() {
        let result = work(
            [linked("P-1")],
            pinned: [ref(20)],
            details: [20: entry(20, branch: "p-20-x")],
            checkouts: [checkout("/a")],
            otherCheckouts: [checkout("/b", number: 20, branch: "p-20-x")],
            teamKeys: ["P"]
        )
        #expect(outline(result.lines) == ["P-1"])
    }

    @Test func aChildPairingNoCheckoutGetsNoIssueItsParentsBranchNames() {
        let result = work(
            [linked("P-1"), linked("P-9")],
            otherCheckouts: [checkout("/repo", number: 5, branch: "p-5-x")],
            teamKeys: ["P"]
        )
        #expect(outline(result.lines) == ["P-1", "P-9"])
    }

    @Test func aPinWaitsOnlyForALoadingCheckoutThatMayBeIt() {
        var loading = SidebarLinkedWork.Checkout(directory: "/b", branch: "b-work", isLoading: true)
        let pinned = [ref(4)]
        let details = [4: entry(4, branch: "other")]
        #expect(outline(work([], pinned: pinned, details: details, otherCheckouts: [loading]).lines) == ["pin#4"])
        loading.branch = "other"
        #expect(work([], pinned: pinned, details: details, otherCheckouts: [loading]).lines.isEmpty)
        loading.branch = nil
        #expect(work([], pinned: pinned, details: details, otherCheckouts: [loading]).lines.isEmpty)
    }

    @Test func aSoleTopLevelAgentBesideADetachedChildPairsItsOwnFolder() {
        let scopes = TaskRowDetails.checkoutScopes(directories: ["/a", "/b"], parents: [nil, 0], depths: [0, 0])
        #expect(scopes.task == nil)
        #expect(scopes.agents == ["/a", "/b"])
    }

    @Test func theCheckoutsOwnPullRequestIsTheFirstChip() throws {
        let stack = try stack([("p-1-a", 1), ("p-1-b", 2), ("p-1-c", 3)])
        let result = work([linked("P-1")], checkouts: [checkout(number: 1, branch: "p-1-a", stack: stack)])
        #expect(outline(result.lines) == ["| P-1(#1 #3 #2)"])
    }

    @Test func aChildInItsParentsFolderRepeatsNoIssueTheBranchNames() {
        let sets = [TaskRowDetails.LinkSet(issues: [linked("P-1")]), TaskRowDetails.LinkSet(issues: [linked("P-1")])]
        let placement = TaskRowDetails.linkPlacement(sets, parents: [nil, 0], depths: [0, 1])
        #expect(placement.agents[1].issues.isEmpty)
        let task = work(placement.task.issues, checkouts: [checkout("/repo", number: 1, branch: "p-2-fix")], teamKeys: ["P"])
        #expect(outline(task.lines) == ["P-1", "P-2(#1)"])
    }

    @Test func theCheckedOutChipLeadsBeforeItsPullRequestLoads() throws {
        let stack = try stack([("p-1-a", 1), ("p-1-b", 2), ("p-1-c", 3)])
        let result = work([linked("P-1")], checkouts: [checkout(branch: "p-1-a", stack: stack)])
        #expect(outline(result.lines) == ["| P-1(#1 #3 #2)"])
    }

    @Test func anIssueFoldedOffASharedBranchIsCounted() throws {
        let stack = try stack([("p-1-a", 1), ("p-2-p-3-wip", nil)])
        func lines(cap: Int) -> [TaskRowDetails.Line] {
            SidebarLinkedWork.lines(
                issues: (1...3).map { linked("P-\($0)") },
                states: { _ in nil },
                pinned: [],
                details: { _ in nil },
                checkouts: [checkout(number: 1, branch: "p-1-a", stack: stack)],
                cap: cap
            ).lines
        }
        #expect(outline(lines(cap: 3)) == ["| P-2", "| P-3", "| P-1(#1)"])
        #expect(lines(cap: 3).map { $0.stackPlace?.lane } == [1, 1, 1])
        #expect(outline(lines(cap: 2)) == ["| P-2", "| P-1(#1)", "+1"])
        #expect(outline(lines(cap: 1)) == ["| P-1(#1)"], "Dots stand for the hidden branch")
    }

    /// Each level's outline, the task's first, when the
    /// task's checkout has a pull request whose title names P-5.
    private func paired(_ issues: [[String]], parents: [Int?], depths: [Int] = [], ownFolders: [Int: Int] = [:]) -> [[String]] {
        let sets = issues.map { TaskRowDetails.LinkSet(issues: $0.map { linked($0) }) }
        let folder = SidebarLinkedWork.Checkout(
            directory: "/repo",
            pullRequest: InfoPaneFacts.PullRequestFacts(
                state: .pullRequest(pull(5, title: "P-5: Fix")), checkRollup: nil, forge: .github, headBranch: "fix"
            )
        )
        let paired = TaskRowDetails.pairedWork(
            TaskRowDetails.linkPlacement(sets, parents: parents, depths: depths), sets: sets, parents: parents
        ) { links, agent in
            var checkouts = agent == nil ? [folder] : []
            if let agent, let number = ownFolders[agent] { checkouts = [checkout("/own", number: number, branch: "p-5-own")] }
            return work(links.issues, checkouts: checkouts, teamKeys: ["P"])
        }
        return ([paired.task] + paired.agents).map { outline($0.lines) }
    }

    @Test func anIssueTheTasksPullRequestNamesShowsOnce() {
        #expect(paired([["P-5", "P-6"], []], parents: [nil, nil]) == [["P-5(#5)"], ["P-6"], []])
        #expect(paired([["P-1"], ["P-5"]], parents: [nil, 0]) == [["P-1", "P-5(#5)"], [], []])
        #expect(paired([["P-1"], ["P-1", "P-5"]], parents: [nil, 0]) == [["P-1", "P-5(#5)"], [], []])
        #expect(paired([["P-1"], [], ["P-5"]], parents: [nil, 0, 1]) == [["P-1", "P-5(#5)"], [], [], []])
    }

    @Test func aChildStillShowsTheIssueItsOwnPullRequestNames() {
        #expect(paired([[], ["P-5"]], parents: [nil, 0], ownFolders: [1: 9]) == [["P-5(#5)"], [], ["P-5(#9)"]])
    }

    @Test func onlyAStackMarksTheCheckedOutChip() throws {
        func chips(_ result: SidebarLinkedWork.Result) throws -> [Bool] {
            guard case .linearIssue(_, _, let requests, _) = try #require(result.lines.first) else {
                Issue.record("Expected an issue line")
                return []
            }
            return requests.map(\.isCurrent)
        }
        let alone = work(
            [linked("P-1")],
            pinned: [ref(2)],
            details: [2: entry(2, branch: "p-1-more")],
            checkouts: [checkout(number: 1, branch: "p-1-x")]
        )
        #expect(try chips(alone) == [false, false])
        let stack = try stack([("p-1-a", 1), ("p-1-b", 2)])
        let stacked = work([linked("P-1")], checkouts: [checkout(number: 1, branch: "p-1-a", stack: stack)])
        #expect(try chips(stacked) == [true, false])
        #expect(stacked.lines[0].stackPlace?.isCurrent == false, "The chip marks it")
    }

    @Test func aCheckedOutBranchWithoutAChipMarksItsLine() throws {
        let unlinked = try stack([("tidy", 1), ("p-1-b", 2)])
        let own = work([linked("P-1")], checkouts: [checkout(number: 1, branch: "tidy", stack: unlinked)])
        #expect(outline(own.lines) == ["| P-1(#2)", "| ^#1"])
        #expect(own.lines.map { $0.stackPlace?.isCurrent } == [false, true])

        let unpushed = try stack([("p-1-a", nil), ("p-2-b", 2)])
        let issue = work([linked("P-1"), linked("P-2")], checkouts: [checkout(branch: "p-1-a", stack: unpushed)])
        #expect(outline(issue.lines) == ["| P-2(#2)", "| P-1"])
        #expect(issue.lines.map { $0.stackPlace?.isCurrent } == [false, true])
        #expect(TaskRowDetails.accessibilityText(issue.lines[1])?.contains("in a stack, checked out") == true)
    }

    @Test func aRunOfLinkedLinesReservesTheForgeMarkTogether() {
        let result = work(
            [linked("P-1"), linked("P-2")],
            checkouts: [checkout(number: 1, branch: "p-2-x")]
        )
        #expect(TaskRowDetails.reservesForgeMark([.project("a")] + result.lines) == [false, true, true])
        #expect(TaskRowDetails.reservesForgeMark(work([linked("P-1")]).lines) == [false])
    }

    @Test func anIdentifierIsDimOnlyAfterATitle() {
        let current = LinkedLineLook(stack: SidebarStackPlace(isCurrent: true))
        for look in [LinkedLineLook(), current] {
            #expect(look.referenceEmphasis(hasTitle: true) == .subtle)
        }
        #expect(LinkedLineLook().referenceEmphasis(hasTitle: false) == .secondary)
        #expect(current.referenceEmphasis(hasTitle: false) == .primary)
    }

    @Test func theForgeLeadsAPullRequestOnlyOutsideAStack() throws {
        let gitHub = LinkedLineLook.RequestLead(forge: .github)
        let pinned = try #require(work([], pinned: [ref(9)]).lines.first)
        #expect(TaskRowDetails.requestLead(pinned) == gitHub)
        #expect(TaskRowDetails.forgeMark(pinned) == nil)
        let directory = TaskRowDetails.Line.pullRequest(directory: "/a", state: .pullRequest(pull(1)))
        #expect(TaskRowDetails.requestLead(directory) == gitHub)
        #expect(TaskRowDetails.requestLead(directory, forgeForDirectory: { _ in .gitlab }) == LinkedLineLook.RequestLead(forge: .gitlab))
        let stacked = try work([], checkouts: [checkout(number: 1, branch: "b", stack: stack([("a", 2), ("b", 1)]))]).lines
        #expect(!stacked.isEmpty)
        #expect(stacked.allSatisfy { TaskRowDetails.requestLead($0) == nil && TaskRowDetails.forgeMark($0) == nil })
    }

    @Test func theTaskPairsTheFolderEveryTopLevelAgentShares() {
        let scopes = TaskRowDetails.checkoutScopes(directories: ["/a", "/a", "/a"], parents: [nil, nil, 0])
        #expect(scopes.task == "/a")
        #expect(scopes.agents == [nil, nil, nil])
    }

    @Test func eachAgentPairsItsOwnFolderWhenTheyDiffer() {
        let scopes = TaskRowDetails.checkoutScopes(directories: ["/a", "/b", "/b", "/c"], parents: [nil, nil, 1, 1])
        #expect(scopes.task == nil)
        #expect(scopes.agents == ["/a", "/b", nil, "/c"])
    }

    @Test func aChildInItsParentsFolderDropsTheLineItsParentShowsInLinks() {
        let inLinks = TaskRowDetails.pullRequestInLinks(
            directories: ["/a", "/b", "/b", "/c"],
            parents: [nil, nil, 1, 1],
            task: [],
            agents: [[], ["/b"], [], []]
        )
        #expect(inLinks == [false, true, true, false])
    }

    @Test func theTasksLinksTakeEveryAgentsLineInThatFolder() {
        let inLinks = TaskRowDetails.pullRequestInLinks(
            directories: ["/a", "/a", nil],
            parents: [nil, nil, nil],
            task: ["/a"],
            agents: [[], [], []]
        )
        #expect(inLinks == [true, true, false])
    }

    @Test func aPullRequestShownInLinksTakesNoDirectoryLine() {
        let state = PullRequestFetchState.pullRequest(pull(1))
        let group = TaskRowDetails.DirectoryGroup(directory: "/a", branch: "x", pullRequest: state, pullRequestInLinks: true)
        #expect(TaskRowDetails.lines(for: group) == [.project("a"), .branch("x")])
    }

    @Test func aLinkedPullRequestLineSpeaksItsStatusOnce() throws {
        let request = PullRequest(
            number: 4, state: .open, isDraft: false, url: ref(4).url, title: "T",
            reviewDecision: .changesRequested, checkContexts: [CheckContext(name: "build", status: "FAILURE")]
        )
        let checkout = SidebarLinkedWork.Checkout(
            directory: "/a",
            pullRequest: InfoPaneFacts.PullRequestFacts(
                state: .pullRequest(request), checkRollup: .failure, forge: .github, headBranch: "p-1-p-2"
            ),
            stack: nil
        )
        let line = try #require(work([linked("P-1"), linked("P-2")], checkouts: [checkout]).lines.first)
        #expect(TaskRowDetails.accessibilityText(line) == "Pull request 4, T, checks fail changes requested, for P-1 and P-2")
    }

    @Test func linkedPullRequestLinesHaveDistinctWipeKeysAndText() throws {
        let result = work([linked("P-1"), linked("P-2")], checkouts: [checkout(number: 4, branch: "p-1-p-2")])
        let line = try #require(result.lines.first)
        #expect(TaskRowDetails.accessibilityText(line) == "Pull request 4, T, open, for P-1 and P-2")
        #expect(TaskRowDetails.wipeKeys(result.lines) == ["request directory:/a"])
    }
}
