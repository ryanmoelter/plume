import Foundation
import SQLite3

/// The transcript a tab's rows were read from, so a refresh re-reads only a
/// file that changed.
nonisolated struct ConversationSearchFileRecord: Equatable, Sendable {
    var path: String
    var size: UInt64
    var modifiedAt: Double
    var fileNumber: UInt64

    init(path: String, size: UInt64, modifiedAt: Double, fileNumber: UInt64) {
        self.path = path
        self.size = size
        self.modifiedAt = modifiedAt
        self.fileNumber = fileNumber
    }

    init(path: String, fingerprint: FileFingerprint) {
        self.init(
            path: path,
            size: fingerprint.size,
            modifiedAt: fingerprint.modifiedAt?.timeIntervalSince1970 ?? 0,
            fileNumber: fingerprint.fileNumber
        )
    }

    /// Records that a tab had no transcript with content when it was looked
    /// for at `lookedAt`, so a refresh neither counts it as new nor scans
    /// for it every time.
    static func missing(lookedAt: Date) -> Self {
        Self(path: "", size: 0, modifiedAt: lookedAt.timeIntervalSince1970, fileNumber: 0)
    }

    var isMissing: Bool { path.isEmpty }
}

/// A matching message, without its text.
nonisolated struct ConversationSearchRawHit: Equatable, Sendable {
    var rowID: Int64
    var sourcePath: String? = nil
    var tabID: UUID
    var messageID: String
    var role: ConversationSearchEntry.Role
    var timestamp: Date?
}

/// The on-disk full-text index: one row per message in `entries`, and an
/// external-content FTS5 table over its text with the `trigram` tokenizer,
/// so a match is a case- and diacritic-insensitive substring, as in ⌘F.
///
/// Not thread-safe: `ConversationSearchIndex` owns the only instance.
nonisolated final class ConversationSearchDatabase {
    /// Bumped whenever the schema or the indexed text changes. An index of
    /// any other version is emptied and rebuilt.
    static let schemaVersion: Int32 = 2
    /// FTS5's trigram tokenizer matches nothing shorter.
    static let minimumQueryLength = 3

    let url: URL
    /// False on an SQLite too old for the tokenizer's `remove_diacritics`.
    private(set) var foldsDiacritics = true
    private var db: OpaquePointer?
    private let busyTimeout: Duration

    /// Throws without touching the files when another connection holds the
    /// index longer than `busyTimeout`, so a second instance of the same
    /// build never deletes an index the first is using.
    init(url: URL, busyTimeout: Duration = .seconds(5)) throws {
        self.url = url
        self.busyTimeout = busyTimeout
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try open()
            try prepareSchema()
        } catch let error as DatabaseError where error.isCorrupt {
            // A corrupt index is only a cache: start it over.
            close()
            Self.deleteFiles(at: url)
            try open()
            try createSchema()
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    static func deleteFiles(at url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    // MARK: - Files

    func fileRecord(tabID: UUID) throws -> ConversationSearchFileRecord? {
        let statement = try prepare("SELECT path, size, mtime, inode FROM files WHERE tab_id = ?")
        defer { sqlite3_finalize(statement) }
        bind(tabID.uuidString, at: 1, in: statement)
        guard try nextRow(statement) else { return nil }
        return ConversationSearchFileRecord(
            path: string(statement, 0),
            size: UInt64(bitPattern: sqlite3_column_int64(statement, 1)),
            modifiedAt: sqlite3_column_double(statement, 2),
            fileNumber: UInt64(bitPattern: sqlite3_column_int64(statement, 3))
        )
    }

    func fileRecords() throws -> [UUID: ConversationSearchFileRecord] {
        let statement = try prepare("SELECT tab_id, path, size, mtime, inode FROM files")
        defer { sqlite3_finalize(statement) }
        var records: [UUID: ConversationSearchFileRecord] = [:]
        while try nextRow(statement) {
            guard let id = UUID(uuidString: string(statement, 0)) else { continue }
            records[id] = ConversationSearchFileRecord(
                path: string(statement, 1),
                size: UInt64(bitPattern: sqlite3_column_int64(statement, 2)),
                modifiedAt: sqlite3_column_double(statement, 3),
                fileNumber: UInt64(bitPattern: sqlite3_column_int64(statement, 4))
            )
        }
        return records
    }

    func indexedTabIDs() throws -> Set<UUID> {
        let statement = try prepare("SELECT tab_id FROM files")
        defer { sqlite3_finalize(statement) }
        var ids: Set<UUID> = []
        while try nextRow(statement) {
            if let id = UUID(uuidString: string(statement, 0)) { ids.insert(id) }
        }
        return ids
    }

    /// Replaces every row of `tabID` in one transaction. A nil `file` drops
    /// the tab.
    func replace(tabID: UUID, file: ConversationSearchFileRecord?, entries: [ConversationSearchEntry]) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try remove(tabID: tabID)
            if let file {
                let fileStatement = try prepare("INSERT INTO files (tab_id, path, size, mtime, inode) VALUES (?, ?, ?, ?, ?)")
                defer { sqlite3_finalize(fileStatement) }
                bind(tabID.uuidString, at: 1, in: fileStatement)
                bind(file.path, at: 2, in: fileStatement)
                sqlite3_bind_int64(fileStatement, 3, Int64(bitPattern: file.size))
                sqlite3_bind_double(fileStatement, 4, file.modifiedAt)
                sqlite3_bind_int64(fileStatement, 5, Int64(bitPattern: file.fileNumber))
                try step(fileStatement)

                let entryStatement = try prepare(
                    "INSERT INTO entries (tab_id, message_id, role, ts, text) VALUES (?, ?, ?, ?, ?)"
                )
                defer { sqlite3_finalize(entryStatement) }
                for entry in entries {
                    sqlite3_reset(entryStatement)
                    bind(tabID.uuidString, at: 1, in: entryStatement)
                    bind(entry.messageID, at: 2, in: entryStatement)
                    sqlite3_bind_int(entryStatement, 3, Int32(entry.role.rawValue))
                    if let timestamp = entry.timestamp {
                        sqlite3_bind_double(entryStatement, 4, timestamp.timeIntervalSince1970)
                    } else {
                        sqlite3_bind_null(entryStatement, 4)
                    }
                    bind(entry.text, at: 5, in: entryStatement)
                    try step(entryStatement)
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func remove(tabIDs: some Sequence<UUID>) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            for tabID in tabIDs { try remove(tabID: tabID) }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func remove(tabID: UUID) throws {
        for sql in ["DELETE FROM entries WHERE tab_id = ?", "DELETE FROM files WHERE tab_id = ?"] {
            let statement = try prepare(sql)
            defer { sqlite3_finalize(statement) }
            bind(tabID.uuidString, at: 1, in: statement)
            try step(statement)
        }
    }

    // MARK: - Queries

    /// Every message whose text contains `query`, newest first. Empty for a
    /// query shorter than `minimumQueryLength`.
    func matches(_ query: String, limit: Int) throws -> [ConversationSearchRawHit] {
        guard query.count >= Self.minimumQueryLength else { return [] }
        let statement = try prepare("""
            SELECT e.id, e.tab_id, e.message_id, e.role, e.ts, f.path
            FROM entries_fts JOIN entries e ON e.id = entries_fts.rowid
            JOIN files f ON f.tab_id = e.tab_id
            WHERE entries_fts MATCH ?
            ORDER BY e.ts DESC, e.id DESC
            LIMIT ?
            """)
        defer { sqlite3_finalize(statement) }
        bind(Self.phrase(query), at: 1, in: statement)
        sqlite3_bind_int(statement, 2, Int32(limit))
        var hits: [ConversationSearchRawHit] = []
        while try nextRow(statement) {
            guard let tabID = UUID(uuidString: string(statement, 1)) else { continue }
            hits.append(ConversationSearchRawHit(
                rowID: sqlite3_column_int64(statement, 0),
                sourcePath: string(statement, 5),
                tabID: tabID,
                messageID: string(statement, 2),
                role: ConversationSearchEntry.Role(rawValue: Int(sqlite3_column_int(statement, 3))) ?? .assistant,
                timestamp: sqlite3_column_type(statement, 4) == SQLITE_NULL
                    ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
            ))
        }
        return hits
    }

    func texts(rowIDs: [Int64]) throws -> [Int64: String] {
        guard !rowIDs.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: rowIDs.count).joined(separator: ",")
        let statement = try prepare("SELECT id, text FROM entries WHERE id IN (\(placeholders))")
        defer { sqlite3_finalize(statement) }
        for (index, rowID) in rowIDs.enumerated() {
            sqlite3_bind_int64(statement, Int32(index + 1), rowID)
        }
        var texts: [Int64: String] = [:]
        while try nextRow(statement) {
            texts[sqlite3_column_int64(statement, 0)] = string(statement, 1)
        }
        return texts
    }

    /// The query as one FTS5 string, which the trigram tokenizer matches as
    /// a substring. Quoting keeps FTS5's operators out of it.
    static func phrase(_ query: String) -> String {
        "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: - Schema

    /// Rebuilds the tables inside this connection on a version mismatch,
    /// since another process may hold the files open.
    private func prepareSchema() throws {
        if try userVersion() == Self.schemaVersion, let folds = try tokenizerFoldsDiacritics() {
            foldsDiacritics = folds
            return
        }
        try execute("BEGIN IMMEDIATE")
        do {
            if try userVersion() == Self.schemaVersion, let folds = try tokenizerFoldsDiacritics() {
                foldsDiacritics = folds
            } else {
                try dropSchema()
                try createSchema()
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Virtual tables first, which takes their shadow tables with them.
    private func dropSchema() throws {
        for virtual in [true, false] {
            let statement = try prepare("""
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND (sql LIKE 'CREATE VIRTUAL%') = ?
                """)
            sqlite3_bind_int(statement, 1, virtual ? 1 : 0)
            var names: [String] = []
            do {
                defer { sqlite3_finalize(statement) }
                while try nextRow(statement) { names.append(string(statement, 0)) }
            }
            for name in names {
                try execute("DROP TABLE IF EXISTS \"\(name.replacingOccurrences(of: "\"", with: "\"\""))\"")
            }
        }
    }

    private func createSchema() throws {
        try execute("""
            CREATE TABLE files (
                tab_id TEXT PRIMARY KEY,
                path TEXT NOT NULL,
                size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                inode INTEGER NOT NULL
            );
            CREATE TABLE entries (
                id INTEGER PRIMARY KEY,
                tab_id TEXT NOT NULL,
                message_id TEXT NOT NULL,
                role INTEGER NOT NULL,
                ts REAL,
                text TEXT NOT NULL
            );
            CREATE INDEX entries_tab ON entries (tab_id);
            CREATE TRIGGER entries_ai AFTER INSERT ON entries BEGIN
                INSERT INTO entries_fts (rowid, text) VALUES (new.id, new.text);
            END;
            CREATE TRIGGER entries_ad AFTER DELETE ON entries BEGIN
                INSERT INTO entries_fts (entries_fts, rowid, text) VALUES ('delete', old.id, old.text);
            END;
            """)
        do {
            try createFTS(tokenizer: "trigram remove_diacritics 1")
            foldsDiacritics = true
        } catch {
            try createFTS(tokenizer: "trigram")
            foldsDiacritics = false
        }
        try execute("PRAGMA user_version = \(Self.schemaVersion)")
    }

    private func createFTS(tokenizer: String) throws {
        try execute("""
            CREATE VIRTUAL TABLE entries_fts USING fts5(
                text, content='entries', content_rowid='id', tokenize='\(tokenizer)'
            )
            """)
    }

    /// Nil when the table is missing.
    private func tokenizerFoldsDiacritics() throws -> Bool? {
        let statement = try prepare("SELECT sql FROM sqlite_master WHERE name = 'entries_fts'")
        defer { sqlite3_finalize(statement) }
        guard try nextRow(statement) else { return nil }
        return string(statement, 0).contains("remove_diacritics")
    }

    private func userVersion() throws -> Int32 {
        let statement = try prepare("PRAGMA user_version")
        defer { sqlite3_finalize(statement) }
        guard try nextRow(statement) else { return 0 }
        return sqlite3_column_int(statement, 0)
    }

    // MARK: - SQLite

    struct DatabaseError: Error, CustomStringConvertible {
        /// SQLite's primary result code.
        let code: Int32
        let message: String
        var description: String { message }

        var isCorrupt: Bool { code == SQLITE_CORRUPT || code == SQLITE_NOTADB }

        /// Whether the connection that met it can't be used again.
        var breaksConnection: Bool { isCorrupt || code == SQLITE_IOERR || code == SQLITE_CANTOPEN }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func open() throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let result = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard result == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            throw DatabaseError(code: result & 0xff, message: message)
        }
        db = handle
        let (seconds, attoseconds) = busyTimeout.components
        sqlite3_busy_timeout(handle, Int32(clamping: seconds * 1000 + attoseconds / 1_000_000_000_000_000))
        try execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;")
    }

    private func close() {
        sqlite3_close(db)
        db = nil
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw lastError() }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError() }
        return statement
    }

    private func step(_ statement: OpaquePointer?) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError() }
    }

    /// False at the end of the rows. A failed read throws, since the rows so
    /// far would otherwise pass for all of them.
    private func nextRow(_ statement: OpaquePointer?) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: true
        case SQLITE_DONE: false
        default: throw lastError()
        }
    }

    private func bind(_ text: String, at index: Int32, in statement: OpaquePointer?) {
        sqlite3_bind_text(statement, index, text, -1, Self.transient)
    }

    private func string(_ statement: OpaquePointer?, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private func lastError() -> DatabaseError {
        guard let db else { return DatabaseError(code: SQLITE_MISUSE, message: "closed") }
        return DatabaseError(code: sqlite3_errcode(db) & 0xff, message: String(cString: sqlite3_errmsg(db)))
    }
}
