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
}
