import Foundation
import Testing
@testable import Plume

@MainActor
struct CodexSubagentOfflineHistoryTests {
    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-child-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
    private func entry(_ id: String, _ text: String, completed: Bool = true) -> CodexHistoryCache.Entry {
        .init(stableID: "turn#\(id)", turnID: "turn", item: .object([
            "id": .string(id), "type": .string("agentMessage"), "text": .string(text)
        ]), completed: completed, historical: true)
    }
    private func savedChild(status: String = "working") -> CodexSubagentHistoryCache.Child {
        .init(threadID: "child", path: "reviewer", description: "Review the code", agentType: "reviewer",
              model: "gpt-5.6-luna", status: status, modifiedAt: Date(timeIntervalSince1970: 123),
              entries: [entry("one", "First"), entry("two", "Second")])
    }
    private func seed(_ cache: CodexSubagentHistoryCache, tabID: UUID, child: CodexSubagentHistoryCache.Child? = nil) async {
        await cache.schedule(tabID: tabID, parentThreadID: "parent", children: [child ?? savedChild()])
        await cache.flush(tabID: tabID)
    }

    @Test func coldRestoreKeepsDescriptorAndOrderedTranscriptWithoutAwakeActivity() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CodexSubagentHistoryCache(directory: directory)
        let tabID = UUID(), taskID = UUID()
        await seed(cache, tabID: tabID)
        let engine = StatusEngine()
        engine.setStatus(.awaitingReply, taskID: taskID, tabID: tabID)
        let store = CodexSubagentStore(statusEngine: engine, cache: cache)
        await store.restore(tabID: tabID, taskID: taskID, parentThreadID: "parent")
        let child = try #require(store.subagents(forTab: tabID).first)
        #expect(child.id == "child")
        #expect(child.title == "reviewer: Review the code")
        #expect(child.descriptor?.model == "gpt-5.6-luna")
        #expect(child.status == .interrupted)
        #expect(child.transcript.messages.map(\.id) == ["turn#one", "turn#two"])
        #expect(engine.status(forTab: tabID) == .awaitingReply)
        #expect(BackgroundTaskTracker.shared.inFlight(tabID: tabID).isEmpty)
        await store.flush(tabID: tabID)
    }

    @Test func staleRootIsSkippedAndPrunedFromTheCache() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CodexSubagentHistoryCache(directory: directory)
        let tabID = UUID(), taskID = UUID()
        var staleRoot = savedChild()
        staleRoot.threadID = "parent"
        let child = savedChild(status: "done")
        await cache.schedule(tabID: tabID, parentThreadID: "parent", children: [staleRoot, child])
        await cache.flush(tabID: tabID)

        let engine = StatusEngine()
        engine.setStatus(.awaitingReply, taskID: taskID, tabID: tabID)
        let store = CodexSubagentStore(statusEngine: engine, cache: cache)
        await store.restore(tabID: tabID, taskID: taskID, parentThreadID: "parent")
        let restored = store.subagents(forTab: tabID)
        #expect(restored.map(\.id) == ["child"])
        #expect(restored.first?.transcript.messages.map(\.id) == ["turn#one", "turn#two"])
        #expect(engine.status(forTab: tabID) == .awaitingReply)
        #expect(engine.activeTabs.isEmpty)
        await store.flush(tabID: tabID)
        let reread = await cache.load(tabID: tabID, parentThreadID: "parent")
        #expect(reread?.map(\.threadID) == ["child"])
        #expect(reread?.first?.entries.map(\.stableID) == ["turn#one", "turn#two"])
    }

    @Test func liveStatusAndContentWinWhenRestoreStartsAfterNotifications() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CodexSubagentHistoryCache(directory: directory)
        let tabID = UUID(), taskID = UUID()
        await seed(cache, tabID: tabID, child: savedChild(status: "done"))
        let store = CodexSubagentStore(cache: cache)
        store.receiveParentItem(tabID: tabID, taskID: taskID, parentThreadID: "parent", item: .object([
            "type": .string("collabAgentToolCall"), "receiverThreadIds": .array([.string("child")]),
            "prompt": .string("Live assignment"), "model": .string("live-model")
        ]))
        store.receiveTurnLifecycle(tabID: tabID, threadID: "child", working: true)
        store.receiveChildItem(tabID: tabID, threadID: "child", item: .object([
            "id": .string("two"), "type": .string("agentMessage"), "text": .string("Live")
        ]), turnID: "turn", lifecycle: .completed)
        await store.restore(tabID: tabID, taskID: taskID, parentThreadID: "parent")
        let child = try #require(store.subagents(forTab: tabID).first)
        #expect(child.status == .working)
        #expect(child.descriptor?.description == "Live assignment")
        #expect(child.descriptor?.model == "live-model")
        #expect(child.transcript.messages.map(\.id) == ["turn#one", "turn#two"])
        #expect(child.transcript.messages.last?.blocks == [.markdown("Live")])
        store.connectionClosed(tabID: tabID)
        await store.flush(tabID: tabID)
    }

    @Test func archivePreservesCacheAndOtherParentOrTabCannotReadIt() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CodexSubagentHistoryCache(directory: directory)
        let tabID = UUID(), taskID = UUID()
        let store = CodexSubagentStore(cache: cache)
        await store.restore(tabID: tabID, taskID: taskID, parentThreadID: "parent")
        store.receiveChildItem(tabID: tabID, threadID: "child", item: .object([
            "id": .string("reply"), "type": .string("agentMessage"), "text": .string("Saved")
        ]), turnID: "turn", lifecycle: .completed)
        store.receiveTurnLifecycle(tabID: tabID, threadID: "child", working: false, status: "completed")
        await store.flush(tabID: tabID)
        store.forget(tabID: tabID)
        let restored = CodexSubagentStore(cache: cache)
        await restored.restore(tabID: tabID, taskID: taskID, parentThreadID: "parent")
        #expect(restored.subagents(forTab: tabID).first?.status == .done)
        #expect(restored.subagents(forTab: tabID).first?.transcript.messages.first?.blocks == [.markdown("Saved")])
        #expect(await cache.load(tabID: tabID, parentThreadID: "different") == nil)
        #expect(await cache.load(tabID: UUID(), parentThreadID: "parent") == nil)
        await restored.flush(tabID: tabID)
    }

    @Test func authoritativeParentAndChildHistoryPreventStaleCacheResurrection() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CodexSubagentHistoryCache(directory: directory)
        let tabID = UUID(), taskID = UUID()
        await seed(cache, tabID: tabID)
        let removed = CodexSubagentStore(cache: cache)
        removed.parentHistoryHydrated(tabID: tabID)
        await removed.restore(tabID: tabID, taskID: taskID, parentThreadID: "parent")
        #expect(removed.subagents(forTab: tabID).isEmpty)
        await removed.flush(tabID: tabID)
        await seed(cache, tabID: tabID)
        let surviving = CodexSubagentStore(cache: cache)
        let revision = surviving.revision(tabID: tabID, threadID: "child")
        surviving.mergeHistory(tabID: tabID, threadID: "child", entries: [], since: revision)
        surviving.parentHistoryHydrated(tabID: tabID)
        await surviving.restore(tabID: tabID, taskID: taskID, parentThreadID: "parent")
        #expect(surviving.subagents(forTab: tabID).first?.transcript.messages.isEmpty == true)
        await surviving.flush(tabID: tabID)
    }

    @Test func cachedCompletionDoesNotBlockResumedChildStreaming() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CodexSubagentHistoryCache(directory: directory)
        let tabID = UUID(), taskID = UUID()
        await seed(cache, tabID: tabID)
        let store = CodexSubagentStore(cache: cache)
        await store.restore(tabID: tabID, taskID: taskID, parentThreadID: "parent")
        store.receiveChildItem(tabID: tabID, threadID: "child", item: .object([
            "id": .string("two"), "type": .string("agentMessage"), "text": .string("New")
        ]), turnID: "turn", lifecycle: .started)
        store.appendText(tabID: tabID, threadID: "child", itemID: "two", turnID: "turn", type: "agentMessage", field: "text", delta: " reply")
        #expect(store.subagents(forTab: tabID).first?.transcript.messages.last?.blocks == [.markdown("New reply")])
        #expect(store.subagents(forTab: tabID).first?.status == .working)
        store.connectionClosed(tabID: tabID)
        await store.flush(tabID: tabID)
    }

    @Test(arguments: [1, 2])
    func cacheKeepsRecentActivityAndRestoresDiscoveryOrder(limit: Int) async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var limits = CodexHistoryCache.Limits()
        limits.maximumEntries = limit
        let cache = CodexSubagentHistoryCache(directory: directory, limits: limits)
        let tab = UUID()
        let first = CodexSubagentHistoryCache.Child(threadID: "z", status: "done", modifiedAt: .now)
        let second = CodexSubagentHistoryCache.Child(threadID: "a", status: "done", modifiedAt: .distantPast)
        await cache.schedule(tabID: tab, parentThreadID: "parent", children: [first, second])
        await cache.flush(tabID: tab)
        let store = CodexSubagentStore(cache: cache)
        await store.restore(tabID: tab, taskID: UUID(), parentThreadID: "parent")
        #expect(store.subagents(forTab: tab).map(\.id) == (limit == 1 ? ["z"] : ["z", "a"]))
        await store.flush(tabID: tab)
        store.forget(tabID: tab)
    }

    @Test func cacheBudgetKeepsIdentityWithNewestRetainedChildItems() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var limits = CodexHistoryCache.Limits()
        limits.maximumEntries = 1
        let cache = CodexSubagentHistoryCache(directory: directory, limits: limits)
        let tabID = UUID()
        await seed(cache, tabID: tabID)
        let children = try #require(await cache.load(tabID: tabID, parentThreadID: "parent"))
        #expect(children.count == 1)
        #expect(children.first?.description == "Review the code")
        #expect(children.first?.entries.map(\.stableID) == ["turn#two"])
        await cache.remove(tabID: tabID)
        #expect(await cache.load(tabID: tabID, parentThreadID: "parent") == nil)
    }

    @Test func flushReadsOnlyTheLatestPendingChildren() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CodexSubagentHistoryCache(directory: directory, debounce: .neverInATest)
        let tab = UUID()
        await cache.schedule(tabID: tab, parentThreadID: "parent") {
            Issue.record("Read superseded child history")
            return []
        }
        let child = savedChild()
        await cache.schedule(tabID: tab, parentThreadID: "parent") { [child] }
        await cache.flush(tabID: tab)
        let saved = await cache.load(tabID: tab, parentThreadID: "parent")
        #expect(saved?.first?.entries == child.entries)
    }
}
