import Foundation
import SwiftData
import Testing
@testable import Plume

/// A chat tab's unread mark is stored with the ID of the latest message when
/// it was set, and comes back after a relaunch only while that message is
/// still the latest. Nothing stored reads as read.
@MainActor
struct UnreadPersistenceTests {
    private let task = UUID()
    private let tab = UUID()

    private final class Stored {
        var marks: [UUID: String?] = [:]
    }

    private func recording(_ store: UnreadStore) -> Stored {
        let stored = Stored()
        store.onStoredMarkChanged = { stored.marks[$0] = .some($1) }
        return stored
    }

    // MARK: - UnreadStore

    @Test func aMarkStoresTheLatestMessageAndReadingClearsIt() {
        let store = UnreadStore()
        let stored = recording(store)
        store.latestMessageChanged(tabID: tab, to: "m1")

        store.markUnread([tab])
        #expect(stored.marks[tab] == "m1")

        store.markRead([tab])
        #expect(stored.marks[tab] == .some(nil))
    }

    @Test func aMarkSetBeforeTheTranscriptCatchesUpStoresWhatItCatchesUpTo() {
        let store = UnreadStore()
        let stored = recording(store)
        store.latestMessageChanged(tabID: tab, to: "m1")
        store.record(.awaitingReply, tabID: tab, isSeen: false)

        store.latestMessageChanged(tabID: tab, to: "m2")

        #expect(store.isUnread(tabID: tab))
        #expect(stored.marks[tab] == "m2")
    }

    @Test func aReadTabStoresNothingWhenItsTranscriptMoves() {
        let store = UnreadStore()
        let stored = recording(store)

        store.latestMessageChanged(tabID: tab, to: "m1")

        #expect(stored.marks[tab] == nil)
    }

    @Test func aRestoredMarkShowsWhenItsMessageIsStillTheLatest() {
        let store = UnreadStore()
        let stored = recording(store)
        store.restore(tabID: tab, messageID: "m1")
        #expect(!store.isUnread(tabID: tab))

        store.latestMessageChanged(tabID: tab, to: "m1")

        #expect(store.isUnread(tabID: tab))
        #expect(stored.marks[tab] == nil)
    }

    @Test func aRestoredMarkIsDroppedWhenTheConversationMovedOn() {
        let store = UnreadStore()
        let stored = recording(store)
        store.restore(tabID: tab, messageID: "m1")

        store.latestMessageChanged(tabID: tab, to: "m2")

        #expect(!store.isUnread(tabID: tab))
        #expect(stored.marks[tab] == .some(nil))
    }

    @Test func aRestoredMarkIsDroppedWhenItsTranscriptMovesOnLater() {
        let store = UnreadStore()
        let stored = recording(store)
        store.restore(tabID: tab, messageID: "m1")
        store.latestMessageChanged(tabID: tab, to: "m1")

        store.latestMessageChanged(tabID: tab, to: "m2")

        #expect(!store.isUnread(tabID: tab))
        #expect(stored.marks[tab] == .some(nil))
    }

    @Test func aRestoreConfirmsAtOnceWhenTheLatestMessageIsKnown() {
        let store = UnreadStore()
        store.latestMessageChanged(tabID: tab, to: "m1")

        store.restore(tabID: tab, messageID: "m1")

        #expect(store.isUnread(tabID: tab))
    }

    @Test func viewingATabBeforeItsRestoreIsConfirmedCancelsIt() {
        let store = UnreadStore()
        let stored = recording(store)
        store.restore(tabID: tab, messageID: "m1")

        store.markViewed(NotificationAudience(isAppActive: true, selectedTaskID: task, onScreenTabIDs: [tab], focusedTabID: tab))
        store.latestMessageChanged(tabID: tab, to: "m1")

        #expect(!store.isUnread(tabID: tab))
        #expect(stored.marks[tab] == .some(nil))
    }

    @Test func aMarkSetBeforeAnyLatestMessageIsKnownAsksForOne() {
        let store = UnreadStore()
        let stored = recording(store)
        var asked: [UUID] = []
        store.onLatestMessageUnknown = { asked.append($0) }

        store.markUnread([tab])
        store.latestMessageFound(tabID: tab, messageID: "m1")

        #expect(asked == [tab])
        #expect(stored.marks[tab] == "m1")
    }

    @Test func aLiveReportOutranksALookedUpLatestMessage() {
        let store = UnreadStore()
        let stored = recording(store)
        store.markUnread([tab])

        store.latestMessageChanged(tabID: tab, to: "live")
        store.latestMessageFound(tabID: tab, messageID: "cached")

        #expect(stored.marks[tab] == "live")
    }

    @Test func aNewTurnClearsARestoredMark() {
        let store = UnreadStore()
        let stored = recording(store)
        store.restore(tabID: tab, messageID: "m1")
        store.latestMessageChanged(tabID: tab, to: "m1")

        store.record(.working, tabID: tab, isSeen: false)

        #expect(!store.isUnread(tabID: tab))
        #expect(stored.marks[tab] == .some(nil))
    }

    // MARK: - UnreadPersistence

    private func chatTab(provider: AgentProviderKind = .claudeCode, transport: AgentTransport = .headless) -> TaskTab {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        tab.provider = provider
        tab.transport = transport
        return tab
    }

    private func persistence(
        _ store: UnreadStore,
        cache: CodexHistoryCache? = nil,
        antigravityCache: AntigravityHistoryCache? = nil
    ) -> UnreadPersistence {
        UnreadPersistence(
            unread: store,
            transcripts: TranscriptStore(debounce: .milliseconds(10)),
            codexItems: CodexItemStore(),
            antigravityItems: AntigravityItemStore(),
            codexCache: cache,
            antigravityCache: antigravityCache
        )
    }

    @Test func onlyChatTabsStoreTheirMark() {
        let store = UnreadStore()
        let chat = chatTab()
        let terminal = chatTab(transport: .terminal)
        let tabs = [chat.id: chat, terminal.id: terminal]
        persistence(store).install { tabs[$0] }
        store.latestMessageChanged(tabID: chat.id, to: "m1")
        store.latestMessageChanged(tabID: terminal.id, to: "m1")

        store.markUnread([chat.id, terminal.id])

        #expect(chat.unreadMessageID == "m1")
        #expect(terminal.unreadMessageID == nil)
    }

    @Test func codexItemsFeedTheLatestMessage() {
        let store = UnreadStore()
        let chat = chatTab(provider: .codex)
        let items = CodexItemStore()
        UnreadPersistence(unread: store, transcripts: TranscriptStore(), codexItems: items, codexCache: nil)
            .install { $0 == chat.id ? chat : nil }
        items.upsert(tabID: chat.id, item: .object(["id": .string("a"), "type": .string("agentMessage")]), turnID: "t1")
        store.markUnread([chat.id])
        #expect(chat.unreadMessageID == "t1#a")

        items.upsert(tabID: chat.id, item: .object(["id": .string("b"), "type": .string("agentMessage")]), turnID: "t1")

        #expect(chat.unreadMessageID == "t1#b")
    }

    @Test func aCodexMarkIsConfirmedFromItsCachedHistory() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CodexHistoryCache(directory: directory)
        let kept = chatTab(provider: .codex)
        let stale = chatTab(provider: .codex)
        for tab in [kept, stale] {
            tab.agentSessionID = "thread"
            await cache.schedule(tabID: tab.id, snapshot: .init(threadID: "thread", entries: [
                .init(stableID: "t1#a", item: .object([:])),
                .init(stableID: "t2#b", item: .object([:])),
            ]))
        }
        kept.unreadMessageID = "t2#b"
        stale.unreadMessageID = "t1#a"
        let tabs = [kept.id: kept, stale.id: stale]
        let store = UnreadStore()
        let persistence = persistence(store, cache: cache)
        persistence.install { tabs[$0] }

        for read in persistence.restore([kept, stale]) { await read.value }

        #expect(store.isUnread(tabID: kept.id))
        #expect(kept.unreadMessageID == "t2#b")
        #expect(!store.isUnread(tabID: stale.id))
        #expect(stale.unreadMessageID == nil)
    }

    @Test(.hangGuard) func anAntigravityMarkIsConfirmedFromItsCachedHistory() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AntigravityHistoryCache(directory: directory)
        let kept = chatTab(provider: .antigravity)
        let stale = chatTab(provider: .antigravity)
        let userEntry = AntigravityItemStore.Entry(id: "user-1", kind: .user(blocks: [.markdown("Hi")]), isLive: false)
        let assistantEntry = AntigravityItemStore.Entry(id: "assistant-2", kind: .assistantText(text: "Hello", images: []), isLive: false)
        for tab in [kept, stale] {
            tab.agentSessionID = "sess_1"
            await cache.schedule(tabID: tab.id, snapshot: .init(sessionID: "sess_1", entries: [
                userEntry,
                assistantEntry,
            ]))
        }
        kept.unreadMessageID = assistantEntry.unreadToken
        stale.unreadMessageID = userEntry.unreadToken
        let tabs = [kept.id: kept, stale.id: stale]
        let store = UnreadStore()
        let persistence = persistence(store, antigravityCache: cache)
        persistence.install { tabs[$0] }

        for read in persistence.restore([kept, stale]) { await read.value }

        #expect(store.isUnread(tabID: kept.id))
        #expect(kept.unreadMessageID == assistantEntry.unreadToken)
        #expect(!store.isUnread(tabID: stale.id))
        #expect(stale.unreadMessageID == nil)
    }

    @Test(.hangGuard) func anAntigravityMarkSurvivesRelaunchWhenReplayRenumbersTheSameReply() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)

        // First launch: user + thought + assistant reply (assistant-3), marked unread.
        let chat = chatTab(provider: .antigravity)
        chat.agentSessionID = "sess_1"
        let firstItems = AntigravityItemStore(cache: cache)
        let firstUnread = UnreadStore()
        UnreadPersistence(
            unread: firstUnread,
            transcripts: TranscriptStore(debounce: .milliseconds(10)),
            codexItems: CodexItemStore(),
            antigravityItems: firstItems,
            codexCache: nil,
            antigravityCache: cache
        ).install { $0 == chat.id ? chat : nil }

        firstItems.bind(tabID: chat.id, sessionID: "sess_1")
        firstItems.recordUserMessage(tabID: chat.id, blocks: [.text("Hi")])
        firstItems.applySessionUpdate(tabID: chat.id, update: .object([
            "sessionUpdate": .string("agent_thought_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Internal thought")])
        ]))
        firstItems.applySessionUpdate(tabID: chat.id, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Same final reply")])
        ]))
        firstItems.finishAssistantTurn(tabID: chat.id)
        firstUnread.markUnread([chat.id])
        let storedToken = chat.unreadMessageID
        #expect(storedToken != nil)
        await firstItems.flush(tabID: chat.id)

        // Relaunch: cache confirms unread mark, then session/load omits the thought
        // so the reply is renumbered assistant-3 -> assistant-2.
        let relaunchedItems = AntigravityItemStore(cache: cache)
        let relaunchedUnread = UnreadStore()
        let relaunchedPersistence = UnreadPersistence(
            unread: relaunchedUnread,
            transcripts: TranscriptStore(debounce: .milliseconds(10)),
            codexItems: CodexItemStore(),
            antigravityItems: relaunchedItems,
            codexCache: nil,
            antigravityCache: cache
        )
        relaunchedPersistence.install { $0 == chat.id ? chat : nil }
        for read in relaunchedPersistence.restore([chat]) { await read.value }
        #expect(relaunchedUnread.isUnread(tabID: chat.id))

        relaunchedItems.beginReplay(tabID: chat.id)
        relaunchedItems.applySessionUpdate(tabID: chat.id, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Hi")])
        ]))
        relaunchedItems.applySessionUpdate(tabID: chat.id, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Same final reply")])
        ]))
        relaunchedItems.commitReplay(tabID: chat.id)
        relaunchedItems.finishAssistantTurn(tabID: chat.id)

        #expect(relaunchedItems.latestItemID(forTab: chat.id) == "assistant-2")
        #expect(relaunchedUnread.isUnread(tabID: chat.id))
        #expect(chat.unreadMessageID == storedToken)

        // When a genuinely newer reply arrives later on replay, the restored mark drops.
        relaunchedItems.beginReplay(tabID: chat.id)
        relaunchedItems.applySessionUpdate(tabID: chat.id, update: .object([
            "sessionUpdate": .string("user_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("Hi")])
        ]))
        relaunchedItems.applySessionUpdate(tabID: chat.id, update: .object([
            "sessionUpdate": .string("agent_message_chunk"),
            "content": .object(["type": .string("text"), "text": .string("A brand new reply")])
        ]))
        relaunchedItems.commitReplay(tabID: chat.id)
        relaunchedItems.finishAssistantTurn(tabID: chat.id)

        #expect(!relaunchedUnread.isUnread(tabID: chat.id))
        #expect(chat.unreadMessageID == nil)
    }

    @Test(.hangGuard) func anAntigravityMarkSetBeforeItsChatMountsStoresItsCachedLatestItem() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AntigravityHistoryCache(directory: directory)
        let chat = chatTab(provider: .antigravity)
        chat.agentSessionID = "sess_1"
        let assistantEntry = AntigravityItemStore.Entry(id: "assistant-2", kind: .assistantText(text: "Hello", images: []), isLive: false)
        await cache.schedule(tabID: chat.id, snapshot: .init(sessionID: "sess_1", entries: [
            assistantEntry,
        ]))
        let store = UnreadStore()
        persistence(store, antigravityCache: cache).install { $0 == chat.id ? chat : nil }

        await withCheckedContinuation { continuation in
            let installed = store.onStoredMarkChanged
            store.onStoredMarkChanged = { tabID, messageID in
                installed?(tabID, messageID)
                guard messageID != nil else { return }
                store.onStoredMarkChanged = installed
                continuation.resume()
            }
            store.markUnread([chat.id])
        }

        #expect(chat.unreadMessageID == assistantEntry.unreadToken)
    }

    @Test func aStoredMarkOnATerminalTabIsDiscarded() {
        let store = UnreadStore()
        let terminal = chatTab(transport: .terminal)
        terminal.unreadMessageID = "m1"

        persistence(store).restore([terminal])

        #expect(terminal.unreadMessageID == nil)
        #expect(!store.isUnread(tabID: terminal.id))
    }

    private func read(_ transcripts: TranscriptStore, tab: UUID, path: URL) async {
        await withCheckedContinuation { continuation in
            transcripts.didRead = { _ in
                transcripts.didRead = nil
                continuation.resume()
            }
            transcripts.watch(tabID: tab, transcriptPath: path.path)
        }
    }

    @Test func aTranscriptReadConfirmsAClaudeCodeMark() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "session.jsonl")
        try? Self.userLine.write(to: path, atomically: true, encoding: .utf8)
        let transcripts = TranscriptStore(debounce: .milliseconds(10))
        let kept = chatTab()
        let stale = chatTab()
        for tab in [kept, stale] { tab.sessionJSONLPath = path.path }
        await read(transcripts, tab: kept.id, path: path)
        kept.unreadMessageID = transcripts.transcript(forTab: kept.id)?.messages.last?.id
        stale.unreadMessageID = "an earlier message"
        transcripts.stopWatching(tabID: kept.id)
        let tabs = [kept.id: kept, stale.id: stale]
        let store = UnreadStore()
        let persistence = UnreadPersistence(unread: store, transcripts: transcripts, codexItems: CodexItemStore(), codexCache: nil)
        persistence.install { tabs[$0] }

        persistence.restore([kept, stale])
        await read(transcripts, tab: kept.id, path: path)
        await read(transcripts, tab: stale.id, path: path)

        #expect(kept.unreadMessageID != nil)
        #expect(store.isUnread(tabID: kept.id))
        #expect(!store.isUnread(tabID: stale.id))
        #expect(stale.unreadMessageID == nil)
    }

    private static let userLine = "{\"type\":\"user\",\"uuid\":\"u1\",\"isSidechain\":false,\"message\":{\"role\":\"user\",\"content\":\"Hi\"}}\n"

    @Test func aStoredMarkOnAClaudeCodeTabWithNoTranscriptIsDropped() {
        let store = UnreadStore()
        let chat = chatTab()
        chat.unreadMessageID = "m1"
        let persistence = persistence(store)
        persistence.install { $0 == chat.id ? chat : nil }

        persistence.restore([chat])

        #expect(!store.isUnread(tabID: chat.id))
        #expect(chat.unreadMessageID == nil)
    }

    @Test func aStoredMarkWhoseTranscriptIsGoneIsDropped() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: UUID().uuidString + ".jsonl")
        let transcripts = TranscriptStore(debounce: .milliseconds(10), projectsDirectory: directory)
        let chat = chatTab()
        chat.sessionJSONLPath = path.path
        chat.unreadMessageID = "m1"
        let store = UnreadStore()
        let persistence = UnreadPersistence(unread: store, transcripts: transcripts, codexItems: CodexItemStore(), codexCache: nil)
        persistence.install { $0 == chat.id ? chat : nil }

        persistence.restore([chat])
        await read(transcripts, tab: chat.id, path: path)

        #expect(!store.isUnread(tabID: chat.id))
        #expect(chat.unreadMessageID == nil)
    }

    @Test func terminalTabsIgnoreLatestMessageReports() {
        let store = UnreadStore()
        let claude = chatTab(transport: .terminal)
        let codex = chatTab(provider: .codex, transport: .terminal)
        let tabs = [claude.id: claude, codex.id: codex]
        let transcripts = TranscriptStore()
        let items = CodexItemStore()
        UnreadPersistence(unread: store, transcripts: transcripts, codexItems: items, codexCache: nil)
            .install { tabs[$0] }

        transcripts.streamReportedLatestMessage(tabID: claude.id, messageID: "m1")
        items.upsert(tabID: codex.id, item: .object(["id": .string("a"), "type": .string("agentMessage")]), turnID: "t1")
        // A restore confirms at once only against a latest message it was told about.
        store.restore(tabID: claude.id, messageID: "m1")
        store.restore(tabID: codex.id, messageID: "t1#a")

        #expect(!store.isUnread(tabID: claude.id))
        #expect(!store.isUnread(tabID: codex.id))
    }

    @Test func aCodexMarkSetBeforeItsChatMountsStoresItsCachedLatestItem() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = CodexHistoryCache(directory: directory)
        let chat = chatTab(provider: .codex)
        chat.agentSessionID = "thread"
        await cache.schedule(tabID: chat.id, snapshot: .init(threadID: "thread", entries: [
            .init(stableID: "t1#a", item: .object([:])),
        ]))
        let store = UnreadStore()
        persistence(store, cache: cache).install { $0 == chat.id ? chat : nil }

        await withCheckedContinuation { continuation in
            let installed = store.onStoredMarkChanged
            store.onStoredMarkChanged = { tabID, messageID in
                installed?(tabID, messageID)
                guard messageID != nil else { return }
                store.onStoredMarkChanged = installed
                continuation.resume()
            }
            store.markUnread([chat.id])
        }

        #expect(chat.unreadMessageID == "t1#a")
    }

    @Test func aClaudeCodeMarkSetBeforeTheFirstReadStoresWhatTheReadFinds() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "session.jsonl")
        try? Self.userLine.write(to: path, atomically: true, encoding: .utf8)
        let transcripts = TranscriptStore(debounce: .milliseconds(10), projectsDirectory: directory)
        let chat = chatTab()
        let store = UnreadStore()
        UnreadPersistence(unread: store, transcripts: transcripts, codexItems: CodexItemStore(), codexCache: nil)
            .install { $0 == chat.id ? chat : nil }

        store.markUnread([chat.id])
        #expect(chat.unreadMessageID == nil)
        await read(transcripts, tab: chat.id, path: path)

        #expect(chat.unreadMessageID == "u1")
    }

    @Test func aTurnEndingBeforeItsTranscriptIsReadStoresTheStreamedMessage() {
        let store = UnreadStore()
        let chat = chatTab()
        let transcripts = TranscriptStore()
        UnreadPersistence(unread: store, transcripts: transcripts, codexItems: CodexItemStore(), codexCache: nil)
            .install { $0 == chat.id ? chat : nil }
        transcripts.streamReportedLatestMessage(tabID: chat.id, messageID: "m1")
        store.record(.awaitingReply, tabID: chat.id, isSeen: false)

        transcripts.streamReportedLatestMessage(tabID: chat.id, messageID: "m2")

        #expect(chat.unreadMessageID == "m2")
    }

    @Test(arguments: [true, false], [TaskStatus.notStarted, .error, .questionAsked])
    func theLaunchStatusRestoreNeitherWipesNorCreatesAMark(statusRestoresFirst: Bool, lastStatus: TaskStatus) {
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
        let store = UnreadStore()
        store.observe(engine) { .inactive }
        let transcripts = TranscriptStore()
        let marked = chatTab()
        let other = chatTab()
        for tab in [marked, other] { tab.sessionJSONLPath = "/\(tab.id).jsonl" }
        marked.unreadMessageID = "m1"
        let tabs = [marked.id: marked, other.id: other]
        let persistence = UnreadPersistence(unread: store, transcripts: transcripts, codexItems: CodexItemStore(), codexCache: nil)
        persistence.install { tabs[$0] }
        let restoreStatuses = { for tab in [marked, other] { engine.restore(tabID: tab.id, taskID: self.task, lastStatus: lastStatus) } }

        if statusRestoresFirst { restoreStatuses() }
        persistence.restore([marked, other])
        if !statusRestoresFirst { restoreStatuses() }
        transcripts.streamReportedLatestMessage(tabID: marked.id, messageID: "m1")
        transcripts.streamReportedLatestMessage(tabID: other.id, messageID: "m2")

        #expect(store.isUnread(tabID: marked.id))
        #expect(marked.unreadMessageID == "m1")
        #expect(!store.isUnread(tabID: other.id))
        #expect(other.unreadMessageID == nil)
    }

    @Test func forgettingATabClearsItsStoredMark() {
        let chat = chatTab()
        chat.unreadMessageID = "m1"

        TaskStore.forgetTab(chat)

        #expect(chat.unreadMessageID == nil)
    }

    // MARK: - Terminal marks

    @Test func aTerminalMarkIsStoredAndClearedOnTheTab() {
        let store = UnreadStore()
        let terminal = TaskTab(kind: .terminal, orderIndex: 0)
        let chat = chatTab()
        let tabs = [terminal.id: terminal, chat.id: chat]
        persistence(store).install { tabs[$0] }

        store.markUnread([terminal.id, chat.id])
        #expect(terminal.terminalUnread)
        #expect(!chat.terminalUnread)

        store.markRead([terminal.id])
        #expect(!terminal.terminalUnread)
    }

    @Test func aTerminalMarkComesBackAtLaunchWithNothingToConfirm() {
        let store = UnreadStore()
        let terminal = TaskTab(kind: .terminal, orderIndex: 0)
        terminal.terminalUnread = true
        let agent = chatTab()
        agent.terminalUnread = true

        persistence(store).restore([terminal, agent])

        #expect(store.isUnread(tabID: terminal.id))
        #expect(!store.isUnread(tabID: agent.id))
        #expect(!agent.terminalUnread)
    }

    @Test func forgettingATerminalTabKeepsItsStoredMarkForUnarchive() throws {
        let context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        let task = TaskStore.createTask(in: context, siblings: [], firstTab: .terminal)
        let terminal = task.tabs[0]
        terminal.terminalUnread = true
        UnreadStore.shared.restoreTerminalMark(tabID: terminal.id)
        defer { UnreadStore.shared.forget(tabID: terminal.id) }

        TaskStore.archive(task)
        #expect(!UnreadStore.shared.isUnread(tabID: terminal.id))
        #expect(terminal.terminalUnread)

        TaskStore.unarchive(task)
        #expect(UnreadStore.shared.isUnread(tabID: terminal.id))
    }

    @Test func aTerminalMarkIsSavedWithoutWaitingForAnotherWrite() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "unread-\(UUID().uuidString).store")
        defer {
            for suffix in ["", "-shm", "-wal"] {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
            }
        }
        let schema = Schema([TaskGroup.self, WorkTask.self, TaskTab.self])
        let tabID: UUID
        do {
            let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url)]))
            let task = TaskStore.createTask(in: context, siblings: [], firstTab: .terminal)
            let terminal = task.tabs[0]
            tabID = terminal.id
            try context.save()
            let store = UnreadStore()
            persistence(store).install { $0 == terminal.id ? terminal : nil }

            store.markUnread([terminal.id])
        }

        let reopened = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url)]))
        let tabs = try reopened.fetch(FetchDescriptor<TaskTab>())
        #expect(tabs.first { $0.id == tabID }?.terminalUnread == true)
    }
}
