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
    /// Called when a damaged index closes, since it may come back empty.
    private var onDamage: (@Sendable () -> Void)?

    nonisolated static let openRetryInterval = Duration.seconds(30)

    /// How many matching messages a search reads at most.
    nonisolated static let hitLimit = 5000

    init(url: URL) {
        self.url = url
    }

    func setOnDamage(_ handler: @escaping @Sendable () -> Void) {
        onDamage = handler
    }

    var foldsDiacritics: Bool { openDatabase()?.foldsDiacritics ?? false }

    func fileRecords() -> [UUID: ConversationSearchFileRecord] {
        perform("Reading the search index") { try $0.fileRecords() } ?? [:]
    }

    /// Whether the rows were written. A tab whose store failed keeps its old
    /// record, so the next refresh tries it again.
    @discardableResult
    func store(tabID: UUID, file: ConversationSearchFileRecord?, entries: [ConversationSearchEntry]) -> Bool {
        perform("Indexing tab \(tabID)") { try $0.replace(tabID: tabID, file: file, entries: entries) } != nil
    }

    /// Drops every tab not in `tabIDs`.
    func prune(keeping tabIDs: Set<UUID>) {
        perform("Pruning the search index") { database in
            let stale = try database.indexedTabIDs().subtracting(tabIDs)
            if !stale.isEmpty { try database.remove(tabIDs: stale) }
        }
    }

    func indexedTabIDs() -> Set<UUID> {
        perform("Reading the search index") { try $0.indexedTabIDs() } ?? []
    }

    /// `tabs` in the order title matches list their tasks.
    /// Title matches still publish when the database can't be searched.
    func search(_ query: String, tabs: [ConversationSearchTab]) -> ConversationSearchResults {
        let hits = perform("Search") { try $0.matches(query, limit: Self.hitLimit) } ?? []
        var results = ConversationSearchGrouping.group(hits, query: query, tabs: tabs) { rowIDs in
            perform("Reading search hits") { try $0.texts(rowIDs: rowIDs) } ?? [:]
        }
        results.isTruncated = hits.count >= Self.hitLimit
        return results
    }

    /// Nil when the database can't be opened or `body` throws.
    @discardableResult
    private func perform<Result>(_ action: String, _ body: (ConversationSearchDatabase) throws -> Result) -> Result? {
        guard let database = openDatabase() else { return nil }
        do {
            return try body(database)
        } catch {
            Log.search.error("\(action, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            if let error = error as? ConversationSearchDatabase.DatabaseError { discardConnection(after: error) }
            return nil
        }
    }

    /// An I/O error or damaged file outlasts the call that met it, so the
    /// next call opens the index again. A lock or a full disk doesn't.
    private func discardConnection(after error: ConversationSearchDatabase.DatabaseError) {
        guard error.breaksConnection else { return }
        database = nil
        // Opening reads too little of the file to notice most damage.
        if error.isCorrupt { ConversationSearchDatabase.deleteFiles(at: url) }
        onDamage?()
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
        codexHistory: @Sendable (UUID, String) async -> CodexHistoryCache.Snapshot? = CodexRootHistory.read,
        antigravityHistory: @Sendable (UUID, String) async -> AntigravityHistoryCache.Snapshot? = AntigravityRootHistory.read,
        progress: @Sendable (Int) async -> Void = { _ in }
    ) async -> Stats {
        var stats = Stats()
        let records = await index.fileRecords()
        for tab in tabs {
            guard !Task.isCancelled else { break }
            let record = records[tab.tabID]
            stats.checked += 1
            if tab.isHeadlessCodex, let threadID = tab.sessionID {
                let messages = await codexHistory(tab.tabID, threadID)?.entries.compactMap(CodexItemStore.proseMessage)
                await indexSnapshot(
                    tabID: tab.tabID,
                    sourcePath: "codex/" + threadID,
                    messages: messages,
                    indexed: record,
                    in: index,
                    now: now,
                    stats: &stats
                )
                await progress(stats.checked)
                continue
            }
            if tab.isHeadlessAntigravity, let sessionID = tab.sessionID {
                let messages = await antigravityHistory(tab.tabID, sessionID)?.orderedEntries.compactMap(AntigravityItemStore.proseMessage)
                await indexSnapshot(
                    tabID: tab.tabID,
                    sourcePath: "antigravity/" + sessionID,
                    messages: messages,
                    indexed: record,
                    in: index,
                    now: now,
                    stats: &stats
                )
                await progress(stats.checked)
                continue
            }
            switch plan(for: tab, indexed: record, now: now) {
            case .unchanged:
                break
            case .missing:
                let isStored = await index.store(tabID: tab.tabID, file: .missing(lookedAt: now), entries: [])
                if isStored, record?.isMissing == false { stats.removed += 1 }
            case .read(let path, let fingerprint):
                guard let data = try? Data(contentsOf: URL(filePath: path), options: .mappedIfSafe) else { break }
                let entries = ConversationSearchText.entries(of: TranscriptParser.parse(data).messages)
                if await index.store(
                    tabID: tab.tabID, file: ConversationSearchFileRecord(path: path, fingerprint: fingerprint), entries: entries
                ) {
                    stats.indexed += 1
                    stats.messages += entries.count
                }
            }
            await progress(stats.checked)
        }
        return stats
    }

    private static func indexSnapshot(
        tabID: UUID,
        sourcePath: String,
        messages: [ChatMessage]?,
        indexed record: ConversationSearchFileRecord?,
        in index: ConversationSearchIndex,
        now: Date,
        stats: inout Stats
    ) async {
        if let messages {
            let entries = ConversationSearchText.entries(of: messages)
            // A new process rebuilds once. Within a launch, equal prose skips the SQLite rewrite.
            var hash = Hasher()
            for entry in entries {
                hash.combine(entry.messageID)
                hash.combine(entry.role.rawValue)
                hash.combine(entry.text)
            }
            let fingerprint = ConversationSearchFileRecord(
                path: sourcePath,
                size: UInt64(entries.count),
                modifiedAt: 0,
                fileNumber: UInt64(bitPattern: Int64(hash.finalize()))
            )
            if fingerprint != record, await index.store(tabID: tabID, file: fingerprint, entries: entries) {
                stats.indexed += 1
                stats.messages += entries.count
            }
        } else if record?.isMissing != true {
            let isStored = await index.store(tabID: tabID, file: .missing(lookedAt: now), entries: [])
            if isStored, record != nil { stats.removed += 1 }
        }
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
