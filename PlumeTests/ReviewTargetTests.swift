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

/// Every place that shows a task's own review, or reveals a file in it, must
/// resolve one folder, since `ReviewStore` keys the review by it.
@MainActor
final class ReviewDirectoryTests {
    private let directories = TabDirectoryStore.shared
    private let root = FileManager.default.temporaryDirectory.appending(path: "ReviewDirectoryTests-\(UUID().uuidString)")
    private let folder: String

    init() throws {
        folder = root.appending(path: "review").path
        for suffix in ["", "-elsewhere", "-terminal"] {
            try FileManager.default.createDirectory(atPath: folder + suffix, withIntermediateDirectories: true)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func makeContext() throws -> ModelContext {
        ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
    }

    /// A new task takes its folder from the one on screen, as the app's New
    /// Task command does.
    private func makeTask(in context: ModelContext) -> WorkTask {
        let source = TaskStore.createTask(in: context, siblings: [])
        source.tabs[0].workspace = .directory(folder)
        return TaskStore.createTask(in: context, siblings: [source], inheritingFrom: source)
    }

    private func paneDirectory(_ task: WorkTask) -> String? {
        directories.reviewDirectory(for: ReviewNavigation.localReviewTab(in: task), in: task)
    }

    @Test func aNewTasksPaneAndReviewTabShareItsFolder() throws {
        let context = try makeContext()
        let task = makeTask(in: context)
        #expect(task.workingDirectoryPath == nil)
        #expect(paneDirectory(task) == folder)

        let tab = TaskStore.addTab(to: task, kind: .review, in: context)

        #expect(directories.reviewDirectory(for: tab, in: task) == folder)
        #expect(paneDirectory(task) == folder)
    }

    @Test func openingAFileFromThePaneRevealsItInTheTabItAdds() throws {
        let context = try makeContext()
        let task = makeTask(in: context)
        let shown = try #require(paneDirectory(task))

        ReviewNavigation.open(path: "a.swift", in: task, context: context)

        let tab = try #require(ReviewNavigation.localReviewTab(in: task))
        #expect(task.selectedTabID == tab.id)
        #expect(directories.reviewDirectory(for: tab, in: task) == shown)
        #expect(paneDirectory(task) == shown)
        #expect(ReviewStore.shared.model(for: shown).selectedPath == "a.swift")
    }

    /// The review stays where it was opened when another tab moves on.
    @Test func openingAFileUsesTheReviewTabsFolderOverTheSelectedTabs() throws {
        let context = try makeContext()
        let task = makeTask(in: context)
        let review = TaskStore.addTab(to: task, kind: .review, in: context)
        let agent = task.orderedTabs[0]
        TaskStore.selectTab(agent, in: task)
        agent.workingDirectoryPath = folder + "-elsewhere"

        ReviewNavigation.open(path: "b.swift", in: task, context: context)

        #expect(task.selectedTabID == review.id)
        #expect(paneDirectory(task) == folder)
        #expect(ReviewStore.shared.model(for: folder).selectedPath == "b.swift")
    }

    /// Selecting a review tab with no folder changes which tab stands for the
    /// task, so the file must land in the folder shown afterwards.
    @Test func openingAFileInAFolderlessReviewTabRevealsItWhereTheTabLooks() throws {
        let context = try makeContext()
        let task = makeTask(in: context)
        let review = TaskStore.addTab(to: task, kind: .review, in: context)
        review.workspace = TabWorkspace()
        let terminal = TaskStore.addTab(to: task, kind: .terminal, in: context)
        terminal.workspace = .directory(folder + "-terminal")

        ReviewNavigation.open(path: "c.swift", in: task, context: context)

        let shown = try #require(directories.reviewDirectory(for: review, in: task))
        #expect(shown == folder)
        #expect(ReviewStore.shared.model(for: shown).selectedPath == "c.swift")
    }

    @Test func aTaskWithOnlyAnOwnedWorktreeReviewsItBeforeAndAfterTheTabExists() throws {
        let context = try makeContext()
        let task = TaskStore.createTask(in: context, siblings: [])
        task.recordOwnedWorktree(OwnedWorktree(path: folder, repoPath: "/repo", branch: "feature"))
        #expect(paneDirectory(task) == folder)

        ReviewNavigation.open(path: "d.swift", in: task, context: context)

        #expect(paneDirectory(task) == folder)
        #expect(ReviewStore.shared.model(for: folder).selectedPath == "d.swift")
    }

    @Test func aDeletedFolderGivesWayToTheNextOneOnDisk() throws {
        let context = try makeContext()
        let task = makeTask(in: context)
        let review = TaskStore.addTab(to: task, kind: .review, in: context)
        let agent = task.orderedTabs[0]
        agent.workingDirectoryPath = folder + "-elsewhere"
        task.recordOwnedWorktree(OwnedWorktree(path: folder + "-terminal", repoPath: "/repo", branch: "feature"))
        #expect(directories.reviewDirectory(for: review, in: task) == folder)

        try FileManager.default.removeItem(atPath: folder)
        #expect(directories.reviewDirectory(for: review, in: task) == folder + "-elsewhere")
        #expect(paneDirectory(task) == folder + "-elsewhere")

        try FileManager.default.removeItem(atPath: folder + "-elsewhere")
        #expect(directories.reviewDirectory(for: review, in: task) == folder + "-terminal")

        try FileManager.default.removeItem(atPath: folder + "-terminal")
        #expect(directories.reviewDirectory(for: review, in: task) == folder)
    }
}
