import Foundation
import os
import SQLite3
import SwiftData
import SwiftUI
import Testing
@testable import Plume

/// The text the index stores is what ⌘F searches: prose and code in
/// prompts and replies, without markdown syntax.
struct ConversationSearchTextTests {
    @Test func dropsMarkdownSyntaxAndKeepsCode() {
        let text = ConversationSearchText.plainText(ofMarkdown: """
            # A **bold** title

            See [the docs](https://example.com) and `inline` code.

            - first item
            - second *item*

            ```swift
            let answer = 42
            ```
            """)
        #expect(text == "A bold title\nSee the docs and inline code.\nfirst item\nsecond item\nlet answer = 42")
    }

    @Test func keepsOnlyUserAndAssistantProse() {
        let call = ToolCall(id: "t", name: "Bash", summary: ToolCallSummary(name: "Bash", detail: "ls"), input: .json("{}"), result: "tool output")
        let messages = [
            ChatMessage(id: "u", role: .user, blocks: [.markdown("A prompt"), .injected(.systemNote, text: "a note")], timestamp: nil),
            ChatMessage(id: "a", role: .assistant, blocks: [.thinking("hmm"), .markdown("A reply"), .toolCall(call)], timestamp: nil),
            ChatMessage(id: "n", role: .notice, blocks: [.markdown("A notice")], timestamp: nil),
            ChatMessage(id: "t", role: .assistant, blocks: [.toolCall(call)], timestamp: nil),
        ]
        let entries = ConversationSearchText.entries(of: messages)
        #expect(entries.map(\.messageID) == ["u", "a"])
        #expect(entries.map(\.text) == ["A prompt", "A reply"])
        #expect(entries.map(\.role) == [.user, .assistant])
    }

    @Test func keepsSlashCommandsAndMessagesBetweenAgents() {
        #expect(ConversationSearchText.entries(of: agentProseMessages()).map(\.text) == ["/review the branch", "A received note", "A sent note"])
    }
}

/// A slash command, a message from another agent and a message sent to one.
private func agentProseMessages() -> [ChatMessage] {
    var call = ToolCall(id: "s", name: "SendMessage", summary: ToolCallSummary(name: "SendMessage"), input: .json("{}"), result: "Sent.")
    call.agentMessageSend = AgentMessageSend(name: "SendMessage", input: ["to": .string("helper"), "message": .string("A **sent** note")])
    return [
        ChatMessage(id: "c", role: .user, blocks: [.injected(.slashCommand(name: "review", arguments: "the branch"), text: "")], timestamp: nil),
        ChatMessage(id: "r", role: .user, blocks: [.injected(.agentMessage(name: "helper"), text: "A received note")], timestamp: nil),
        ChatMessage(id: "s", role: .assistant, blocks: [.toolCall(call)], timestamp: nil),
    ]
}

struct ConversationSearchSnippetTests {
    @Test func marksTheMatchInTheFlattenedText() {
        let snippet = ConversationSearchSnippet.make(text: "Find the\nneedle here", query: "NEEDLE")
        #expect(snippet.text == "Find the needle here")
        #expect(snippet.match == 9..<15)
    }

    @Test func cutsLongContextAtAWordWithAnEllipsis() throws {
        let text = String(repeating: "word ", count: 20) + "needle" + String(repeating: " tail", count: 60)
        let snippet = ConversationSearchSnippet.make(text: text, query: "needle")
        #expect(snippet.text.hasPrefix("…word"))
        #expect(snippet.text.hasSuffix("…"))
        let match = try #require(snippet.match)
        let shown = (snippet.text as NSString).substring(with: NSRange(location: match.lowerBound, length: match.count))
        #expect(shown == "needle")
        #expect(match.lowerBound <= ConversationSearchSnippet.leadingContext + 1)
    }

    @Test func matchesAcrossDiacritics() {
        #expect(ConversationSearchSnippet.make(text: "un café noir", query: "cafe").match == 3..<7)
    }
}

struct ConversationSearchGroupingTests {
    private let liveTask = UUID()
    private let otherTask = UUID()
    private let archivedTask = UUID()
    private let liveTab = UUID()
    private let secondTab = UUID()
    private let otherTab = UUID()
    private let archivedTab = UUID()

    private var tabs: [ConversationSearchTab] {
        [
            tab(liveTab, task: liveTask, title: "Live", namesTab: true),
            tab(secondTab, task: liveTask, title: "Live", namesTab: true),
            tab(otherTab, task: otherTask, title: "Other"),
            tab(archivedTab, task: archivedTask, title: "Old", archived: true),
        ]
    }

    private func tab(_ id: UUID, task: UUID, title: String, archived: Bool = false, namesTab: Bool = false) -> ConversationSearchTab {
        ConversationSearchTab(
            tabID: id, taskID: task, taskTitle: title, tabTitle: "Tab \(id.uuidString.prefix(4))",
            isArchived: archived, namesTab: namesTab, showsChat: true
        )
    }

    private func hit(_ row: Int64, _ tab: UUID, at seconds: Double?) -> ConversationSearchRawHit {
        ConversationSearchRawHit(
            rowID: row, tabID: tab, messageID: "m\(row)", role: .assistant,
            timestamp: seconds.map { Date(timeIntervalSince1970: $0) }
        )
    }

    @Test func groupsByTaskNewestFirstWithArchivedLast() {
        let results = ConversationSearchGrouping.group(
            [
                hit(1, archivedTab, at: 900),
                hit(2, liveTab, at: 100),
                hit(3, otherTab, at: 500),
                hit(4, secondTab, at: 300),
                hit(5, UUID(), at: 1000),
            ],
            query: "needle", tabs: tabs
        ) { ids in Dictionary(uniqueKeysWithValues: ids.map { ($0, "a needle \($0)") }) }
        #expect(results.live.map(\.taskTitle) == ["Other", "Live"])
        #expect(results.archived.map(\.taskTitle) == ["Old"])
        #expect(results.live[1].hits.map(\.messageID) == ["m4", "m2"])
        #expect(results.live[1].hits.allSatisfy { $0.tabTitle != nil })
        #expect(results.live[0].hits[0].tabTitle == nil)
        #expect(results.live[0].hits[0].snippet.text == "a needle 3")
    }

    @Test func showsThreeHitsPerTaskAndCountsTheRest() {
        let hits = (1...5).map { hit(Int64($0), liveTab, at: Double($0)) }
        let results = ConversationSearchGrouping.group(hits, query: "x", tabs: tabs) { _ in [:] }
        #expect(results.live[0].hits.map(\.messageID) == ["m5", "m4", "m3"])
        #expect(results.live[0].moreCount == 2)
        #expect(results.rows.map(\.id).last == "more/\(liveTask.uuidString)")
        #expect(results.hit(for: .more(liveTask))?.messageID == "m5")
    }

    @Test func aTitleMatchLeadsItsTaskAndATitleOnlyTaskIsFound() {
        let named = UUID()
        let namedTask = UUID()
        var tabs = tabs
        tabs.insert(tab(named, task: namedTask, title: "Fix the Needle parser"), at: 0)
        tabs[1].tabTitle = "needle hunt"
        let results = ConversationSearchGrouping.group(
            [hit(1, otherTab, at: 900), hit(2, liveTab, at: 100)],
            query: "needle", tabs: tabs
        ) { ids in Dictionary(uniqueKeysWithValues: ids.map { ($0, "a needle \($0)") }) }

        #expect(results.live.map(\.taskID) == [namedTask, liveTask, otherTask])
        let titleOnly = results.live[0]
        #expect(titleOnly.taskTitleMatch == 8..<14)
        #expect(titleOnly.hits.isEmpty)
        #expect(titleOnly.titleHits.map(\.tabID) == [named])
        #expect(titleOnly.titleHits[0].messageID == nil)
        #expect(titleOnly.titleHits[0].snippet.match == nil)

        let tabTitle = results.live[1]
        #expect(tabTitle.taskTitleMatch == nil)
        #expect(tabTitle.titleHits.map(\.tabID) == [liveTab])
        #expect(tabTitle.titleHits[0].snippet == ConversationSearchSnippet(text: "needle hunt", match: 0..<6))
        #expect(tabTitle.hits.map(\.messageID) == ["m2"])
        #expect(results.rows.map(\.id).prefix(3) == ["title/\(named.uuidString)", "title/\(liveTab.uuidString)", "\(liveTab.uuidString)/m2"])
    }

    @Test func antigravitySourcePathMatchesCurrentSessionOnly() {
        var antigravityTab = tab(liveTab, task: liveTask, title: "AG")
        antigravityTab.isHeadlessAntigravity = true
        antigravityTab.sessionID = "sess-current"

        var codexTab = tab(secondTab, task: otherTask, title: "Codex")
        codexTab.isHeadlessCodex = true
        codexTab.sessionID = "thread-1"

        let claudeTab = tab(otherTab, task: archivedTask, title: "Claude")

        let hits = [
            ConversationSearchRawHit(rowID: 1, sourcePath: "antigravity/sess-current", tabID: liveTab, messageID: "assistant-1", role: .assistant, timestamp: nil),
            ConversationSearchRawHit(rowID: 2, sourcePath: "antigravity/sess-old", tabID: liveTab, messageID: "assistant-old", role: .assistant, timestamp: nil),
            ConversationSearchRawHit(rowID: 3, sourcePath: "codex/sess-current", tabID: liveTab, messageID: "wrong-provider", role: .assistant, timestamp: nil),
            ConversationSearchRawHit(rowID: 4, sourcePath: "antigravity/thread-1", tabID: secondTab, messageID: "ag-on-codex", role: .assistant, timestamp: nil),
            ConversationSearchRawHit(rowID: 5, sourcePath: "antigravity/sess-current", tabID: otherTab, messageID: "ag-on-claude", role: .assistant, timestamp: nil)
        ]

        let results = ConversationSearchGrouping.group(
            hits,
            query: "needle",
            tabs: [antigravityTab, codexTab, claudeTab]
        ) { ids in Dictionary(uniqueKeysWithValues: ids.map { ($0, "a needle \($0)") }) }

        #expect(results.live.map(\.taskID) == [liveTask])
        #expect(results.live.first?.hits.compactMap(\.messageID) == ["assistant-1"])
        #expect(results.archived.isEmpty)
    }
}

/// The on-disk index, in a temporary directory.
struct ConversationSearchDatabaseTests {
    private let directory = FileManager.default.temporaryDirectory
        .appending(path: "conversation-search-\(UUID().uuidString)")
    private var url: URL { directory.appending(path: "index.sqlite") }

    private func entry(_ id: String, _ text: String, at seconds: Double = 0) -> ConversationSearchEntry {
        ConversationSearchEntry(messageID: id, role: .assistant, timestamp: Date(timeIntervalSince1970: seconds), text: text)
    }

    private let file = ConversationSearchFileRecord(path: "/x.jsonl", size: 1, modifiedAt: 2, fileNumber: 3)

    @Test func matchesSubstringsIgnoringCaseAndDiacritics() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try ConversationSearchDatabase(url: url)
        #expect(database.foldsDiacritics)
        let tab = UUID()
        try database.replace(tabID: tab, file: file, entries: [
            entry("a", "Un CAFÉ noir", at: 1),
            entry("b", "the haystack", at: 2),
            entry("c", "a café au lait", at: 3),
        ])
        #expect(try database.matches("cafe", limit: 10).map(\.messageID) == ["c", "a"])
        #expect(try database.matches("aysta", limit: 10).map(\.messageID) == ["b"])
        #expect(try database.matches("é n", limit: 10).map(\.messageID) == ["a"])
        #expect(try database.matches("ca", limit: 10).isEmpty)
        #expect(try database.matches("\"quoted\" OR x", limit: 10).isEmpty)
    }

    @Test func replacingATabDropsItsOldRows() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try ConversationSearchDatabase(url: url)
        let tab = UUID()
        let other = UUID()
        try database.replace(tabID: tab, file: file, entries: [entry("a", "old needle")])
        try database.replace(tabID: other, file: file, entries: [entry("o", "other needle")])
        try database.replace(tabID: tab, file: file, entries: [entry("b", "new needle")])
        #expect(Set(try database.matches("needle", limit: 10).map(\.messageID)) == ["b", "o"])
        try database.remove(tabIDs: [other])
        #expect(try database.matches("needle", limit: 10).map(\.messageID) == ["b"])
        #expect(try database.indexedTabIDs() == [tab])
        #expect(try database.fileRecord(tabID: tab) == file)
    }

    @Test func readsBackSizesAndInodesPastInt64Max() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try ConversationSearchDatabase(url: url)
        let tab = UUID()
        let large = ConversationSearchFileRecord(path: "/x.jsonl", size: .max, modifiedAt: 2, fileNumber: UInt64(Int64.max) + 1)
        try database.replace(tabID: tab, file: large, entries: [])
        #expect(try database.fileRecord(tabID: tab) == large)
        #expect(try database.fileRecords()[tab] == large)
    }

    @Test func anIndexOfAnotherSchemaVersionIsRebuilt() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let tab = UUID()
        do {
            let database = try ConversationSearchDatabase(url: url)
            try database.replace(tabID: tab, file: file, entries: [entry("a", "needle")])
        }
        var handle: OpaquePointer?
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "PRAGMA user_version = 999", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        let fileNumber = try fileNumber(of: url)

        let reopened = try ConversationSearchDatabase(url: url)
        #expect(try reopened.indexedTabIDs().isEmpty)
        #expect(try reopened.matches("needle", limit: 10).isEmpty)
        try reopened.replace(tabID: tab, file: file, entries: [entry("b", "needle")])
        #expect(try reopened.matches("needle", limit: 10).map(\.messageID) == ["b"])
        #expect(try self.fileNumber(of: url) == fileNumber)
    }

    @Test func anIndexAnotherConnectionHoldsIsLeftAlone() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let tab = UUID()
        do {
            let database = try ConversationSearchDatabase(url: url)
            try database.replace(tabID: tab, file: file, entries: [entry("a", "needle")])
        }
        var holder: OpaquePointer?
        #expect(sqlite3_open(url.path, &holder) == SQLITE_OK)
        #expect(sqlite3_exec(holder, "PRAGMA locking_mode = EXCLUSIVE; BEGIN EXCLUSIVE; DELETE FROM files;", nil, nil, nil) == SQLITE_OK)

        #expect {
            try ConversationSearchDatabase(url: url, busyTimeout: .milliseconds(50))
        } throws: { error in
            guard let error = error as? ConversationSearchDatabase.DatabaseError else { return false }
            return !error.isCorrupt
        }
        #expect(FileManager.default.fileExists(atPath: url.path))

        #expect(sqlite3_exec(holder, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(holder)
        let reopened = try ConversationSearchDatabase(url: url)
        #expect(try reopened.indexedTabIDs() == [tab])
        #expect(try reopened.matches("needle", limit: 10).map(\.messageID) == ["a"])
    }

    private func fileNumber(of url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
    }

    @Test func aCorruptIndexIsRebuilt() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: url)
        let database = try ConversationSearchDatabase(url: url)
        try database.replace(tabID: UUID(), file: file, entries: [entry("a", "needle")])
        #expect(try database.matches("needle", limit: 10).count == 1)
    }
}

/// Refreshing reads a tab's transcript only when its file changed.
struct ConversationSearchIndexerTests {
    private let directory = FileManager.default.temporaryDirectory
        .appending(path: "conversation-search-\(UUID().uuidString)")

    private func userLine(_ text: String) -> String {
        #"{"type":"user","uuid":"\#(UUID().uuidString)","timestamp":"2026-01-01T00:00:00Z","isSidechain":false,"message":{"role":"user","content":"\#(text)"}}"# + "\n"
    }

    private func assistantLine(_ text: String) -> String {
        #"{"type":"assistant","uuid":"\#(UUID().uuidString)","timestamp":"2026-01-01T00:00:01Z","isSidechain":false,"message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"\#(text)"}]}}"# + "\n"
    }

    private func tab(_ id: UUID = UUID(), path: String?) -> ConversationSearchTab {
        ConversationSearchTab(
            tabID: id, taskID: UUID(), taskTitle: "Task", tabTitle: "Tab", isArchived: false, namesTab: false,
            showsChat: true, transcriptPath: path, sessionID: nil, workingDirectory: nil
        )
    }

    private func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(filePath: path))
    }

    @MainActor @Test func codexIndexesTheCurrentRootAndEvictsExpiredHistory() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = ConversationSearchIndex(url: directory.appending(path: "index.sqlite"))
        let cacheFolder = directory.appending(path: "cache")
        let writer = CodexHistoryCache(directory: cacheFolder)
        let reader = CodexHistoryCache(directory: cacheFolder)
        let store = CodexItemStore()
        var tab = tab(path: nil)
        tab.isHeadlessCodex = true
        tab.sessionID = "root"
        tab.isArchived = true
        let reply: JSONValue = .object(["type": .string("agentMessage"), "id": .string("same"), "text": .string("Saved needle")])
        let entries = ["one", "two"].map { turn in
            CodexHistoryCache.Entry(stableID: turn + "#same", turnID: turn, item: reply)
        }
        await writer.schedule(tabID: tab.tabID, snapshot: .init(threadID: "root", entries: entries))
        await writer.flush()
        let load: @Sendable (UUID, String) async -> CodexHistoryCache.Snapshot? = { id, thread in
            await CodexRootHistory.read(tabID: id, threadID: thread, store: store, cache: reader)
        }

        _ = await ConversationSearchIndexer.refresh([tab], in: index, codexHistory: load)
        let archived = await index.search("needle", tabs: [tab])
        #expect(archived.archived.first?.hits.compactMap(\.messageID) == ["two#same", "one#same"])

        tab.sessionID = "new"
        tab.isArchived = false
        #expect(await index.search("needle", tabs: [tab]).isEmpty)
        store.bind(tabID: tab.tabID, threadID: "new")
        store.upsert(tabID: tab.tabID, item: reply, turnID: "live")
        _ = await ConversationSearchIndexer.refresh([tab], in: index, codexHistory: load)
        #expect(await index.search("needle", tabs: [tab]).live.first?.hits.first?.messageID == "live#same")

        store.forget(tabID: tab.tabID)
        _ = await ConversationSearchIndexer.refresh([tab], in: index, codexHistory: load)
        #expect(await index.search("needle", tabs: [tab]).isEmpty)
    }

    @MainActor @Test func antigravityIndexesOfflineCacheLiveStoreIncrementalUpdatesAndEviction() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = ConversationSearchIndex(url: directory.appending(path: "index.sqlite"))
        let cacheFolder = directory.appending(path: "ag-cache")
        let writer = AntigravityHistoryCache(directory: cacheFolder, debounce: .neverInATest)
        let reader = AntigravityHistoryCache(directory: cacheFolder, debounce: .neverInATest)
        let store = AntigravityItemStore()

        var tab = tab(path: nil)
        tab.isHeadlessAntigravity = true
        tab.sessionID = "sess-1"
        tab.isArchived = true

        let toolSnapshot = AntigravityItemStore.ToolCallSnapshot(
            id: "call-1",
            title: "Bash",
            rawToolName: "run_command",
            kind: "execute",
            status: "completed",
            content: [],
            diffs: [],
            locations: [],
            rawInput: .object(["command": .string("echo hidden needle")]),
            rawOutput: .string("tool output needle"),
            workflowRunID: nil,
            planMarkdown: nil,
            planFilePath: nil
        )
        let cachedEntries: [AntigravityItemStore.Entry] = [
            .init(id: "user-1", kind: .user(blocks: [.markdown("First cached needle")]), isLive: false),
            .init(id: "thought-1", kind: .thought(text: "Secret thinking needle"), isLive: false),
            .init(id: "call-1", kind: .toolCall(toolSnapshot), isLive: false),
            .init(id: "plan-1", kind: .plan(entries: [.init(content: "Ship needle plan", status: "in_progress", priority: nil)]), isLive: false),
            .init(id: "assistant-1", kind: .assistantText(text: "Second cached needle", images: []), isLive: false)
        ]
        await writer.schedule(tabID: tab.tabID, snapshot: .init(sessionID: "sess-1", entries: cachedEntries))
        await writer.flush()

        let load: @Sendable (UUID, String) async -> AntigravityHistoryCache.Snapshot? = { id, sessionID in
            await AntigravityRootHistory.read(tabID: id, sessionID: sessionID, store: store, cache: reader)
        }

        // 1. Offline cache indexing skips thoughts and tool calls, keeping user, plan, and assistant prose newest-first.
        let first = await ConversationSearchIndexer.refresh([tab], in: index, antigravityHistory: load)
        #expect(first.indexed == 1)
        #expect(first.messages == 3)
        let archived = await index.search("needle", tabs: [tab])
        #expect(archived.archived.first?.hits.compactMap(\.messageID) == ["assistant-1", "plan-1", "user-1"])
        #expect(await index.search("Secret thinking", tabs: [tab]).isEmpty)
        #expect(await index.search("tool output", tabs: [tab]).isEmpty)

        // 2. Unchanged refresh skips SQLite rewrite.
        let unchanged = await ConversationSearchIndexer.refresh([tab], in: index, antigravityHistory: load)
        #expect(unchanged.indexed == 0)

        // 3. Live store wins over offline cache for the bound session and re-indexes incrementally.
        tab.isArchived = false
        store.bind(tabID: tab.tabID, sessionID: "sess-1")
        store.recordUserMessage(tabID: tab.tabID, blocks: [.text("Live prompt needle")], id: "user-live")
        let liveFirst = await ConversationSearchIndexer.refresh([tab], in: index, antigravityHistory: load)
        #expect(liveFirst.indexed == 1)
        #expect(await index.search("needle", tabs: [tab]).live.first?.hits.compactMap(\.messageID) == ["user-live"])

        // Adding only a thought does not change prose, so SQLite rewrite is skipped.
        store.applySessionUpdate(tabID: tab.tabID, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Thought needle")])
        ]))
        let thoughtOnly = await ConversationSearchIndexer.refresh([tab], in: index, antigravityHistory: load)
        #expect(thoughtOnly.indexed == 0)

        // Adding an assistant reply triggers an incremental update.
        store.applySessionUpdate(tabID: tab.tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Live reply needle")])
        ]))
        let liveSecond = await ConversationSearchIndexer.refresh([tab], in: index, antigravityHistory: load)
        #expect(liveSecond.indexed == 1)
        let liveIDs = await index.search("needle", tabs: [tab]).live.first?.hits.compactMap(\.messageID)
        #expect(liveIDs?.count == 2)
        #expect(liveIDs?.last == "user-live")

        // 4. Switching sessionID immediately hides old session hits before refresh, and indexes the new session after.
        tab.sessionID = "sess-2"
        #expect(await index.search("needle", tabs: [tab]).isEmpty)
        store.bind(tabID: tab.tabID, sessionID: "sess-2")
        store.recordUserMessage(tabID: tab.tabID, blocks: [.text("Fresh session needle")], id: "user-fresh")
        let switched = await ConversationSearchIndexer.refresh([tab], in: index, antigravityHistory: load)
        #expect(switched.indexed == 1)
        #expect(await index.search("needle", tabs: [tab]).live.first?.hits.compactMap(\.messageID) == ["user-fresh"])

        // 5. Clearing / forgetting removes entries from the index on refresh.
        store.forget(tabID: tab.tabID)
        let evicted = await ConversationSearchIndexer.refresh([tab], in: index, antigravityHistory: load)
        #expect(evicted.removed == 1)
        #expect(await index.search("needle", tabs: [tab]).isEmpty)
    }

    @Test func indexesOnceThenOnlyWhatChanged() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = ConversationSearchIndex(url: directory.appending(path: "index.sqlite"))
        let path = directory.appending(path: "session.jsonl").path
        try write(userLine("Where is the needle?") + assistantLine("In the haystack."), to: path)
        let tab = tab(path: path)
        let tabs = [tab]

        let first = await ConversationSearchIndexer.refresh([tab], in: index)
        #expect(first.indexed == 1)
        #expect(first.messages == 2)
        #expect(await index.search("needle", tabs: tabs).live.first?.hits.count == 1)

        let second = await ConversationSearchIndexer.refresh([tab], in: index)
        #expect(second.indexed == 0)

        try write(userLine("Where is the needle?") + assistantLine("Found the needle."), to: path)
        let third = await ConversationSearchIndexer.refresh([tab], in: index)
        #expect(third.indexed == 1)
        let results = await index.search("needle", tabs: tabs)
        #expect(results.live.first?.hits.count == 2)
        #expect(await index.search("haystack", tabs: tabs).isEmpty)
    }

    private func execute(_ sql: String, on url: URL) {
        var handle: OpaquePointer?
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
    }

    @Test func aFailedStoreIsNotCountedAndIsTriedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "index.sqlite")
        let index = ConversationSearchIndex(url: url)
        let path = directory.appending(path: "session.jsonl").path
        try write(userLine("needle"), to: path)
        let tab = tab(path: path)
        #expect(await index.indexedTabIDs().isEmpty)
        execute("CREATE TRIGGER refuse BEFORE INSERT ON files BEGIN SELECT RAISE(ABORT, 'refused'); END", on: url)

        let failed = await ConversationSearchIndexer.refresh([tab], in: index)
        #expect(failed.checked == 1)
        #expect(failed.indexed == 0)
        #expect(failed.messages == 0)

        execute("DROP TRIGGER refuse", on: url)
        #expect(await ConversationSearchIndexer.refresh([tab], in: index).indexed == 1)
        #expect(await index.search("needle", tabs: [tab]).live.count == 1)
    }

    enum Damage: CaseIterable {
        /// Reads past the end of the log are `SQLITE_IOERR_SHORT_READ`.
        case truncatedLog
        case overwrittenFiles
    }

    @Test(arguments: Damage.allCases)
    func anIndexDamagedWhileOpenComesBackWithoutARelaunch(_ damage: Damage) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "index.sqlite")
        let index = ConversationSearchIndex(url: url)
        let paths = ["a", "b"].map { directory.appending(path: "\($0).jsonl").path }
        for path in paths { try write(userLine("needle"), to: path) }
        let tabs = paths.map { tab(path: $0) }
        _ = await ConversationSearchIndexer.refresh(tabs, in: index)
        #expect(await index.search("needle", tabs: tabs).live.count == 2)

        // Another connection's write makes the open one drop its cached pages.
        execute("UPDATE files SET mtime = mtime + 1", on: url)
        switch damage {
        case .truncatedLog:
            #expect(truncate(url.path + "-wal", 0) == 0)
        case .overwrittenFiles:
            for suffix in ["", "-wal"] {
                let handle = try FileHandle(forWritingTo: URL(filePath: url.path + suffix))
                let size = try handle.seekToEnd()
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: Data(repeating: 0x5A, count: Int(size)))
                try handle.close()
            }
        }

        // The first refresh can meet the damage, and the next refills the index.
        for _ in 0..<2 { _ = await ConversationSearchIndexer.refresh(tabs, in: index) }

        #expect(await index.indexedTabIDs() == Set(tabs.map(\.tabID)))
        #expect(await index.search("needle", tabs: tabs).live.count == 2)
    }

    @MainActor @Test(.hangGuard) func aDamagedIndexRefillsItself() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "index.sqlite")
        let index = ConversationSearchIndex(url: url)
        let path = directory.appending(path: "a.jsonl").path
        try write(userLine("needle"), to: path)
        let tab = tab(path: path)
        let service = ConversationSearchService(index: index, launchRefreshDelay: .zero, repairInterval: .seconds(1))
        service.install { [tab] }
        await service.refreshJob?.value
        #expect(await index.search("needle", tabs: [tab]).live.count == 1)

        // The second time falls inside the interval, so its repair waits.
        for _ in 0..<2 {
            execute("UPDATE files SET mtime = mtime + 1", on: url)
            for suffix in ["", "-wal"] {
                let handle = try FileHandle(forWritingTo: URL(filePath: url.path + suffix))
                let size = try handle.seekToEnd()
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: Data(repeating: 0x5A, count: Int(size)))
                try handle.close()
            }
            #expect(await index.indexedTabIDs().isEmpty)

            while await index.indexedTabIDs() != [tab.tabID] { try await Task.sleep(for: .milliseconds(20)) }
            await service.refreshJob?.value
            #expect(await index.search("needle", tabs: [tab]).live.count == 1)
        }
    }

    @Test func dropsTabsThatAreGoneAndTabsWhoseTranscriptIsGone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = ConversationSearchIndex(url: directory.appending(path: "index.sqlite"))
        let kept = directory.appending(path: "kept.jsonl").path
        let lost = directory.appending(path: "lost.jsonl").path
        let closed = directory.appending(path: "closed.jsonl").path
        for path in [kept, lost, closed] { try write(userLine("needle"), to: path) }
        let keptTab = tab(path: kept)
        let lostTab = tab(path: lost)
        let closedTab = tab(path: closed)
        _ = await ConversationSearchIndexer.refresh([keptTab, lostTab, closedTab], in: index)
        #expect(await index.indexedTabIDs() == [keptTab.tabID, lostTab.tabID, closedTab.tabID])

        try FileManager.default.removeItem(atPath: lost)
        await index.prune(keeping: [keptTab.tabID, lostTab.tabID])
        let stats = await ConversationSearchIndexer.refresh([keptTab, lostTab], in: index)
        #expect(stats.removed == 1)
        #expect(await index.indexedTabIDs() == [keptTab.tabID, lostTab.tabID])
        #expect(await index.fileRecords()[lostTab.tabID]?.isMissing == true)
        #expect(await index.search("needle", tabs: [keptTab, lostTab]).live.count == 1)
    }

    @Test func aTabWithNoTranscriptIsRecordedAndScannedForOnlyNowAndThen() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = ConversationSearchIndex(url: directory.appending(path: "index.sqlite"))
        let path = directory.appending(path: "empty.jsonl").path
        try write("", to: path)
        let empty = tab(path: path)
        let start = Date(timeIntervalSince1970: 1_000_000)

        let first = await ConversationSearchIndexer.refresh([empty], in: index, now: start)
        #expect(first.removed == 0)
        let record = try #require(await index.fileRecords()[empty.tabID])
        #expect(record.isMissing)
        #expect(await index.indexedTabIDs() == [empty.tabID])

        let soon = start.addingTimeInterval(60)
        #expect(ConversationSearchIndexer.plan(for: empty, indexed: record, now: soon) == .unchanged)
        let later = start.addingTimeInterval(ConversationSearchIndexer.missingRescanInterval)
        #expect(ConversationSearchIndexer.plan(for: empty, indexed: record, now: later) == .missing)

        try write(userLine("needle"), to: path)
        guard case .read = ConversationSearchIndexer.plan(for: empty, indexed: record, now: soon) else {
            Issue.record("A transcript at the tab's own path is read whatever the missing record says")
            return
        }
    }

    @Test func followsATranscriptToWhereTheIndexLastFoundIt() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let moved = directory.appending(path: "moved.jsonl").path
        try write(userLine("needle"), to: moved)
        let tab = tab(path: directory.appending(path: "original.jsonl").path)
        let path = ConversationSearchIndexer.transcriptPath(for: tab, indexedPath: moved)
        #expect(path == moved)
    }
}

/// Each window's model keeps its own query, results, focus and navigation,
/// and searches through one shared index.
@MainActor
@Suite(.hangGuard)
struct ConversationSearchModelTests {
    private let directory = FileManager.default.temporaryDirectory
        .appending(path: "conversation-search-\(UUID().uuidString)")

    /// What the service searches, so a test can close the indexed tab.
    @MainActor private final class Tabs {
        var open: [ConversationSearchTab] = []
    }

    private func indexedService(tabs: Tabs = Tabs()) async throws -> ConversationSearchService {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "session.jsonl").path
        let line = #"{"type":"user","uuid":"u1","timestamp":"2026-01-01T00:00:00Z","isSidechain":false,"message":{"role":"user","content":"Where is the needle? And the haystack?"}}"# + "\n"
        try Data(line.utf8).write(to: URL(filePath: path))
        let tab = ConversationSearchTab(
            tabID: UUID(), taskID: UUID(), taskTitle: "Task", tabTitle: "Tab", isArchived: false, namesTab: false,
            showsChat: true, transcriptPath: path, sessionID: nil, workingDirectory: nil
        )
        let index = ConversationSearchIndex(url: directory.appending(path: "index.sqlite"))
        _ = await ConversationSearchIndexer.refresh([tab], in: index)
        let service = ConversationSearchService(index: index)
        tabs.open = [tab]
        service.install { tabs.open }
        return service
    }

    private func search(_ query: String, in model: ConversationSearchModel) async throws {
        model.setQuery(query)
        await waitForObservedCondition { model.results?.query == query }
        try #require(model.results?.query == query)
    }

    @Test func opensAHitWithTheQueryItsResultsWereFoundFor() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = ConversationSearchModel(service: try await indexedService())
        var opened: [String] = []
        model.install { _, query, _ in opened.append(query) }
        try await search("needle", in: model)
        let row = try #require(model.selectedRow)

        model.setQuery("needles")
        model.open(row)
        #expect(opened == ["needle"])
    }

    @Test func aRepairThatFindsNothingToIndexStillRunsTheSearchAgain() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabs = Tabs()
        let service = try await indexedService(tabs: tabs)
        let model = ConversationSearchModel(service: service)
        model.install { _, _, _ in }
        let indexed = tabs.open
        tabs.open = []
        try await search("needle", in: model)
        #expect(model.results?.isEmpty == true)

        tabs.open = indexed
        service.indexWasDamaged()
        await waitForObservedCondition { model.results?.isEmpty == false }
        #expect(model.results?.isEmpty == false)
    }

    @Test func windowsKeepTheirOwnQueryFocusAndNavigation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try await indexedService()
        let first = ConversationSearchModel(service: service)
        let second = ConversationSearchModel(service: service)
        var openedIn: [String] = []
        first.install { _, _, _ in openedIn.append("first") }
        second.install { _, _, _ in openedIn.append("second") }

        try await search("needle", in: first)
        try await search("haystack", in: second)
        #expect(first.query == "needle")
        #expect(second.query == "haystack")

        second.requestFocus()
        #expect(second.wantsFieldFocus)
        #expect(!first.wantsFieldFocus)

        first.openSelected()
        second.openSelected()
        #expect(openedIn == ["first", "second"])
    }

    @Test func aStaleIndexReRunsEveryWindowsSearch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabs = Tabs()
        let service = try await indexedService(tabs: tabs)
        let models = [ConversationSearchModel(service: service), ConversationSearchModel(service: service)]
        for model in models {
            model.install { _, _, _ in }
            try await search("needle", in: model)
        }
        let before = models.map { $0.results }

        // The launch refresh can land at any point here, and would index a
        // tab that is still open again.
        tabs.open = []
        await service.index.prune(keeping: [])
        service.searchesAreStale()
        for model in models {
            await waitForObservedCondition { model.results?.isEmpty == true }
        }
        #expect(before.allSatisfy { $0?.isEmpty == false })
        #expect(models.allSatisfy { $0.results?.isEmpty == true })
    }

    @Test func liveAntigravityChangesRefreshActiveSearchIncrementally() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = AntigravityHistoryCache(directory: directory.appending(path: "ag-cache"), debounce: .neverInATest)
        let store = AntigravityItemStore(cache: cache)
        let liveTabID = UUID()
        let idleTabID = UUID()
        let liveTab = ConversationSearchTab(
            tabID: liveTabID,
            taskID: UUID(),
            taskTitle: "AG Live Task",
            tabTitle: "Antigravity Live",
            isArchived: false,
            namesTab: false,
            showsChat: true,
            indexesMessages: true,
            isHeadlessAntigravity: true,
            transcriptPath: nil,
            sessionID: "sess-live",
            workingDirectory: nil
        )
        let idleTab = ConversationSearchTab(
            tabID: idleTabID,
            taskID: UUID(),
            taskTitle: "AG Idle Task",
            tabTitle: "Antigravity Idle",
            isArchived: false,
            namesTab: false,
            showsChat: true,
            indexesMessages: true,
            isHeadlessAntigravity: true,
            transcriptPath: nil,
            sessionID: "sess-idle",
            workingDirectory: nil
        )
        let checkedTabs = OSAllocatedUnfairLock(initialState: [UUID]())
        let index = ConversationSearchIndex(url: directory.appending(path: "index.sqlite"))
        let service = ConversationSearchService(
            index: index,
            antigravityStore: store,
            antigravityHistory: { id, sessionID in
                checkedTabs.withLock { $0.append(id) }
                return await AntigravityRootHistory.read(tabID: id, sessionID: sessionID, store: store, cache: cache)
            },
            launchRefreshDelay: .zero,
            liveChangeDebounce: .milliseconds(20),
            liveRefreshDelay: .milliseconds(20)
        )
        service.install { [liveTab, idleTab] in [liveTab, idleTab] }
        let model = ConversationSearchModel(service: service)
        model.install { _, _, _ in }

        // Wait for the initial launch refresh to finish indexing both tabs before testing incremental watching.
        await service.refreshJob?.value
        #expect(Set(checkedTabs.withLock { $0 }) == [liveTabID, idleTabID])
        try await search("needle", in: model)
        #expect(model.results?.isEmpty == true)
        checkedTabs.withLock { $0.removeAll() }

        store.bind(tabID: liveTabID, sessionID: "sess-live")
        store.recordUserMessage(tabID: liveTabID, blocks: [.text("Find the live needle")], id: "user-1")

        await waitForObservedCondition {
            model.results?.live.first?.hits.first?.messageID == "user-1"
        }
        #expect(model.results?.live.first?.hits.first?.messageID == "user-1")
        #expect(checkedTabs.withLock { $0 } == [liveTabID])
    }
}

/// The arrows preview the selected hit once they pause, archived hits
/// excepted, and Return arms Esc in the opened tab's composer to come back
/// to the field until the user edits, moves elsewhere or clears the search.
@MainActor
@Suite(.hangGuard)
struct ConversationSearchPreviewTests {
    private let directory = FileManager.default.temporaryDirectory
        .appending(path: "conversation-search-preview-\(UUID().uuidString)")

    private struct Opened: Equatable {
        var tabID: UUID
        var opening: ConversationSearchOpening
    }

    /// One live task with two tabs, then one archived task, each tab with
    /// one message holding "needle".
    private func indexedService() async throws -> (ConversationSearchService, live: [UUID], archived: UUID) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let liveTask = UUID()
        let specs: [(task: UUID, archived: Bool)] = [(liveTask, false), (liveTask, false), (UUID(), true)]
        var tabs: [ConversationSearchTab] = []
        for (number, spec) in specs.enumerated() {
            let path = directory.appending(path: "session-\(number).jsonl").path
            let line = #"{"type":"user","uuid":"u\#(number)","timestamp":"2026-01-0\#(number + 1)T00:00:00Z","isSidechain":false,"message":{"role":"user","content":"A needle in tab \#(number)"}}"# + "\n"
            try Data(line.utf8).write(to: URL(filePath: path))
            tabs.append(ConversationSearchTab(
                tabID: UUID(), taskID: spec.task, taskTitle: "Task \(number)", tabTitle: "Tab \(number)",
                isArchived: spec.archived, namesTab: true, showsChat: true,
                transcriptPath: path, sessionID: nil, workingDirectory: nil
            ))
        }
        let index = ConversationSearchIndex(url: directory.appending(path: "index.sqlite"))
        _ = await ConversationSearchIndexer.refresh(tabs, in: index)
        let service = ConversationSearchService(index: index)
        service.install { [tabs] in tabs }
        return (service, [tabs[0].tabID, tabs[1].tabID], tabs[2].tabID)
    }

    private func model(
        _ service: ConversationSearchService,
        previewDelay: Duration = .zero,
        recording opened: @escaping (Opened) -> Void
    ) async throws -> ConversationSearchModel {
        let model = ConversationSearchModel(service: service, previewDelay: previewDelay)
        model.install { hit, _, opening in opened(Opened(tabID: hit.tabID, opening: opening)) }
        model.setQuery("needle")
        await waitForObservedCondition { model.results?.query == "needle" }
        try #require(model.results?.rows.count == 3)
        return model
    }

    @Test func arrowingPreviewsOnlyWhereItStops() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, live, _) = try await indexedService()
        var opened: [Opened] = []
        let model = try await model(service, previewDelay: .milliseconds(50)) { opened.append($0) }

        model.moveSelection(by: 1)
        #expect(model.holdsFieldFocus)
        model.moveSelection(by: -1)
        await model.previewJob?.value

        let first = try #require(model.results?.live.first?.hits.first?.tabID)
        #expect(opened == [Opened(tabID: first, opening: .preview)])
        #expect(Set(live).contains(first))
        #expect(model.returnTabID == nil)
    }

    @Test func anArchivedHitIsNotPreviewed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, _, archived) = try await indexedService()
        var opened: [Opened] = []
        let model = try await model(service) { opened.append($0) }

        model.moveSelection(by: 2)
        await model.previewJob?.value
        #expect(model.selectedRow.flatMap { model.results?.hit(for: $0)?.tabID } == archived)
        #expect(opened.isEmpty)
        #expect(!model.holdsFieldFocus)

        model.openSelected()
        #expect(opened == [Opened(tabID: archived, opening: .open)])
    }

    @Test func returnOpensWithoutWaitingAndArmsEscape() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, _, _) = try await indexedService()
        var opened: [Opened] = []
        let model = try await model(service, previewDelay: .neverInATest) { opened.append($0) }

        model.moveSelection(by: 1)
        model.openSelected()
        let tab = try #require(opened.last?.tabID)
        #expect(opened == [Opened(tabID: tab, opening: .open)])
        #expect(!model.holdsFieldFocus)
        #expect(model.returnTabID == tab)

        let focusRequest = model.focusRequest
        #expect(!service.returnToSearch(fromTab: UUID()))
        #expect(service.returnToSearch(fromTab: tab))
        #expect(model.focusRequest == focusRequest + 1)
        #expect(model.query == "needle")
        #expect(model.returnTabID == nil)
        #expect(!service.returnToSearch(fromTab: tab))
    }

    @Test func aClickOpensWithoutArmingEscape() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, _, _) = try await indexedService()
        let model = try await model(service) { _ in }

        model.openSelected()
        let row = try #require(model.selectedRow)
        model.open(row)
        #expect(model.returnTabID == nil)
    }

    @Test func editingMovingAwayOrClearingDisarmsEscape() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, live, _) = try await indexedService()
        let model = try await model(service) { _ in }
        func armed() throws -> UUID {
            model.openSelected()
            return try #require(model.returnTabID)
        }

        var tab = try armed()
        service.composerDidEdit(tabID: UUID())
        #expect(model.returnTabID == tab)
        service.composerDidEdit(tabID: tab)
        #expect(!service.returnToSearch(fromTab: tab))

        tab = try armed()
        model.focusedTabDidChange(to: tab)
        model.focusedTabDidChange(to: nil)
        #expect(model.returnTabID == tab)
        model.focusedTabDidChange(to: live.first { $0 != tab })
        #expect(model.returnTabID == nil)

        tab = try armed()
        model.clear()
        #expect(model.returnTabID == nil)
        #expect(!service.returnToSearch(fromTab: tab))
    }

    @Test func aTitleRowPreviewsAndOpensItsTabWithNoMessage() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, live, _) = try await indexedService()
        var opened: [(hit: ConversationSearchHit, opening: ConversationSearchOpening)] = []
        let model = ConversationSearchModel(service: service, previewDelay: .zero)
        model.install { hit, _, opening in opened.append((hit, opening)) }
        model.setQuery("Tab 1")
        await waitForObservedCondition { model.results?.query == "Tab 1" }

        let rows = try #require(model.results?.rows)
        // The message "A needle in tab 1" matches too, below its title.
        #expect(rows.map(\.id) == ["title/\(live[1].uuidString)", "\(live[1].uuidString)/u1"])
        model.moveSelection(by: 1)
        model.moveSelection(by: -1)
        await model.previewJob?.value
        model.openSelected()
        #expect(opened.map(\.hit.tabID) == [live[1], live[1]])
        #expect(opened.allSatisfy { $0.hit.messageID == nil })
        #expect(opened.map(\.opening) == [.preview, .open])
    }

    @Test func clearingAfterPreviewsRestoresWhereTheSearchBegan() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, _, _) = try await indexedService()
        let start = ConversationSearchOrigin(selection: .task(UUID()), tabID: UUID())
        var restored: [ConversationSearchOrigin] = []
        let model = ConversationSearchModel(service: service, previewDelay: .zero)
        model.install(open: { _, _, _ in }, origin: { start }, restore: { restored.append($0) })
        func previewAgain() async throws -> UUID {
            model.setQuery("needle")
            await waitForObservedCondition { model.results?.query == "needle" }
            model.moveSelection(by: 1)
            model.moveSelection(by: -1)
            await model.previewJob?.value
            let row = try #require(model.selectedRow)
            return try #require(model.results?.hit(for: row)?.tabID)
        }

        model.clear()
        #expect(restored.isEmpty)

        let previewed = try await previewAgain()
        model.setQuery("ne")
        #expect(restored.isEmpty)
        model.focusedTabDidChange(to: previewed)
        model.clear()
        #expect(restored == [start])

        _ = try await previewAgain()
        model.openSelected()
        model.clear()
        #expect(restored == [start])

        _ = try await previewAgain()
        model.focusedTabDidChange(to: UUID())
        model.clear()
        #expect(restored == [start])

        let edited = try await previewAgain()
        model.focusedTabDidChange(to: edited)
        service.composerDidEdit(tabID: edited)
        model.clear()
        #expect(restored == [start])
    }

    @Test func restoringAnIssuesOriginSelectsIssues() {
        var selection: SidebarSelection? = .task(UUID())
        ConversationSearchLanding.restore(
            ConversationSearchOrigin(selection: .issues),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            openTaskTab: nil
        )

        #expect(selection == .issues)
    }
}

/// A preview's find bar follows the sidebar's query: a change of query, a
/// search with no results or clearing closes it, unless Return chose that
/// hit or the user had the bar open first. "No results" waits for the
/// query's own search, and Return on an archived hit moves its task to the
/// live results at once.
@MainActor
@Suite(.hangGuard)
struct ConversationSearchFollowUpTests {
    private let directory = FileManager.default.temporaryDirectory
        .appending(path: "conversation-search-follow-up-\(UUID().uuidString)")

    /// Stands in for the chats' find bars: a preview or open shows one.
    @MainActor
    private final class FindBars {
        var open: [UUID: String] = [:]
        var closed: [UUID] = []

        var bars: ConversationSearchFindBars {
            ConversationSearchFindBars(
                isOpen: { [unowned self] in open[$0] != nil },
                close: { [unowned self] tabID, query in
                    guard open[tabID] == query else { return }
                    open[tabID] = nil
                    closed.append(tabID)
                }
            )
        }
    }

    /// A live task and an archived one, each with one message holding "needle".
    private func indexedService() async throws -> (ConversationSearchService, live: UUID, archived: UUID) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var tabs: [ConversationSearchTab] = []
        for (number, archived) in [false, true].enumerated() {
            let path = directory.appending(path: "session-\(number).jsonl").path
            let line = #"{"type":"user","uuid":"u\#(number)","timestamp":"2026-01-0\#(number + 1)T00:00:00Z","isSidechain":false,"message":{"role":"user","content":"A needle in tab \#(number)"}}"# + "\n"
            try Data(line.utf8).write(to: URL(filePath: path))
            tabs.append(ConversationSearchTab(
                tabID: UUID(), taskID: UUID(), taskTitle: "Task \(number)", tabTitle: "Tab \(number)",
                isArchived: archived, namesTab: false, showsChat: true,
                transcriptPath: path, sessionID: nil, workingDirectory: nil
            ))
        }
        let index = ConversationSearchIndex(url: directory.appending(path: "index.sqlite"))
        _ = await ConversationSearchIndexer.refresh(tabs, in: index)
        let service = ConversationSearchService(index: index)
        service.install { [tabs] in tabs }
        return (service, tabs[0].tabID, tabs[1].tabID)
    }

    private func model(_ service: ConversationSearchService, findBars: FindBars) -> ConversationSearchModel {
        let model = ConversationSearchModel(service: service, previewDelay: .zero)
        model.install(
            open: { hit, query, _ in
                if hit.messageID != nil { findBars.open[hit.tabID] = query }
            },
            findBars: findBars.bars
        )
        return model
    }

    private func search(_ query: String, in model: ConversationSearchModel) async throws {
        model.setQuery(query)
        await waitForObservedCondition { model.results?.query == query }
        try #require(model.results?.query == query)
    }

    private func preview(_ model: ConversationSearchModel) async {
        model.moveSelection(by: -1)
        model.moveSelection(by: 1)
        model.moveSelection(by: -1)
        await model.previewJob?.value
    }

    @Test func noResultsWaitsForTheQuerysOwnSearch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, _, _) = try await indexedService()
        let model = model(service, findBars: FindBars())

        model.setQuery("ne")
        #expect(!model.isActive)
        #expect(model.results == nil)
        #expect(!model.showsNoResults)
        model.setQuery("nee")
        #expect(model.isActive)
        #expect(!model.showsNoResults)

        try await search("zzz", in: model)
        #expect(model.showsNoResults)
        model.setQuery("zzzz")
        #expect(!model.showsNoResults)
    }

    @Test func aPreviewsFindBarClosesWhenTheQueryChanges() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, live, _) = try await indexedService()
        let findBars = FindBars()
        let model = model(service, findBars: findBars)
        try await search("needle", in: model)

        await preview(model)
        #expect(findBars.open[live] == "needle")
        #expect(model.previewFindBars == [live: "needle"])

        model.setQuery("needl")
        #expect(findBars.closed == [live])
        #expect(model.previewFindBars.isEmpty)
    }

    @Test func aPreviewsFindBarClosesWhenTheSearchIsCleared() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, live, _) = try await indexedService()
        let findBars = FindBars()
        let model = model(service, findBars: findBars)
        try await search("needle", in: model)

        await preview(model)
        model.clear()
        #expect(findBars.closed == [live])
    }

    @Test func aFindBarReturnChoseOrTheUserOpenedStays() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, live, _) = try await indexedService()
        let findBars = FindBars()
        let model = model(service, findBars: findBars)
        try await search("needle", in: model)

        await preview(model)
        model.openSelected()
        model.clear()
        #expect(findBars.closed.isEmpty)

        findBars.open[live] = "needle"
        try await search("needle", in: model)
        await preview(model)
        #expect(model.previewFindBars.isEmpty)
        model.clear()
        #expect(findBars.closed.isEmpty)
    }

    @Test func aTitleRowClosesTheFindBarAPreviewOpenedOnItsTab() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, live, _) = try await indexedService()
        let findBars = FindBars()
        let model = model(service, findBars: findBars)
        // Matches tab 0's title and its message "A needle in tab 0".
        try await search("tab 0", in: model)
        let rows = try #require(model.results?.rows)
        #expect(rows.map(\.id) == ["title/\(live.uuidString)", "\(live.uuidString)/u0"])

        model.moveSelection(by: 1)
        await model.previewJob?.value
        #expect(findBars.open[live] == "tab 0")
        model.moveSelection(by: -1)
        await model.previewJob?.value
        #expect(findBars.closed == [live])
        #expect(model.previewFindBars.isEmpty)

        model.moveSelection(by: 1)
        await model.previewJob?.value
        model.open(rows[0])
        #expect(findBars.closed == [live, live])
        #expect(findBars.open[live] == nil)
    }

    @Test func returnOnAnArchivedHitMovesItsTaskToTheLiveResults() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (service, _, archived) = try await indexedService()
        let model = model(service, findBars: FindBars())
        try await search("needle", in: model)
        let results = try #require(model.results)
        let archivedTask = try #require(results.archived.first?.taskID)
        let row = try #require(results.rows.first { results.hit(for: $0)?.tabID == archived })

        model.open(row)
        #expect(model.results?.archived.isEmpty == true)
        #expect(model.results?.live.map(\.taskID) == results.live.map(\.taskID) + [archivedTask])
        #expect(model.results?.group(archivedTask)?.isArchived == false)
    }
}

/// A search result selects a task whose chat mounts afterwards, so the find
/// bar has to land once the list shows the transcript.
@MainActor
struct ChatFindLandingTests {
    init() { MarkdownCache.reset() }

    private let transcript = [
        ChatMessage(id: "u1", role: .user, blocks: [.markdown("Find the needle")], timestamp: nil),
        ChatMessage(id: "a1", role: .assistant, blocks: [.markdown("A needle here.")], timestamp: nil),
        ChatMessage(id: "u2", role: .user, blocks: [.markdown("And one more needle")], timestamp: nil),
    ]

    private func inputs(_ messages: [ChatMessage]) -> ChatFindCorpusInputs {
        ChatFindCorpusInputs(
            messages: messages,
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedAgentMessages: [],
            dimensions: Dimensions(bodySize: 13),
            referenceRevision: 0,
            linkBase: nil,
            teamKeys: [],
            referenceTitle: { _ in nil },
            linearIssueURL: { _ in nil }
        )
    }

    @Test func aLandingBeforeTheListMountsAppliesOnMount() async {
        let model = ChatFindModel()
        model.open(query: "needle", focusingMessageID: "u2")
        await model.settle()
        #expect(model.current == nil)
        #expect(model.holdsPendingLanding)

        let commands = ChatListCommands()
        model.attach(commands)
        model.transcriptChanged(inputs([]), from: commands)
        await model.settleLanding()
        #expect(model.holdsPendingLanding)

        model.transcriptChanged(inputs(transcript), from: commands)
        await model.settleLanding()
        #expect(model.current?.pieceID.hasPrefix("u2") == true)
        #expect(!model.holdsPendingLanding)
    }

    @Test func aLandingWhoseMessageIsMissingIsDroppedOnceTheTranscriptLoads() async {
        let model = ChatFindModel()
        let commands = ChatListCommands()
        model.open(query: "needle", focusingMessageID: "gone")
        model.attach(commands)
        model.transcriptChanged(inputs(transcript), from: commands)
        await model.settleLanding()
        #expect(model.matchCount == 3)
        #expect(!model.holdsPendingLanding)
    }

    @Test func aLandingWaitsForTheMountedListsTranscript() async {
        let model = ChatFindModel()
        model.open(query: "needle")
        let hidden = ChatListCommands()
        model.attach(hidden)
        model.transcriptChanged(inputs(transcript), from: hidden)
        model.refreshNow()
        await model.settle()
        model.detach(hidden)
        #expect(model.holdsInputs)

        let added = ChatMessage(id: "a2", role: .assistant, blocks: [.markdown("The newest needle.")], timestamp: nil)
        model.open(query: "needle", focusingMessageID: "a2")
        await model.settle()
        let shown = ChatListCommands()
        model.attach(shown)
        await model.settleLanding()
        #expect(model.holdsPendingLanding)

        model.transcriptChanged(inputs(transcript + [added]), from: shown)
        await model.settleLanding()
        #expect(model.current?.pieceID.hasPrefix("a2") == true)
        #expect(!model.holdsPendingLanding)
    }

    @Test func aLandingFoundWithNoListIsRevealedWhenTheListMounts() async {
        let model = ChatFindModel()
        model.open(query: "needle")
        let hidden = ChatListCommands()
        model.attach(hidden)
        model.transcriptChanged(inputs(transcript), from: hidden)
        model.refreshNow()
        await model.settle()
        model.detach(hidden)
        #expect(model.holdsCorpus)

        model.open(query: "needle", focusingMessageID: "u2")
        await model.settleLanding()
        #expect(model.current?.pieceID.hasPrefix("u2") == true)
        #expect(model.holdsPendingLanding)

        let shown = ChatListCommands()
        let revealed = model.revealedPieceIDs.count
        model.attach(shown)
        await model.settleLanding()
        #expect(!model.holdsPendingLanding)
        #expect(model.revealedPieceIDs.count > revealed)
        #expect(model.revealedPieceIDs.last?.hasPrefix("u2") == true)
    }

    @Test func streamingLeavesALandingInFlightToFinish() async {
        let model = ChatFindModel()
        let commands = ChatListCommands()
        model.attach(commands)
        model.transcriptChanged(inputs(transcript), from: commands)
        model.open(query: "needle", focusingMessageID: "u2")
        for words in 1...5 {
            let reply = ChatMessage(id: "a2", role: .assistant, blocks: [.markdown(String(repeating: "word ", count: words))], timestamp: nil)
            model.transcriptChanged(inputs(transcript + [reply]), from: commands)
            await model.runScheduledRefresh()
        }
        await model.settle()
        #expect(model.current?.pieceID.hasPrefix("u2") == true)
        #expect(!model.holdsPendingLanding)
        #expect(model.searchesStarted == 1)

        await model.settleLanding()
        #expect(model.searchesStarted == 2)
        #expect(!model.holdsStaleCorpus)
    }

    @Test func theFindBarMatchesWhatTheIndexStores() async {
        let messages = agentProseMessages()
        let commands = ChatListCommands()
        for entry in ConversationSearchText.entries(of: messages) {
            let model = ChatFindModel()
            model.attach(commands)
            model.transcriptChanged(inputs(messages), from: commands)
            model.open(query: entry.text, focusingMessageID: entry.messageID)
            await model.settle()
            #expect(model.matchCount == 1, "\(entry.text)")
            #expect(!model.holdsPendingLanding, "\(entry.text)")
        }
    }

    @Test func typingAQueryCancelsAPendingLanding() {
        let model = ChatFindModel()
        model.open(query: "needle", focusingMessageID: "u2")
        model.setQuery("other")
        #expect(!model.holdsPendingLanding)
    }

    @Test func antigravitySearchHitsLandOnTheirRenderedMessages() async throws {
        let store = AntigravityItemStore()
        let tabID = UUID()
        store.bind(tabID: tabID, sessionID: "sess-land")
        store.recordUserMessage(tabID: tabID, blocks: [.text("Prompt with alpha needle")])
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Thinking needle")])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("plan"),
            "entries": .array([
                .object(["content": .string("Beta needle step"), "status": .string("in_progress")])
            ])
        ]))
        store.applySessionUpdate(tabID: tabID, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Reply with gamma needle")])
        ]))
        store.finishAssistantTurn(tabID: tabID)

        let snapshot = try #require(store.snapshot(forTab: tabID, sessionID: "sess-land"))
        let indexedEntries = ConversationSearchText.entries(of: snapshot.orderedEntries.compactMap(AntigravityItemStore.proseMessage))
        let rendered = try #require(store.transcript(forTab: tabID))
        #expect(indexedEntries.count == 3)

        let commands = ChatListCommands()
        for entry in indexedEntries {
            let model = ChatFindModel()
            model.attach(commands)
            model.transcriptChanged(inputs(rendered.messages), from: commands)
            model.open(query: "needle", focusingMessageID: entry.messageID)
            await model.settleLanding()
            #expect(model.matchCount == 3)
            #expect(model.current?.pieceID.hasPrefix(entry.messageID) == true)
            #expect(!model.holdsPendingLanding)
        }
    }
}

/// Every tab is searched by title, and supported agent tabs with a
/// conversation by message. A database that can't be searched still shows
/// title matches.
@MainActor
struct ConversationSearchTitleScopeTests {
    @Test func everyTabIsATitleCandidateButOnlyConversationsAreIndexed() throws {
        let context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        let task = WorkTask(title: "Mixed", orderIndex: 0)
        context.insert(task)
        let kinds: [(TabKind, AgentProviderKind?, String?)] = [
            (.agent, .claudeCode, "session"), (.terminal, nil, nil), (.agent, .codex, "thread"),
            (.agent, .claudeCode, nil), (.agent, .codex, "terminal-thread"),
            (.agent, .antigravity, "ag-session"), (.agent, .antigravity, nil),
        ]
        for (index, (kind, provider, session)) in kinds.enumerated() {
            let tab = TaskTab(kind: kind, orderIndex: index, task: task)
            if session == "terminal-thread" { tab.transport = .terminal }
            tab.providerID = provider?.rawValue
            tab.agentSessionID = session
            context.insert(tab)
            task.tabs.append(tab)
        }

        let snapshot = ConversationSearchTab.snapshot(of: [task])
        #expect(snapshot.count == 7)
        #expect(snapshot.map(\.indexesMessages) == [true, false, true, false, false, true, false])
        #expect(snapshot.map(\.isHeadlessAntigravity) == [false, false, false, false, false, true, true])
        #expect(snapshot.allSatisfy { $0.namesTab })
        #expect(snapshot.map(\.showsChat) == [true, false, true, true, false, true, true])
    }

    @Test func titleMatchesPublishWhenTheDatabaseCannotOpen() async throws {
        let blocker = FileManager.default.temporaryDirectory.appending(path: "conversation-search-blocked-\(UUID().uuidString)")
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let index = ConversationSearchIndex(url: blocker.appending(path: "index.sqlite"))
        let tab = ConversationSearchTab(
            tabID: UUID(), taskID: UUID(), taskTitle: "Find the needle", tabTitle: "Shell",
            isArchived: false, namesTab: false, showsChat: false, indexesMessages: false
        )

        let results = await index.search("needle", tabs: [tab])
        #expect(results.live.map(\.taskID) == [tab.taskID])
        #expect(results.rows.map(\.id) == ["title/\(tab.tabID.uuidString)"])
    }
}
