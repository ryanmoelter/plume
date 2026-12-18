import Foundation
import os

/// Owns the search database's only connection. Every SQLite call runs here,
/// off the main actor. Reading and parsing a transcript happens outside it,
/// in `refresh`, so a search can run between two tabs' writes.
actor ConversationSearchIndex {
    private let url: URL
    private var database: ConversationSearchDatabase?
    /// Set after a failed open. Until then, search is unavailable.
    private var retryOpenAfter: ContinuousClock.Instant?

    nonisolated static let openRetryInterval = Duration.seconds(30)

    /// How many matching messages a search reads at most.
    nonisolated static let hitLimit = 5000

    init(url: URL) {
        self.url = url
    }

    var foldsDiacritics: Bool { openDatabase()?.foldsDiacritics ?? false }

    func fileRecords() -> [UUID: ConversationSearchFileRecord] {
        (try? openDatabase()?.fileRecords()) ?? [:]
    }

    func store(tabID: UUID, file: ConversationSearchFileRecord?, entries: [ConversationSearchEntry]) {
        do {
            try openDatabase()?.replace(tabID: tabID, file: file, entries: entries)
        } catch {
            Log.search.error("Indexing tab \(tabID, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Drops every tab not in `tabIDs`.
    func prune(keeping tabIDs: Set<UUID>) {
        guard let database = openDatabase() else { return }
        do {
            let stale = try database.indexedTabIDs().subtracting(tabIDs)
            if !stale.isEmpty { try database.remove(tabIDs: stale) }
        } catch {
            Log.search.error("Pruning the search index failed: \(String(describing: error), privacy: .public)")
        }
    }

    func indexedTabIDs() -> Set<UUID> {
        (try? openDatabase()?.indexedTabIDs()) ?? []
    }

    /// `tabs` in the order title matches list their tasks.
    func search(_ query: String, tabs: [ConversationSearchTab]) -> ConversationSearchResults {
        guard let database = openDatabase() else { return ConversationSearchResults(query: query) }
        do {
            let hits = try database.matches(query, limit: Self.hitLimit)
            var results = ConversationSearchGrouping.group(hits, query: query, tabs: tabs) { rowIDs in
                (try? database.texts(rowIDs: rowIDs)) ?? [:]
            }
            results.isTruncated = hits.count >= Self.hitLimit
            return results
        } catch {
            Log.search.error("Search failed: \(String(describing: error), privacy: .public)")
            return ConversationSearchResults(query: query)
        }
    }

    private func openDatabase() -> ConversationSearchDatabase? {
        if let database { return database }
        if let retryOpenAfter, ContinuousClock.now < retryOpenAfter { return nil }
        do {
            database = try ConversationSearchDatabase(url: url)
            retryOpenAfter = nil
        } catch {
            retryOpenAfter = .now + Self.openRetryInterval
            Log.search.error("Opening the search index failed: \(String(describing: error), privacy: .public)")
        }
        return database
    }
}

/// Brings the index up to date with the tabs Plume holds.
nonisolated enum ConversationSearchIndexer {
    struct Stats: Equatable, Sendable {
        var checked = 0
        var indexed = 0
        var removed = 0
        var messages = 0
    }

    /// Re-reads each tab whose transcript changed since it was indexed, in
    /// the order given. `progress` gets the number of tabs done so far.
    static func refresh(
        _ tabs: [ConversationSearchTab],
        in index: ConversationSearchIndex,
        now: Date = .now,
        progress: @Sendable (Int) async -> Void = { _ in }
    ) async -> Stats {
        var stats = Stats()
        let records = await index.fileRecords()
        for tab in tabs {
            guard !Task.isCancelled else { break }
            let record = records[tab.tabID]
            stats.checked += 1
            switch plan(for: tab, indexed: record, now: now) {
            case .unchanged:
                break
            case .missing:
                await index.store(tabID: tab.tabID, file: .missing(lookedAt: now), entries: [])
                if record?.isMissing == false { stats.removed += 1 }
            case .read(let path, let fingerprint):
                guard let data = try? Data(contentsOf: URL(filePath: path), options: .mappedIfSafe) else { break }
                let entries = ConversationSearchText.entries(of: TranscriptParser.parse(data).messages)
                await index.store(
                    tabID: tab.tabID, file: ConversationSearchFileRecord(path: path, fingerprint: fingerprint), entries: entries
                )
                stats.indexed += 1
                stats.messages += entries.count
            }
            await progress(stats.checked)
        }
        return stats
    }

    enum Plan: Equatable {
        case unchanged
        /// The tab has no transcript with content: its rows go, and a
        /// missing record takes their place.
        case missing
        case read(path: String, fingerprint: FileFingerprint)
    }

    /// How long a missing record spares a tab the scan of every project
    /// directory. The cheap paths are still checked on every refresh.
    static let missingRescanInterval: TimeInterval = 60 * 60

    static func plan(for tab: ConversationSearchTab, indexed: ConversationSearchFileRecord?, now: Date = .now) -> Plan {
        let missingSince = indexed.flatMap { $0.isMissing ? now.timeIntervalSince1970 - $0.modifiedAt : nil }
        let locates = missingSince.map { !(0..<missingRescanInterval).contains($0) } ?? true
        guard let path = transcriptPath(
                  for: tab, indexedPath: indexed?.isMissing == false ? indexed?.path : nil, locating: locates
              ),
              let fingerprint = FileFingerprint(path: path)
        else { return locates ? .missing : .unchanged }
        if indexed == ConversationSearchFileRecord(path: path, fingerprint: fingerprint) { return .unchanged }
        return .read(path: path, fingerprint: fingerprint)
    }

    /// A transcript moves when its session enters a worktree, so the stored
    /// path is only the first guess. `locating` adds the scan of every
    /// project directory.
    static func transcriptPath(for tab: ConversationSearchTab, indexedPath: String?, locating: Bool = true) -> String? {
        var candidates = [tab.transcriptPath, indexedPath]
        if let directory = tab.workingDirectory, let sessionID = tab.sessionID {
            candidates.append(SessionJSONLReader.transcriptPath(workingDirectory: directory, sessionID: sessionID))
        }
        for candidate in candidates.compactMap({ $0 }) where SessionJSONLReader.hasContent(atPath: candidate) {
            return candidate
        }
        guard locating else { return nil }
        let sessionID = tab.sessionID ?? tab.transcriptPath.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        return sessionID.flatMap { SessionJSONLReader.locateTranscript(sessionID: $0) }
    }
}
