import Foundation
import SwiftData
import Testing
@testable import Plume

struct ReviewTargetTests {
    private let reference = PullRequestReference(owner: "RyanMoelter", repo: "Plume", number: 412)

    @Test func aPullRequestRoundTripsThroughItsRawValue() {
        let target = ReviewTarget.pullRequest(reference)
        #expect(target.rawValue == "github:ryanmoelter/plume#412")
        #expect(ReviewTarget(rawValue: target.rawValue) == target)
    }

    @Test func localHasNoRawValue() {
        #expect(ReviewTarget.local.rawValue == nil)
        #expect(ReviewTarget(rawValue: nil) == .local)
        #expect(ReviewTarget(rawValue: "") == .local)
    }

    @Test(arguments: ["github:", "github:owner/repo", "github:owner/repo#", "github:owner/repo#abc", "github:owner/repo#0", "gitlab:owner/repo#1", "owner/repo#1"])
    func aMalformedRawValueReadsAsLocal(raw: String) {
        #expect(ReviewTarget(rawValue: raw) == .local)
    }

    @Test func aReferenceParsesFromShorthandOrURL() {
        #expect(PullRequestReference(parsing: " ryanmoelter/plume#412 ") == reference)
        #expect(PullRequestReference(parsing: "https://github.com/RyanMoelter/Plume/pull/412/files") == reference)
        #expect(PullRequestReference(parsing: "plume#412") == nil)
        #expect(PullRequestReference(parsing: "") == nil)
    }
}

@MainActor
struct ReviewNavigationTests {
    private func container() throws -> ModelContainer {
        try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    private let first = PullRequestReference(owner: "o", repo: "r", number: 1)
    private let second = PullRequestReference(owner: "o", repo: "r", number: 2)

    @Test func openingAPullRequestAddsATabRightAfterTheSelectedOneAndSelectsIt() throws {
        let context = ModelContext(try container())
        let task = TaskStore.createTask(in: context, siblings: [])
        let agent = try #require(task.orderedTabs.first)
        TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.selectTab(agent, in: task)

        let tab = ReviewNavigation.openPullRequest(first, in: task, context: context)

        #expect(tab.kind == .review)
        #expect(tab.reviewTarget == .pullRequest(first))
        #expect(task.selectedTabID == tab.id)
        #expect(task.orderedTabs.map(\.kind) == [.agent, .review, .terminal])
        #expect(task.orderedTabs.map(\.orderIndex) == [0, 1, 2])
    }

    @Test func openingTheSamePullRequestAgainSelectsItsTab() throws {
        let context = ModelContext(try container())
        let task = TaskStore.createTask(in: context, siblings: [])
        let agent = try #require(task.orderedTabs.first)
        let tab = ReviewNavigation.openPullRequest(first, in: task, context: context)
        TaskStore.selectTab(agent, in: task)

        let again = ReviewNavigation.openPullRequest(first, in: task, context: context)

        #expect(again.id == tab.id)
        #expect(task.selectedTabID == tab.id)
        #expect(task.tabs.count == 2)
    }

    @Test func eachPullRequestAndTheLocalReviewGetTheirOwnTab() throws {
        let context = ModelContext(try container())
        let task = TaskStore.createTask(in: context, siblings: [])
        let local = TaskStore.addTab(to: task, kind: .review, in: context)

        let one = ReviewNavigation.openPullRequest(first, in: task, context: context)
        let two = ReviewNavigation.openPullRequest(second, in: task, context: context)

        #expect(Set([local.id, one.id, two.id]).count == 3)
        #expect(local.reviewTarget == .local)
        #expect(two.reviewTarget == .pullRequest(second))
    }
}

@MainActor
struct FixturePullRequestReviewingTests {
    @Test func theFixtureCoversEveryThreadKind() {
        let detail = PullRequestDetail.fixture
        #expect(detail.labels.count == 3)
        #expect(detail.reviewers.count == 2)
        #expect(detail.threads.contains { $0.startLine != nil })
        #expect(detail.threads.contains { $0.isResolved })
        #expect(detail.threads.contains { $0.isOutdated })
        let reviews = detail.timeline.compactMap { item -> PullRequestDetail.Review? in
            if case .review(let review) = item { return review }
            return nil
        }
        #expect(reviews.contains { $0.state == .approved && !$0.body.isEmpty && $0.threadIDs.allSatisfy { detail.thread(id: $0) != nil } })
    }

    @Test func aWriteEditsTheDetail() async throws {
        let reviewing = FixturePullRequestReviewing()
        let thread = try #require(reviewing.detail?.threads.first { !$0.isResolved })

        try await reviewing.setResolved(true, thread: thread.id)
        try await reviewing.reply(toThread: thread.id, body: "Done.")

        let updated = try #require(reviewing.detail?.thread(id: thread.id))
        #expect(updated.isResolved)
        #expect(updated.comments.last?.body == "Done.")
    }

    @Test func aFailedWriteThrowsAndRecordsTheError() async throws {
        let reviewing = FixturePullRequestReviewing()
        reviewing.failure = "Network down"

        await #expect(throws: FixturePullRequestReviewing.Failure.self) { () async throws in
            try await reviewing.addComment("Hi")
        }
        #expect(reviewing.lastError == "Network down")
    }
}
