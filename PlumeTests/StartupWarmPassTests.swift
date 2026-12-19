import Testing
import Foundation
import SwiftData
@testable import Plume

/// `StartupWarmPass.directories(for:)` is the pure half of the warm pass — the
/// part that decides what to watch, independent of the stores it feeds.
@MainActor
@Suite(.hangGuard)
struct StartupWarmPassTests {
    private func container() throws -> ModelContainer {
        try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    @Test func aTaskWithNoAgentTabsWarmsItsTabsFolder() throws {
        let context = ModelContext(try container())
        let task = TaskStore.createTask(in: context, siblings: [], firstTab: .terminal)
        task.tabs[0].workingDirectoryPath = "/repo/task"

        let directories = StartupWarmPass.directories(for: [task])

        #expect(directories == ["/repo/task"])
    }

    @Test func agentTabDirectoriesWinOverOtherTabsFolders() throws {
        let context = ModelContext(try container())
        let task = TaskStore.createTask(in: context, siblings: [])
        TaskStore.addTab(to: task, kind: .terminal, in: context).workingDirectoryPath = "/repo/task"
        let agentTab = task.orderedTabs[0]
        TabDirectoryStore.shared.setDirectory("/repo/worktree", forTab: agentTab)
        defer { TabDirectoryStore.shared.forget(tabID: agentTab.id) }

        let directories = StartupWarmPass.directories(for: [task])

        #expect(directories == ["/repo/worktree"])
    }

    @Test func directoriesAcrossManyTasksAreUnioned() throws {
        let context = ModelContext(try container())
        let first = TaskStore.createTask(in: context, siblings: [])
        first.tabs[0].workingDirectoryPath = "/repo/one"
        let second = TaskStore.createTask(in: context, siblings: [])
        second.tabs[0].workingDirectoryPath = "/repo/two"

        let directories = StartupWarmPass.directories(for: [first, second])

        #expect(directories == ["/repo/one", "/repo/two"])
    }

    @Test func aTaskWithNoDirectoryAtAllContributesNothing() throws {
        let context = ModelContext(try container())
        let task = TaskStore.createTask(in: context, siblings: [])

        let directories = StartupWarmPass.directories(for: [task])

        #expect(directories.isEmpty)
    }

    @Test func warmingTheSameDirectoryTwiceTakesOnlyOneWatch() async {
        var gitCalls: [String] = []
        var pullRequestCalls: [String] = []
        let (calls, called) = AsyncStream.makeStream(of: Void.self)
        let pass = StartupWarmPass(
            watchGit: { gitCalls.append($0) },
            watchPullRequests: { pullRequestCalls.append($0); called.yield() },
            staggerMilliseconds: 0
        )

        pass.warm(directories: ["/repo/one"])
        pass.warm(directories: ["/repo/one"])
        var iterator = calls.makeAsyncIterator()
        _ = await iterator.next()

        #expect(gitCalls == ["/repo/one"])
        #expect(pullRequestCalls == ["/repo/one"])
    }

    @Test func warmingANewDirectoryLeavesAnAlreadyWarmedOneAlone() async {
        var gitCalls: [String] = []
        let (calls, called) = AsyncStream.makeStream(of: Void.self)
        let pass = StartupWarmPass(
            watchGit: { gitCalls.append($0); called.yield() },
            watchPullRequests: { _ in },
            staggerMilliseconds: 0
        )
        var iterator = calls.makeAsyncIterator()

        pass.warm(directories: ["/repo/one"])
        _ = await iterator.next()
        pass.warm(directories: ["/repo/one", "/repo/two"])
        _ = await iterator.next()

        #expect(gitCalls.sorted() == ["/repo/one", "/repo/two"])
        #expect(gitCalls.filter { $0 == "/repo/one" }.count == 1)
    }
}
