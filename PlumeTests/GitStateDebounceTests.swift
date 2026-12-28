import Testing
import Foundation
@testable import Plume

/// The regression bisect found: `GitStateStore` watches the whole `.git`
/// directory, which an agent working in the repo writes to many times a
/// second. Undebounced, every write spawned its own `git status`.
@MainActor
@Suite(.hangGuard)
struct GitStateDebounceTests {
    /// Counts polls rather than seconds, since a loaded run can stall the
    /// main actor past any deadline.
    private func waitUntil(
        _ expected: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () throws -> Bool
    ) async throws {
        for _ in 0..<1000 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record(expected, sourceLocation: sourceLocation)
        throw CancellationError()
    }

    @Test func aBurstOfChangesRunsGitOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("plume-git-debounce-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try GitRunner.run(["init", "--quiet"], in: directory.path)

        let initial = GitState(branch: "main", ahead: nil, behind: nil, isDirty: false)
        let changedState = GitState(branch: "feature", ahead: nil, behind: nil, isDirty: true)
        var runs = 0
        let scheduler = ManualTimeoutScheduler()
        let store = GitStateStore(readState: { _ in
            runs += 1
            return runs == 1 ? initial : changedState
        }, polls: false) { delay in
            try? await scheduler.sleep(for: delay)
        }
        defer { store.reset() }

        var onChange: (() -> Void)?
        store.makeWatcher = { url, callback in
            #expect(url.lastPathComponent == ".git")
            onChange = callback
            return nil
        }
        store.watch(directory.path)
        try await waitUntil("the watch starts and reads the state") { onChange != nil && runs == 1 }
        #expect(store.state(for: directory.path) == initial)
        let changed = try #require(onChange)
        for count in 1...10 {
            changed()
            try await waitUntil("a change schedules a refresh") { scheduler.scheduledCount == count }
        }

        scheduler.advance(by: .milliseconds(99))
        #expect(scheduler.pendingCount == 1, "a commit's writes can be this far apart")
        #expect(runs == 1)

        scheduler.advance(by: GitStateStore.debounce)
        try await waitUntil("the burst reads the state") { runs == 2 }
        #expect(store.state(for: directory.path) == changedState)
        #expect(scheduler.pendingCount == 0)
    }

    @Test func replacingARefreshAfterItsDelayCancelsItBeforeItRuns() async throws {
        let clock = ManualTimeoutScheduler()
        var runs = 0
        let store = GitStateStore(readState: { _ in runs += 1; return nil }, polls: false) { delay in
            try? await clock.sleep(for: delay)
        }
        defer { store.reset() }
        let directory = "/repo/task"
        store.watch(directory)
        try await waitUntil("the first watch reads the state") { runs == 1 }
        let first = store.scheduleRefresh(directory)
        await clock.waitUntilScheduled()
        clock.advance(by: GitStateStore.debounce)
        let replacement = store.scheduleRefresh(directory)

        await #expect(throws: CancellationError.self) { try await first.value }
        await clock.waitUntilScheduled()
        #expect(runs == 1)
        clock.advance(by: GitStateStore.debounce)
        try await replacement.value
        try await waitUntil("only the replacement reads the state") { runs == 2 }
    }

    @Test func debounceIsLongEnoughToCollapseACommitsWrites() {
        #expect(GitStateStore.debounce >= .milliseconds(100))
    }
}
