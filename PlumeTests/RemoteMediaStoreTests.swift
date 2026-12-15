import AppKit
import Foundation
import Testing
@testable import Plume

/// Loads that share one download: it keeps running while any view waits on
/// it, stops when none does, and a stopped download caches nothing, so the
/// next load starts a fresh one.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct RemoteMediaStoreTests {
    private static func withGatedFetcher(_ body: (GatedFetcher, MarkdownMedia) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-store-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "media.png")
        try #require(FakeRemoteMediaFetcher.png(width: 20, height: 20, label: "x")).write(to: file)

        let previous = RemoteMediaStore.fetcher
        let fetcher = GatedFetcher(file: file)
        RemoteMediaStore.fetcher = fetcher
        defer { RemoteMediaStore.fetcher = previous }
        try await body(fetcher, MarkdownMedia(source: "https://example.com/\(UUID().uuidString).png", kind: .image))
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func oneWaiterCancellingKeepsTheDownloadForTheOther() async throws {
        try await Self.withGatedFetcher { fetcher, media in
            let first = Task { await RemoteMediaStore.load(media, trust: .forge) }
            let second = Task { await RemoteMediaStore.load(media, trust: .forge) }
            try await Self.waitUntil { RemoteMediaStore.waiters(for: media.source) == 2 && fetcher.starts == 1 }

            first.cancel()
            try await Self.waitUntil { RemoteMediaStore.waiters(for: media.source) == 1 }
            fetcher.open()

            guard case .image = await second.value else {
                Issue.record("expected an image")
                return
            }
            _ = await first.value
            #expect(fetcher.starts == 1)
            #expect(fetcher.cancels == 0)
        }
    }

    @Test func everyWaiterCancellingStopsTheDownloadAndCachesNothing() async throws {
        try await Self.withGatedFetcher { fetcher, media in
            let first = Task { await RemoteMediaStore.load(media, trust: .forge) }
            let second = Task { await RemoteMediaStore.load(media, trust: .forge) }
            try await Self.waitUntil { RemoteMediaStore.waiters(for: media.source) == 2 && fetcher.starts == 1 }

            first.cancel()
            second.cancel()
            try await Self.waitUntil { fetcher.cancels == 1 }
            _ = await first.value
            _ = await second.value
            #expect(RemoteMediaStore.cached(media) == nil)
            #expect(RemoteMediaStore.waiters(for: media.source) == 0)

            fetcher.open()
            guard case .image = await RemoteMediaStore.load(media, trust: .forge) else {
                Issue.record("expected a fresh load to succeed")
                return
            }
            #expect(fetcher.starts == 2)
        }
    }

    @Test func aFullLiveSetForgetsTheLongestUnused() {
        let start = Date(timeIntervalSince1970: 0)
        var live: [String: Date] = [:]
        for (offset, path) in ["b", "a", "c"].enumerated() {
            RemoteMediaStore.record(path, at: start.addingTimeInterval(Double(offset)), in: &live, limit: 3)
        }
        RemoteMediaStore.record("a", at: start.addingTimeInterval(10), in: &live, limit: 3)
        #expect(live.count == 3)
        RemoteMediaStore.record("d", at: start.addingTimeInterval(11), in: &live, limit: 3)
        #expect(Set(live.keys) == ["a", "c", "d"])
    }

    @Test func evictionRequestsWhileAScanRunsCoalesceIntoOneRerun() async throws {
        let scans = ScanCounter()
        let gate = DispatchSemaphore(value: 0)
        let eviction = RemoteMediaEviction { _ in
            if scans.increment() == 1 { gate.wait() }
        }
        eviction.request(protected: [])
        try await Self.waitUntil { scans.value == 1 }
        for _ in 0..<5 { eviction.request(protected: []) }
        gate.signal()
        try await Self.waitUntil { eviction.isIdle }
        #expect(scans.value == 2)
    }
}

private nonisolated final class ScanCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    @discardableResult
    func increment() -> Int { lock.withLock { count += 1; return count } }
}

/// Holds every fetch until `open()`, counting starts and cancellations.
nonisolated final class GatedFetcher: RemoteMediaFetching, @unchecked Sendable {
    private let lock = NSLock()
    private let file: URL
    private var isOpen = false
    private var started = 0
    private var cancelled = 0

    init(file: URL) { self.file = file }

    var starts: Int { lock.withLock { started } }
    var cancels: Int { lock.withLock { cancelled } }

    func open() { lock.withLock { isOpen = true } }

    func cachedFile(for url: URL) -> RemoteMediaFile? { nil }

    func fetch(_ url: URL, videoByteLimit: Int64) async throws -> RemoteMediaFile {
        lock.withLock { started += 1 }
        do {
            while !lock.withLock({ isOpen }) { try await Task.sleep(for: .milliseconds(5)) }
        } catch {
            lock.withLock { cancelled += 1 }
            throw error
        }
        return RemoteMediaFile(file: file, mimeType: "image/png")
    }
}
