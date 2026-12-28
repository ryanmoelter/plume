import Testing
@testable import Plume

/// A refresh asked for while one is reading runs once more after it, however
/// many were asked for, and not at all for a directory no longer watched.
@MainActor
@Suite(.hangGuard)
struct GitStateRefreshTests {
    /// Holds each read open until the test finishes it.
    private final class GatedReader {
        private(set) var reads = 0
        private var awaitedReads = 0
        private var pending: CheckedContinuation<GitState?, Never>?
        private var started: CheckedContinuation<Void, Never>?

        func read() async -> GitState? {
            await withCheckedContinuation {
                pending = $0
                reads += 1
                started?.resume()
                started = nil
            }
        }

        func nextRead() async {
            awaitedReads += 1
            if reads < awaitedReads {
                await withCheckedContinuation { started = $0 }
            }
        }

        func finish(_ state: GitState?) {
            pending?.resume(returning: state)
            pending = nil
        }
    }

    private let directory = "/repo/task"
    private let old = GitState(branch: "main", ahead: nil, behind: nil, isDirty: false)
    private let new = GitState(branch: "main", ahead: nil, behind: nil, isDirty: true)

    private func makeStore(_ reader: GatedReader) -> GitStateStore {
        let store = GitStateStore(readState: { _ in await reader.read() }, polls: false) { _ in }
        store.makeWatcher = { _, _ in nil }
        return store
    }

    @Test func refreshesAskedForDuringAReadRunOnceMoreAfterIt() async throws {
        let reader = GatedReader()
        let store = makeStore(reader)
        defer { store.reset() }
        store.watch(directory)
        await reader.nextRead()
        for _ in 0..<3 {
            try await store.scheduleRefresh(directory).value
        }
        #expect(reader.reads == 1)

        let first = try #require(store.refreshInProgress(directory))
        reader.finish(old)
        await first.value
        #expect(store.state(for: directory) == old)

        let second = try #require(store.refreshInProgress(directory), "a second read follows")
        await reader.nextRead()
        reader.finish(new)
        await second.value

        #expect(store.state(for: directory) == new)
        #expect(store.refreshInProgress(directory) == nil)
        #expect(reader.reads == 2)
    }

    @Test func aDirectoryReleasedDuringAReadIsNotReadAgain() async throws {
        let reader = GatedReader()
        let store = makeStore(reader)
        defer { store.reset() }
        store.watch(directory)
        await reader.nextRead()
        try await store.scheduleRefresh(directory).value
        let first = try #require(store.refreshInProgress(directory))

        store.release(directory)
        reader.finish(old)
        await first.value

        #expect(store.refreshInProgress(directory) == nil)
        #expect(reader.reads == 1)
    }

    @Test func aDirectoryWatchedAgainDuringAReadIsReadAgain() async throws {
        let reader = GatedReader()
        let store = makeStore(reader)
        defer { store.reset() }
        store.watch(directory)
        await reader.nextRead()
        let first = try #require(store.refreshInProgress(directory))

        store.release(directory)
        store.watch(directory)
        reader.finish(old)
        await first.value

        let second = try #require(store.refreshInProgress(directory), "a second read follows")
        await reader.nextRead()
        reader.finish(new)
        await second.value
        #expect(store.state(for: directory) == new)
    }
}
