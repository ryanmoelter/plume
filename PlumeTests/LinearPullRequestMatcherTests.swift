import Testing
@testable import Plume

struct LinearPullRequestMatcherTests {
    private func issues(_ branch: String?, _ title: String?, _ among: Set<String> = ["PLUME-1", "PLUME-2", "APP-9"]) -> [String] {
        LinearPullRequestMatcher.issues(branch: branch, title: title, among: among)
    }

    @Test func findsTheIssueInTheBranchOrTheTitle() {
        #expect(issues("ada/plume-1-sync", "Sync") == ["PLUME-1"])
        #expect(issues("sync", "[PLUME-2] Sync") == ["PLUME-2"])
        #expect(issues(nil, "Sync (app-9)") == ["APP-9"])
    }

    @Test func theBranchOutranksTheTitle() {
        #expect(issues("plume-2-sync", "PLUME-1 and PLUME-2") == ["PLUME-2", "PLUME-1"])
    }

    @Test func onlyIssuesInViewMatch() {
        #expect(issues("plume-3-sync", "Decode UTF-8").isEmpty)
        #expect(issues("plume-1", nil, []).isEmpty)
        #expect(issues("plume-12-sync", nil) == [])
        #expect(issues(nil, nil).isEmpty)
    }

    private func link(_ id: String, _ role: LinearLinkRole, _ sources: Set<LinearLinkSource>) -> LinkedLinearIssue {
        LinkedLinearIssue(identifier: id, role: role, sources: sources, subagents: [], touchedByMainAgent: false)
    }

    @Test func aShownRequestBringsItsIssue() {
        let links = LinearPullRequestMatcher.adding([
            .init(branch: "ada/plume-1-sync", title: "Decode UTF-8"),
            .init(branch: "plume-2", title: nil, isMentioned: true),
        ], to: [], teamKeys: ["PLUME"])
        #expect(links == [link("PLUME-1", .working, [.pullRequest]), link("PLUME-2", .mentioned, [.pullRequest])])
    }

    @Test func aShownRequestOverridesAnUnlinkedIssue() {
        let links = LinearPullRequestMatcher.adding(
            [.init(branch: "plume-1", title: nil)],
            to: [link("PLUME-1", .mentioned, [.unlinked])],
            teamKeys: ["PLUME"]
        )
        #expect(links == [link("PLUME-1", .working, [.unlinked, .pullRequest])])
    }

    @Test func aMentionedRequestNeverDemotesAnIssue() {
        let links = LinearPullRequestMatcher.adding(
            [.init(branch: "plume-1", title: nil, isMentioned: true)],
            to: [link("PLUME-1", .working, [.manual])],
            teamKeys: ["PLUME"]
        )
        #expect(links.map(\.role) == [.working])
    }

    @Test func aMentionedRequestLeavesAPinnedIssueUnpinnable() {
        let links = LinearPullRequestMatcher.adding(
            [.init(branch: "plume-1", title: nil, isMentioned: true)],
            to: [link("PLUME-1", .working, [.manual])],
            teamKeys: ["PLUME"]
        )
        #expect(links == [link("PLUME-1", .working, [.manual])])
    }

    @Test func aLinkedRequestKeepsAPinnedIssuePinned() {
        let links = LinearPullRequestMatcher.adding(
            [.init(branch: "plume-1", title: nil)],
            to: [link("PLUME-1", .working, [.manual])],
            teamKeys: ["PLUME"]
        )
        #expect(links == [link("PLUME-1", .working, [.manual, .pullRequest])])
    }
}
