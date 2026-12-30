import Foundation

/// A bounded, best-effort offline transcript snapshot for Antigravity ACP
/// conversations. The actor serializes reads, atomic replacements, directory
/// trimming, and removals off the main actor.
actor AntigravityHistoryCache {
    @MainActor static let shared = AntigravityHistoryCache(
        directory: AppPaths.applicationSupport.appending(path: "antigravity-history")
    )

    nonisolated struct Snapshot: Codable, Sendable, Equatable {
        static let currentVersion = 1

        let version: Int
        let sessionID: String
        let updatedAt: Date
        let order: [String]
        let entries: [String: AntigravityItemStore.Entry]
        let planFilePath: String?

        var orderedEntries: [AntigravityItemStore.Entry] {
            order.compactMap { entries[$0] }
        }

        var latestUnreadToken: String? {
            order.last.flatMap { entries[$0]?.unreadToken }
        }

        init(
            sessionID: String,
            updatedAt: Date = Date(),
            order: [String],
            entries: [String: AntigravityItemStore.Entry],
            planFilePath: String? = nil
        ) {
            self.version = Self.currentVersion
            self.sessionID = sessionID
            self.updatedAt = updatedAt
            var normalizedOrder: [String] = []
            normalizedOrder.reserveCapacity(order.count)
            var normalizedEntries: [String: AntigravityItemStore.Entry] = [:]
            normalizedEntries.reserveCapacity(order.count)
            var seen = Set<String>()
            for id in order {
                guard seen.insert(id).inserted, let entry = entries[id] else { continue }
                normalizedOrder.append(id)
                normalizedEntries[id] = entry.normalizedForCache()
            }
            self.order = normalizedOrder
            self.entries = normalizedEntries
            self.planFilePath = planFilePath
        }

        init(
            sessionID: String,
            updatedAt: Date = Date(),
            entries: [AntigravityItemStore.Entry],
            planFilePath: String? = nil
        ) {
            var order: [String] = []
            order.reserveCapacity(entries.count)
            var keyed: [String: AntigravityItemStore.Entry] = [:]
            keyed.reserveCapacity(entries.count)
            for entry in entries {
                if keyed[entry.id] == nil {
                    order.append(entry.id)
                }
                keyed[entry.id] = entry
            }
            self.init(
                sessionID: sessionID,
                updatedAt: updatedAt,
                order: order,
                entries: keyed,
                planFilePath: planFilePath
            )
        }
    }

    nonisolated struct Limits: Sendable {
        var maximumEntries = 10_000
        var maximumFileBytes = 8 * 1_024 * 1_024
        var maximumFiles = 100
        var maximumTotalBytes = 128 * 1_024 * 1_024
    }

    private let directory: URL
    private let debounce: Duration
    private let limits: Limits
    private var pending: [UUID: @Sendable () -> Snapshot] = [:]
    private var revisions: [UUID: UUID] = [:]
    private var writes: [UUID: Task<Void, Never>] = [:]

    init(directory: URL, debounce: Duration = .milliseconds(300), limits: Limits = Limits()) {
        self.directory = directory
        self.debounce = debounce
        self.limits = limits
    }

    /// Returns pending content when available so an explicit load never
    /// regresses to an older disk snapshot during the debounce interval.
    /// A cache miss or incompatible/corrupt file is ordinary and nonfatal.
    func load(tabID: UUID, sessionID: String) -> Snapshot? {
        guard !sessionID.isEmpty else { return nil }
        if let snapshot = pending[tabID]?() {
            return snapshot.sessionID == sessionID ? bounded(snapshot)?.snapshot : nil
        }
        let url = file(tabID)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= max(0, limits.maximumFileBytes),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Snapshot.self, from: data),
              decoded.version == Snapshot.currentVersion,
              decoded.sessionID == sessionID,
              decoded.order.count <= max(0, limits.maximumEntries),
              decoded.entries.count <= max(0, limits.maximumEntries)
        else { return nil }
        return Snapshot(
            sessionID: decoded.sessionID,
            updatedAt: decoded.updatedAt,
            order: decoded.order,
            entries: decoded.entries,
            planFilePath: decoded.planFilePath
        )
    }

    /// Coalesces streaming bursts; a new session replaces this tab's old
    /// snapshot rather than appending to another conversation's history.
    func schedule(tabID: UUID, snapshot: Snapshot) {
        schedule(tabID: tabID, readSnapshot: { snapshot })
    }

    /// Defers building the snapshot until a load, flush, or debounced commit.
    func schedule(tabID: UUID, readSnapshot: @escaping @Sendable () -> Snapshot) {
        writes.removeValue(forKey: tabID)?.cancel()
        let revision = UUID()
        revisions[tabID] = revision
        pending[tabID] = readSnapshot
        let debounce = debounce
        writes[tabID] = Task { [weak self] in
            do { try await Task.sleep(for: debounce) } catch { return }
            await self?.commit(tabID: tabID, revision: revision)
        }
    }

    /// Flushes a single tab's pending snapshot, or all pending snapshots when
    /// `tabID` is `nil`. Failures remain cache misses and never fail a turn.
    func flush(tabID: UUID? = nil) {
        let ids = tabID.map { [$0] } ?? Array(pending.keys)
        for id in ids {
            writes.removeValue(forKey: id)?.cancel()
            guard let revision = revisions[id] else { continue }
            commit(tabID: id, revision: revision)
        }
    }

    /// Flushes every pending snapshot across all tabs.
    func flushAll() {
        flush(tabID: nil)
    }

    /// Cancels pending work before deleting so a late debounce cannot
    /// recreate a tab's cache after the conversation is discarded or closed.
    func remove(tabID: UUID) {
        writes.removeValue(forKey: tabID)?.cancel()
        revisions.removeValue(forKey: tabID)
        pending.removeValue(forKey: tabID)
        try? FileManager.default.removeItem(at: file(tabID))
    }

    private func file(_ tabID: UUID) -> URL {
        directory.appending(path: tabID.uuidString + ".json")
    }

    private func commit(tabID: UUID, revision: UUID) {
        guard revisions[tabID] == revision, let snapshot = pending[tabID]?() else { return }
        writes.removeValue(forKey: tabID)
        revisions.removeValue(forKey: tabID)
        pending.removeValue(forKey: tabID)
        guard let bounded = bounded(snapshot) else {
            // An unusably small budget must not leave an older session's file behind.
            try? FileManager.default.removeItem(at: file(tabID))
            return
        }
        do {
            try ensureDirectory()
            try bounded.data.write(to: file(tabID), options: .atomic)
            trimDirectory(keeping: file(tabID))
        } catch {
            // Read-only disks, removed directories, and exhausted storage
            // degrade to no offline history; the live transcript stays intact.
        }
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Retains the newest whole entries in order, normalized with `isLive = false`.
    /// Never truncates markdown or tool payloads into partial data. Images give
    /// up their data before any entry is dropped.
    private func bounded(_ snapshot: Snapshot) -> (snapshot: Snapshot, data: Data)? {
        guard snapshot.version == Snapshot.currentVersion, !snapshot.sessionID.isEmpty else { return nil }
        let ordered = snapshot.orderedEntries
        var capped = Array(ordered.suffix(max(0, limits.maximumEntries)))
        let budget = max(0, min(limits.maximumFileBytes, limits.maximumTotalBytes))
        let encoder = JSONEncoder()
        func encode(_ count: Int) -> (snapshot: Snapshot, data: Data)? {
            let kept = Array(capped.suffix(count))
            let value = Snapshot(
                sessionID: snapshot.sessionID,
                updatedAt: snapshot.updatedAt,
                entries: kept,
                planFilePath: snapshot.planFilePath
            )
            guard let data = try? encoder.encode(value), data.count <= budget else { return nil }
            return (value, data)
        }
        if let entire = encode(capped.count) { return entire }
        guard var best = encode(0) else { return nil }
        capped = Self.fitting(capped, into: budget - best.data.count, encoder: encoder)
        var low = 0, high = capped.count
        while low < high {
            let count = (low + high + 1) / 2
            if let candidate = encode(count) {
                best = candidate
                low = count
            } else {
                high = count - 1
            }
        }
        return best
    }

    /// Keeps the newest entries that fit `budget` without their image data,
    /// then puts back what image data fits, unanswered messages first and then
    /// the newest. Half the budget is held for the unanswered messages' images
    /// and the newest one, or the oldest text would crowd them out. An entry
    /// too large to be kept even alone is skipped.
    private static func fitting(
        _ entries: [AntigravityItemStore.Entry], into budget: Int, encoder: JSONEncoder
    ) -> [AntigravityItemStore.Entry] {
        // An entry's ID is written twice more, as its key and in the order.
        func size(_ entry: AntigravityItemStore.Entry) -> Int {
            let entryBytes = (try? encoder.encode(entry).count) ?? (budget + 1)
            let idBytes = (try? encoder.encode(entry.id).count) ?? (entry.id.utf8.count + 2)
            return entryBytes + 2 * idBytes + 4
        }
        var fitted = entries.map { $0.withoutImageData ?? $0 }
        let sizes = fitted.map(size)
        let withImages = entries.indices.reversed().filter { fitted[$0] != entries[$0] }
        let unanswered = withImages.filter { entries[$0].unanswered != nil }
        let imageData = (unanswered + withImages.filter { entries[$0].unanswered == nil })
            .map { (index: $0, size: size(entries[$0]) - sizes[$0]) }

        var held = 0
        for image in imageData.prefix(unanswered.count + 1) where held + image.size <= budget / 2 { held += image.size }
        var kept: Set<Int> = []
        var total = 0
        for index in entries.indices.reversed() where sizes[index] <= budget {
            guard kept.isEmpty || total + sizes[index] <= budget - held else { break }
            total += sizes[index]
            kept.insert(index)
        }
        for image in imageData where kept.contains(image.index) && total + image.size <= budget {
            fitted[image.index] = entries[image.index]
            total += image.size
        }
        return fitted.indices.filter(kept.contains).map { fitted[$0] }
    }

    private func trimDirectory(keeping newest: URL) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys)
        ) else { return }
        var candidates: [(url: URL, size: Int, date: Date)] = files.compactMap { url in
            guard url.pathExtension == "json",
                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true
            else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        candidates.sort {
            if $0.url == newest { return false }
            if $1.url == newest { return true }
            if $0.date == $1.date { return $0.url.lastPathComponent < $1.url.lastPathComponent }
            return $0.date < $1.date
        }
        var count = candidates.count
        var total = candidates.reduce(0) { $0 + $1.size }
        for candidate in candidates {
            guard count > max(0, limits.maximumFiles) || total > max(0, limits.maximumTotalBytes) else { break }
            do {
                try FileManager.default.removeItem(at: candidate.url)
                count -= 1
                total -= candidate.size
            } catch {}
        }
    }
}
