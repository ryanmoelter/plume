import Foundation

nonisolated enum CodexRootHistory {
    @concurrent static func read(tabID: UUID, threadID: String) async -> CodexHistoryCache.Snapshot? {
        await read(tabID: tabID, threadID: threadID, store: .shared, cache: .shared)
    }

    @concurrent static func read(tabID: UUID, threadID: String, store: CodexItemStore, cache: CodexHistoryCache) async -> CodexHistoryCache.Snapshot? {
        if let read = await store.boundSnapshotReader(tabID: tabID, threadID: threadID) {
            return read()
        }
        return await cache.load(tabID: tabID, threadID: threadID)
    }
}
