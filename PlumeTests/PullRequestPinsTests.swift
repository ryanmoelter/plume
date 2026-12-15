import Foundation
import SwiftData
import Testing
@testable import Plume

struct PullRequestPinsTests {
    private func ref(_ number: Int) -> PullRequestReference {
        PullRequestReference(owner: "a", repo: "b", number: number)
    }

    @Test func parsesAURLAndTheShorthand() {
        #expect(PullRequestReference.parse("https://github.com/Owner/Repo/pull/12/files")
            == PullRequestReference(owner: "owner", repo: "repo", number: 12))
        #expect(PullRequestReference.parse("  owner/my.repo#7 ")
            == PullRequestReference(owner: "owner", repo: "my.repo", number: 7))
    }

    @Test func parsesAQueryStringFragmentAndUppercaseShorthand() {
        let expected = PullRequestReference(owner: "owner", repo: "repo", number: 12)
        #expect(PullRequestReference.parse("https://github.com/owner/repo/pull/12?diff=split") == expected)
        #expect(PullRequestReference.parse("https://github.com/owner/repo/pull/12#discussion_r1") == expected)
        #expect(PullRequestReference.parse("github.com/owner/repo/pull/12") == expected)
        #expect(PullRequestReference.parse("OWNER/REPO#12") == expected)
    }

    @Test func nestedGitLabReferenceSurvivesPinningAndAppearsInTranscriptOrder() throws {
        let mr = try #require(PullRequestReference.parse("group/sub/project!3"))
        #expect(mr.url == "https://gitlab.com/group/sub/project/-/merge_requests/3")
        #expect(PullRequestReference.parse(mr.url + "/diffs") == mr)
        #expect(mr.numberLabel == "!3")
        #expect(ConversationReferenceScanner.references(in: "\(ref(1).url) \(mr.url) \(mr.url)").pullRequests == [ref(1), mr])
        let links = TaskIntegrations(pullRequests: .init(pinned: [mr, ref(1)]))
        #expect(TaskIntegrations.decode(links.encoded()) == links)
        let url = try #require(URL(string: mr.url))
        let target = try #require(ReferenceTarget.classify(url, base: nil))
        #expect(target.canonicalLabel == "!3")
    }

    @Test func selfManagedLinksKeepHostAndPortInPinsChipsAndTranscripts() throws {
        let address = "https://code.example:8443/group/team/app/-/merge_requests/19"
        let reference = try #require(PullRequestReference.parse(address))
        #expect(reference.url == address)
        #expect(reference.forge == .gitlab)
        #expect(ConversationReferenceScanner.references(in: "See [!19](\(address)/diffs)").pullRequests == [reference])
        let url = try #require(URL(string: address))
        #expect(ReferenceTarget.classify(url, base: nil) == .pullRequest(owner: "group/team", repo: "app", number: 19, host: "code.example:8443"))
        let integrations = TaskIntegrations(pullRequests: .init(pinned: [reference]))
        #expect(TaskIntegrations.decode(integrations.encoded()) == integrations)
    }

    @Test func httpPinsPreserveTheirOpeningURLAndShareLookupIdentity() throws {
        let address = "http://code.example:8080/group/app/-/merge_requests/19"
        let http = try #require(PullRequestReference.parse(address))
        let https = try #require(PullRequestReference.parse(address.replacingOccurrences(of: "http:", with: "https:")))
        #expect(http.url == address)
        #expect(ConversationReferenceScanner.references(in: "[!19](\(address))").pullRequests.first?.url == address)
        #expect(http.id == https.id)
        #expect(Set([http, https]).count == 1)
        let integrations = TaskIntegrations(pullRequests: .init(pinned: [http]))
        #expect(TaskIntegrations.decode(integrations.encoded()).pullRequests?.pinned.first?.url == address)
        let old = Data(#"{"owner":"group","repo":"app","number":19,"host":"code.example:8080"}"#.utf8)
        #expect(try JSONDecoder().decode(PullRequestReference.self, from: old).url == https.url)
    }

    @Test func rejectsWhatIsNotAPullRequest() {
        for text in [
            "", "#12", "owner/repo", "owner/repo#0", "https://github.com/a/b/issues/3", "PLUME-12",
            "https://github.com/a/b/pull/0",
            "https://notgithub.com/a/b/pull/3",
            "https://github.example.com/a/b/pull/3",
            "see https://github.com/a/b/pull/3 for details",
            "https://github.com/a/b/pull/3 and more",
        ] {
            #expect(PullRequestReference.parse(text) == nil, "\(text)")
        }
    }

    @Test func pinningIsIdempotentAndUnpinningRemoves() {
        var links = PullRequestTaskLinks()
        links.pin(ref(1))
        links.pin(ref(2))
        links.pin(ref(1))
        #expect(links.pinned == [ref(1), ref(2)])
        links.unpin(ref(1))
        #expect(links.pinned == [ref(2)])
        links.unpin(ref(2))
        #expect(links.isEmpty)
    }

    @Test func mergePutsPinnedFirstAndShowsEachOnce() {
        let merged = LinkedPullRequest.merge(pinned: [ref(3), ref(1)], mentioned: [ref(1), ref(2), ref(2)])
        #expect(merged.map(\.reference) == [ref(3), ref(1), ref(2)])
        #expect(merged.map(\.role) == [.pinned, .pinned, .mentioned])
    }

    @Test func pinsRoundTripThroughTaskIntegrations() {
        let integrations = TaskIntegrations(pullRequests: PullRequestTaskLinks(pinned: [ref(1)]))
        #expect(TaskIntegrations.decode(integrations.encoded()) == integrations)
    }

    @Test func decodingLowercasesAStoredOwnerAndRepository() {
        let data = Data(#"{"version":1,"pullRequests":{"pinned":[{"owner":"Owner","repo":"Repo","number":2}]}}"#.utf8)
        #expect(TaskIntegrations.decode(data).pullRequests?.pinned
            == [PullRequestReference(owner: "owner", repo: "repo", number: 2)])
    }

    @Test func storedDataWithoutPinsStillDecodes() {
        let data = Data(#"{"version":1,"linear":{"manual":[]}}"#.utf8)
        #expect(TaskIntegrations.decode(data).pullRequests == nil)
    }

    @Test func aMalformedPinIsDroppedRatherThanFailingTheRest() {
        let data = Data(#"{"version":1,"pullRequests":{"pinned":[{"owner":"a"},{"owner":"a","repo":"b","number":2}]}}"#.utf8)
        #expect(TaskIntegrations.decode(data).pullRequests?.pinned == [ref(2)])
    }
}

@MainActor
struct TaskStorePullRequestPinTests {
    private let ref = PullRequestReference(owner: "a", repo: "b", number: 1)

    private func makeTab() throws -> (TaskTab, ModelContext) {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        return (try #require(task.tabs.first), context)
    }

    @Test func pinningKeepsLinearLinks() throws {
        let (tab, context) = try makeTab()
        _ = context
        TaskStore.linkLinearIssue("PLUME-1", to: tab)
        TaskStore.pinPullRequest(ref, to: tab)
        TaskStore.unpinPullRequest(ref, from: tab)
        #expect(TaskStore.linearLinks(for: tab).manual == [LinearIssueRef(identifier: "PLUME-1")])
    }

    @Test func theLastUnpinClearsThePullRequestLinks() throws {
        let (tab, context) = try makeTab()
        _ = context
        TaskStore.pinPullRequest(ref, to: tab)
        #expect(TaskStore.pinnedPullRequests(of: tab) == [ref])
        TaskStore.unpinPullRequest(ref, from: tab)
        #expect(TaskIntegrations.decode(tab.integrationsData).pullRequests == nil)
        #expect(TaskStore.pinnedPullRequests(of: tab).isEmpty)
    }

    @Test func pinningAgainWritesNothing() throws {
        let (tab, context) = try makeTab()
        #expect(TaskStore.pinPullRequest("https://github.com/A/B/pull/1", to: tab))
        try context.save()
        #expect(TaskStore.pinPullRequest("a/b#1", to: tab))
        #expect(!context.hasChanges)
    }

    @Test func aTaskLevelUnpinClearsEveryTabThatPinsIt() throws {
        let (tab, context) = try makeTab()
        let task = try #require(tab.task)
        let child = TaskStore.addChildTab(to: task, parent: tab, in: context)
        let other = PullRequestReference(owner: "a", repo: "b", number: 2)
        TaskStore.pinPullRequest(ref, to: tab)
        TaskStore.pinPullRequest(ref, to: child)
        TaskStore.pinPullRequest(other, to: child)

        TaskStore.unpinPullRequest(ref, from: task)

        #expect(TaskStore.pinnedPullRequests(of: tab).isEmpty)
        #expect(TaskStore.pinnedPullRequests(of: child) == [other])
    }
}
