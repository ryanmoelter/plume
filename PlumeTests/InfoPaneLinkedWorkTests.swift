import Foundation
import SwiftUI
import Testing
@testable import Plume

@MainActor
struct InfoPaneLinkedWorkTests {
    private func issue(_ id: String, _ role: LinearLinkRole = .working) -> InfoPaneFacts.LinearIssueFacts {
        .init(identifier: id, role: role)
    }

    private func item(
        _ number: Int,
        _ role: InfoPanePullRequestItem.Role = .pinned,
        branch: String? = nil,
        title: String = "T"
    ) -> InfoPanePullRequestItem {
        let reference = PullRequestReference(owner: "a", repo: "b", number: number)
        let entry = MentionCandidate.PullRequestEntry(
            number: number, title: title, url: reference.url, state: .open, isDraft: false, updatedAt: nil
        )
        return InfoPanePullRequestItem(
            id: role == .branch ? "branch" : reference.id,
            role: role,
            number: number,
            summary: PullRequestSummary(entry),
            url: URL(string: reference.url),
            reference: role == .branch ? nil : reference,
            forge: .github,
            placeholderTitle: "a/b",
            headBranch: branch
        )
    }

    private func work(
        _ main: [InfoPaneFacts.LinearIssueFacts],
        mentioned: [InfoPaneFacts.LinearIssueFacts] = [],
        _ items: [InfoPanePullRequestItem] = [],
        stack: InfoPaneFacts.StackFacts? = nil
    ) -> InfoPaneLinkedWork {
        InfoPaneLinkedWork(linear: .init(main: main, mentioned: mentioned), items: items, stack: stack)
    }

    private static let everyIssue = Set((1...9).map { "P-\($0)" })

    /// `#1>` marks a nested pull request, `(#1 #2)` a row of chips, `^#1` a
    /// flipped pull request, `{P-1 P-2}` its issue chips and `P-1<` an issue
    /// nested under it.
    private func outline(_ rows: [InfoPaneLinkedWork.Row]) -> [String] {
        rows.map { row in
            switch row {
            case .issue(let issue, let isLingering, _): issue.id + (isLingering ? "?" : "")
            case .chips(let issue): "(\(issue.pullRequests.map(\.numberLabel).joined(separator: " ")))"
            case .pullRequest(let item, let issueID, _): item.numberLabel + (issueID == nil ? "" : ">")
            case .flipped(let request, _): "^" + request.item.numberLabel
            case .issueChips(let request): "{\(request.issues.map(\.id).joined(separator: " "))}"
            case .flippedIssue(let issue, _, _): issue.id + "<"
            case .capToggle(let cap): cap.toggleTitle ?? ""
            }
        }
    }

    private func flippedRequests(_ rows: [InfoPaneLinkedWork.Row]) -> [InfoPaneLinkedWork.FlippedRequest] {
        rows.compactMap { if case .flipped(let request, _) = $0 { request } else { nil } }
    }

    private func outline(_ work: InfoPaneLinkedWork, showsAll: Bool = false) -> [String] {
        outline(work.rows(showsAll: showsAll, expanded: Self.everyIssue))
    }

    private func stack(_ branches: [(name: String, number: Int)]) throws -> InfoPaneFacts.StackFacts {
        var entries: StackBranches = [:]
        var pulls: [String: PullRequest] = [:]
        var parent = "main"
        for (name, number) in branches {
            entries[name] = StackEntry(parent: parent, base: "1")
            pulls[name] = PullRequest(
                number: number, state: .open, isDraft: false, url: "https://github.com/a/b/pull/\(number)", title: "T"
            )
            parent = name
        }
        let snapshot = StackSnapshot(
            trunk: "main", current: branches[0].name, branches: entries, pushed: Set(branches.map(\.name))
        )
        return try #require(InfoPaneFacts.stack(snapshot: snapshot, pullRequests: pulls, forge: .github))
    }

    @Test func pullRequestsNestUnderTheirIssueAndTheRestFollow() {
        let work = work(
            [issue("P-1"), issue("P-2")],
            [item(10, .branch, branch: "p-2-x"), item(11, title: "P-2: Y"), item(12, branch: "other")]
        )
        #expect(outline(work) == ["P-1", "P-2", "#10>", "#11>", "#12"])
        #expect(work.working.map(\.forge) == [nil, .github])
        #expect(work.headerCount == 3)
    }

    @Test func aPullRequestForTwoIssuesFlipsAboveThem() {
        let work = work([issue("P-1"), issue("P-2")], [item(10, branch: "p-2", title: "P-1 and P-2")])
        #expect(outline(work) == ["^#10", "{P-2 P-1}"])
        #expect(work.working.isEmpty)
        #expect(work.headerCount == 1)
    }

    @Test func anotherPullRequestForAFlippedIssueFlipsWithIt() {
        let work = work(
            [issue("P-1"), issue("P-2"), issue("P-3")],
            [item(10, branch: "p-1-p-2"), item(11, branch: "p-2-retry"), item(12, branch: "p-3")]
        )
        #expect(outline(work) == ["^#10", "{P-1 P-2}", "^#11", "{P-2}", "P-3", "#12>"])
        #expect(work.headerCount == 3)
    }

    @Test func aFlippedGroupSitsWhereItsFirstIssueWas() {
        let work = work([issue("P-3"), issue("P-1"), issue("P-4"), issue("P-2")], [item(10, branch: "p-2-p-1")])
        #expect(outline(work) == ["P-3", "^#10", "{P-2 P-1}", "P-4"])
    }

    @Test func anExpandedFlippedPullRequestShowsItsIssuesUnderIt() throws {
        let work = work([issue("P-1"), issue("P-2")], [item(10, branch: "p-1-p-2"), item(11, branch: "p-2")])
        let keys = Set(flippedRequests(work.rows(showsAll: false, expanded: [])).map(\.expansionKey))
        let rows = work.rows(showsAll: false, expanded: keys)
        #expect(outline(rows) == ["^#10", "P-1<", "P-2<", "^#11", "P-2<"])
        let nested = rows.compactMap { row -> String? in
            guard case .flippedIssue(let issue, let request, let isLast) = row else { return nil }
            return "\(request.item.numberLabel) \(issue.id) \(issue.otherRequests) \(isLast)"
        }
        #expect(nested == ["#10 P-1 [] false", "#10 P-2 [\"#11\"] true", "#11 P-2 [\"#10\"] true"])
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test func mentionedPullRequestsFlipAmongMentionedIssues() {
        let work = work([], mentioned: [issue("P-1", .mentioned), issue("P-2", .mentioned)], [item(10, .mentioned, branch: "p-1-p-2")])
        #expect(outline(work.mentionedRows(expanded: [])) == ["^#10", "{P-1 P-2}"])
        #expect(work.mentionedCount == 2)
    }

    @Test func aPinNeverNestsUnderAMentionedIssue() {
        let work = work([issue("P-3", .mentioned)], mentioned: [issue("P-1", .mentioned)], [
            item(10, branch: "p-1"), item(11, branch: "p-3"),
            item(12, .mentioned, branch: "p-1"), item(13, .mentioned, branch: "p-3"), item(14, .mentioned),
        ])
        #expect(outline(work) == ["P-3?", "#13>", "#10", "#11"])
        #expect(outline(work.mentionedRows(expanded: Self.everyIssue)) == ["P-1", "#12>", "#14"])
        #expect(work.mentionedCount == 2)
        #expect(work.headerCount == 2)
    }

    @Test func aMentionedPullRequestNestsUnderAWorkingIssueFirst() {
        let work = work([issue("P-1")], mentioned: [issue("P-2", .mentioned)], [item(10, .mentioned, branch: "p-2-p-1")])
        #expect(outline(work) == ["P-1", "#10>"])
        #expect(outline(work.mentionedRows(expanded: Self.everyIssue)) == ["P-2"])
        #expect(work.headerCount == 1)
    }

    @Test func theCapKeepsTheBranchsPullRequestInView() {
        let issues = (1...9).map { issue("P-\($0)") }
        let work = work(issues, [item(10, .branch, branch: "p-8")])
        #expect(outline(work) == ["P-1", "P-2", "P-3", "P-4", "P-5", "P-8", "#10>", "Show 3 more"])
        #expect(outline(work, showsAll: true).suffix(3) == ["#10>", "P-9", "Show fewer"])
        #expect(!outline(self.work(Array(issues.prefix(6)))).contains { $0.hasPrefix("Show") })
    }

    @Test func theCapNeverHidesAPinnedPullRequest() {
        let issues = (1...9).map { issue("P-\($0)") }
        let rows = outline(work(issues, [item(10, branch: "p-7"), item(11, branch: "p-9"), item(12, .mentioned, branch: "p-8")]))
        #expect(rows == ["P-1", "P-2", "P-3", "P-4", "P-7", "#10>", "P-9", "#11>", "Show 3 more"])
    }

    @Test func theCapFoldsTheUsersIssuesLast() {
        var issues = (1...9).map { issue("P-\($0)") }
        issues[6].sources = [.manual]
        issues[8].sources = [.branch]
        #expect(outline(work(issues)) == ["P-1", "P-2", "P-3", "P-4", "P-7", "P-9", "Show 3 more"])
        for index in issues.indices { issues[index].sources = [.manual] }
        #expect(outline(work(issues)).last == "Show 3 more")
    }

    @Test func aStalePullRequestKeepsItsOwnBranchsIssue() {
        let pullRequest = PullRequest(number: 10, state: .open, isDraft: false, url: "https://github.com/a/b/pull/10", title: "T")
        let branch = InfoPaneFacts.PullRequestFacts(state: .pullRequest(pullRequest), checkRollup: nil, forge: .github, headBranch: "p-1-x")
        let items = InfoPanePullRequestItem.items(branch: branch, linked: [])
        #expect(outline(work([issue("P-2"), issue("P-1")], items)) == ["P-2", "P-1", "#10>"])
    }

    @Test func placementTellsAMentionedRowFromAWorkingOne() {
        let mentioned = work([issue("P-1")], mentioned: [issue("P-2", .mentioned)])
        let pinned = work([issue("P-1"), issue("P-2")])
        #expect(mentioned.placement != pinned.placement)
        #expect(work([issue("P-1")], [item(1)]).placement != work([issue("P-1")], [item(1, branch: "p-1")]).placement)
        #expect(work([issue("P-1")], [item(1)]).placement == work([issue("P-1")], [item(1, title: "Other")]).placement)
    }

    @Test func pullRequestsAreChipsUntilTheirIssueExpands() {
        let work = work([issue("P-1"), issue("P-2"), issue("P-3")], [item(10, branch: "p-1"), item(11, branch: "p-1"), item(12, branch: "p-2")])
        #expect(outline(work.rows(showsAll: false, expanded: ["P-2"])) == ["P-1", "(#10 #11)", "P-2", "#12>", "P-3"])
    }

    @Test func anIssueWithABranchInTheStackShowsThereInstead() throws {
        let stack = try stack([("p-1-base", 20), ("top", 21)])
        let work = work([issue("P-1"), issue("P-2")], [item(20, .branch, branch: "p-1-base"), item(22, branch: "p-1-docs")], stack: stack)
        #expect(outline(work) == ["P-2"])
        #expect(work.stackIssueIDs == ["p-1-base": "P-1"])
        #expect(work.stackIssues["P-1"]?.forge == .github)
        #expect(work.stackIssues["P-1"]?.pullRequests.map(\.number) == [22])
        #expect(work.branchItem?.number == 20)
        #expect(work.headerCount == 3)
    }

    @Test func aStackBranchForTwoIssuesFlipsInTheStack() throws {
        let stack = try stack([("p-1-and-p-2", 20)])
        let work = work([issue("P-1"), issue("P-2")], stack: stack)
        #expect(work.stackIssueIDs.isEmpty)
        #expect(work.stackFlipped.mapValues { $0.map(\.id) } == ["p-1-and-p-2": ["P-1", "P-2"]])
        #expect(outline(work).isEmpty)
        #expect(work.isOnlyStack)
        #expect(work.headerCount == 1)
    }

    @Test func theStackFlipsOnlyTheGroupsThatNameSeveralIssues() throws {
        let stack = try stack([("p-1-p-2", 20), ("p-2-more", 21), ("p-3-c", 22), ("top", 23)])
        let work = work([issue("P-1"), issue("P-2"), issue("P-3")], [item(24, branch: "p-1-docs")], stack: stack)
        #expect(work.stackFlipped.mapValues { $0.map(\.id) } == ["p-1-p-2": ["P-1", "P-2"], "p-2-more": ["P-2"]])
        #expect(work.stackFlipped["p-2-more"]?.first?.otherRequests == ["#20"])
        #expect(work.stackIssueIDs == ["p-3-c": "P-3"])
        // The flipped issue's pull request outside the stack flips in the list.
        #expect(outline(work) == ["^#24", "{P-1}"])
        #expect(work.headerCount == 5)
    }

    @Test func otherWorkGetsASubsectionOnlyBesideAStack() throws {
        let stack = try stack([("p-1-base", 20)])
        #expect(work([issue("P-1"), issue("P-2")], stack: stack).showsOtherGroup)
        #expect(work([issue("P-1")], [item(23, branch: "other")], stack: stack).showsOtherGroup)
        #expect(!work([issue("P-1")], [item(23, .mentioned, branch: "other")], stack: stack).showsOtherGroup)
        #expect(!work([issue("P-1")], stack: stack).showsOtherGroup)
        #expect(!work([issue("P-1"), issue("P-2")]).showsOtherGroup)
        #expect(work([issue("P-1"), issue("P-2"), issue("P-3")], [item(24, branch: "p-2-p-3"), item(25)], stack: stack).otherCount == 2)
    }

    @Test func aStackAloneNamesTheSection() throws {
        let stack = try stack([("p-1-base", 20), ("top", 21)])
        #expect(work([issue("P-1")], [item(22, branch: "p-1-docs")], stack: stack).isOnlyStack)
        #expect(!work([issue("P-1"), issue("P-2")], stack: stack).isOnlyStack)
        #expect(!work([issue("P-1")], [item(23, branch: "other")], stack: stack).isOnlyStack)
        #expect(!work([issue("P-1")], [item(23, .mentioned, branch: "other")], stack: stack).isOnlyStack)
        #expect(!work([issue("P-1")]).isOnlyStack)
    }

    @Test func onlyAnExpandedIssuesLastRequestIsMarkedLast() {
        let work = work([issue("P-1")], [item(20, branch: "p-1-a"), item(21, branch: "p-1-b"), item(22, branch: "other")])
        let last = work.rows(showsAll: false, expanded: ["P-1"]).compactMap { row -> Int? in
            if case .pullRequest(let item, _, isLast: true) = row { item.number } else { nil }
        }
        #expect(last == [21])
    }

    @Test func aPinInTheStackShowsOnlyThere() throws {
        let stack = try stack([("base", 20), ("top", 21)])
        let work = work([issue("P-1")], [item(21)], stack: stack)
        #expect(outline(work) == ["P-1"])
        #expect(work.stackPins.map(\.number) == [21])
        #expect(work.headerCount == 3)
    }

    @Test func nothingIsEmptyAndCountsNothing() {
        #expect(work([]).isEmpty)
        #expect(work([]).headerCount == nil)
        #expect(!work([], mentioned: [issue("P-1", .mentioned)]).isEmpty)
        #expect(work([], mentioned: [issue("P-1", .mentioned)]).headerCount == nil)
    }

    @Test func theBranchLineShowsOnlyWhenTheBranchIsKnown() throws {
        #expect(PullRequestDetailLines.lines(status: "#10 · Open", branch: "p-1-x") == ["#10 · Open", "p-1-x"])
        #expect(PullRequestDetailLines.lines(status: "#10 · Open", branch: nil) == ["#10 · Open"])
        #expect(PullRequestDetailLines.lines(status: "#10 · Open", branch: "") == ["#10 · Open"])
        let row = try #require(try stack([("p-1-x", 20)]).rows.first)
        #expect(PullRequestDetailLines.lines(for: row)?.last == "p-1-x")
    }

    @Test func aStackBranchShowsItsChecksUnlessItsChecksHaveARow() throws {
        let stack = try stack([("current", 20), ("other", 21)])
        var rows = stack.rows
        for index in rows.indices {
            rows[index].pullRequest = PullRequest(
                number: 20 + index, state: .open, isDraft: false, checkContexts: [CheckContext(name: "build", status: "SUCCESS")]
            )
        }
        let current = try #require(rows.first { $0.isCurrent })
        let other = try #require(rows.first { !$0.isCurrent })
        #expect(PullRequestDetailLines.checksGlyph(for: current, ignoredChecks: []) == nil)
        #expect(PullRequestDetailLines.checksGlyph(for: other, ignoredChecks: [])?.label == "checks pass")
    }

    @Test func checksLineUpWithChipsUntilTheyExpand() {
        let chips = InfoPaneLayout.iconColumnWidth + InfoPaneLayout.columnSpacing
        #expect(InfoPaneLayout.checksIndent(aboveChips: true) == chips)
        #expect(InfoPaneLayout.checksIndent(aboveChips: false) == InfoPaneLayout.nestedIndent)
    }

    @Test func onlyALinkedPullRequestBlocksUnpinningFromTheMenu() {
        func unpinEnabled(_ sources: Set<LinearLinkSource>) -> Bool? {
            var facts = issue("P-1")
            facts.sources = sources
            for case let .action(_, id, isEnabled, _) in IssueRow.menuEntries(issue: facts, showsBubble: false, actions: .none, openIssueTab: nil, openSettings: EnvironmentValues().openSettings)
            where id == AccessibilityID.infoPaneLinearUnlinkButton {
                return isEnabled
            }
            return nil
        }
        #expect(unpinEnabled([.manual]) == true)
        #expect(unpinEnabled([.manual, .pullRequest]) == false)
    }

    @Test func theIssueMenuOffersTheSettingOnlyWithTheLabOn() {
        func ids(labEnabled: Bool) -> [String] {
            IssueRow.menuEntries(
                issue: issue("P-1"), showsBubble: false, actions: .none, openIssueTab: nil,
                openSettings: EnvironmentValues().openSettings, labEnabled: labEnabled
            ).compactMap { if case let .action(_, id, _, _) = $0 { id } else { nil } }
        }
        let setting = AccessibilityID.infoPaneLinearAlwaysOpenInButton
        #expect(!ids(labEnabled: false).contains(setting))
        let shown = ids(labEnabled: true)
        #expect(shown.firstIndex(of: setting) == shown.firstIndex(of: AccessibilityID.infoPaneLinearCopyLinkButton).map { $0 + 1 })
    }
}
