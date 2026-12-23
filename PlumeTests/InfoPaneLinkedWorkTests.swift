import Foundation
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

    /// `#1>` marks a nested pull request, `(#1 #2)` a row of chips.
    private func outline(_ rows: [InfoPaneLinkedWork.Row]) -> [String] {
        rows.map { row in
            switch row {
            case .issue(let issue, let isLingering, _): issue.id + (isLingering ? "?" : "")
            case .chips(let issue): "(\(issue.pullRequests.map(\.numberLabel).joined(separator: " ")))"
            case .pullRequest(let item, let issueID, _): item.numberLabel + (issueID == nil ? "" : ">")
            case .capToggle(let cap): cap.toggleTitle ?? ""
            }
        }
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

    @Test func aPullRequestForTwoIssuesNestsOnceAndIsNamedOnTheOther() {
        let work = work([issue("P-1"), issue("P-2")], [item(10, branch: "p-2", title: "P-1 and P-2")])
        #expect(outline(work) == ["P-1", "P-2", "#10>"])
        #expect(work.working[0].otherRequests == ["#10"])
        #expect(work.working[1].otherRequests.isEmpty)
        #expect(work.headerCount == 2)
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

    @Test func aStackBranchForTwoIssuesIsNamedOnTheSecond() throws {
        let stack = try stack([("p-1-and-p-2", 20)])
        let work = work([issue("P-1"), issue("P-2")], stack: stack)
        #expect(work.stackIssueIDs.values.sorted() == ["P-1"])
        #expect(outline(work) == ["P-2"])
        #expect(work.working[0].otherRequests == ["#20"])
        #expect(work.headerCount == 2)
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
}
