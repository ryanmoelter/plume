import Foundation

nonisolated enum AntigravityRootHistory {
    @concurrent static func read(tabID: UUID, sessionID: String) async -> AntigravityHistoryCache.Snapshot? {
        await read(tabID: tabID, sessionID: sessionID, store: .shared, cache: .shared)
    }

    @concurrent static func read(
        tabID: UUID,
        sessionID: String,
        store: AntigravityItemStore,
        cache: AntigravityHistoryCache
    ) async -> AntigravityHistoryCache.Snapshot? {
        if let read = await store.boundSnapshotReader(tabID: tabID, sessionID: sessionID) {
            return read()
        }
        return await cache.load(tabID: tabID, sessionID: sessionID)
    }
}
