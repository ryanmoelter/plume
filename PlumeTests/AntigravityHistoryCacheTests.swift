import Foundation
import Testing
@testable import Plume

@MainActor
struct AntigravityHistoryCacheTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "plume-antigravity-history-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func assistantEntry(_ id: String, text: String = "Hello", isLive: Bool = false) -> AntigravityItemStore.Entry {
        AntigravityItemStore.Entry(
            id: id,
            kind: .assistantText(text: text, images: []),
            isLive: isLive
        )
    }

    @Test func roundTripPreservesAllEntryKindsOrderingPlanPathAndNormalizesIsLive() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabID = UUID()
        let image = ChatImage(mediaType: "image/png", base64: "iVBORw0KGgo=")
        let toolSnapshot = AntigravityItemStore.ToolCallSnapshot(
            id: "call_1",
            title: "Edit App.swift",
            rawToolName: "edit_file",
            kind: "edit",
            status: "completed",
            content: [.object(["type": .string("text"), "text": .string("Done")])],
            diffs: [],
            locations: [.object(["path": .string("Sources/App.swift")])],
            rawInput: .object(["Path": .string("Sources/App.swift")]),
            rawOutput: .string("OK"),
            workflowRunID: nil,
            planMarkdown: nil,
            planFilePath: nil
        )
        let entries: [AntigravityItemStore.Entry] = [
            AntigravityItemStore.Entry(id: "user-1", kind: .user(blocks: [.markdown("Hi"), .image(image)]), isLive: false),
            AntigravityItemStore.Entry(id: "thought-2", kind: .thought(text: "Thinking..."), isLive: true),
            AntigravityItemStore.Entry(id: "call_1", kind: .toolCall(toolSnapshot), isLive: true),
            AntigravityItemStore.Entry(
                id: "plan-3",
                kind: .plan(entries: [.init(content: "Ship cache", status: "in_progress", priority: "high")]),
                isLive: true
            ),
            AntigravityItemStore.Entry(id: "assistant-4", kind: .assistantText(text: "All set!", images: [image]), isLive: true)
        ]
        let updatedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let snapshot = AntigravityHistoryCache.Snapshot(
            sessionID: "sess_1",
            updatedAt: updatedAt,
            entries: entries,
            planFilePath: "/Users/tester/.gemini/antigravity-cli/brain/sess_1/plan.md"
        )
        #expect(snapshot.orderedEntries.allSatisfy { !$0.isLive })

        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)
        await cache.schedule(tabID: tabID, snapshot: snapshot)
        await cache.flush(tabID: tabID)

        let reopened = AntigravityHistoryCache(directory: directory)
        let loaded = try #require(await reopened.load(tabID: tabID, sessionID: "sess_1"))
        #expect(loaded == snapshot)
        #expect(loaded.order == ["user-1", "thought-2", "call_1", "plan-3", "assistant-4"])
        #expect(loaded.planFilePath == "/Users/tester/.gemini/antigravity-cli/brain/sess_1/plan.md")
        #expect(loaded.orderedEntries.allSatisfy { !$0.isLive })

        let dirValues = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(dirValues.isExcludedFromBackup == true)
    }

    @Test func supersededSnapshotsAreNeverBuiltBeforeDebounceOrFlush() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabID = UUID()
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)
        let latest = AntigravityHistoryCache.Snapshot(sessionID: "sess_1", entries: [assistantEntry("assistant-2", text: "Latest")])

        await cache.schedule(tabID: tabID) {
            Issue.record("Built superseded snapshot before debounce")
            return latest
        }
        await cache.schedule(tabID: tabID) { latest }
        await cache.flush(tabID: tabID)

        #expect(await cache.load(tabID: tabID, sessionID: "sess_1") == latest)
    }

    @Test func pendingWritesCoalesceAndSessionIDMismatchIsRejected() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabID = UUID()
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)
        let old = AntigravityHistoryCache.Snapshot(sessionID: "sess_old", entries: [assistantEntry("assistant-1", text: "Old")])
        let new = AntigravityHistoryCache.Snapshot(sessionID: "sess_new", entries: [assistantEntry("assistant-1", text: "New")])

        await cache.schedule(tabID: tabID, snapshot: old)
        await cache.flush(tabID: tabID)
        #expect(await cache.load(tabID: tabID, sessionID: "sess_new") == nil)

        await cache.schedule(tabID: tabID, snapshot: old)
        await cache.schedule(tabID: tabID, snapshot: new)
        #expect(await cache.load(tabID: tabID, sessionID: "sess_old") == nil)
        #expect(await cache.load(tabID: tabID, sessionID: "sess_new") == new)

        await cache.flushAll()
        let reopened = AntigravityHistoryCache(directory: directory)
        #expect(await reopened.load(tabID: tabID, sessionID: "sess_old") == nil)
        #expect(await reopened.load(tabID: tabID, sessionID: "sess_new") == new)
    }

    @Test func debounceWritesAutomaticallyAfterInterval() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabID = UUID()
        let cache = AntigravityHistoryCache(directory: directory, debounce: .milliseconds(25))
        let snapshot = AntigravityHistoryCache.Snapshot(sessionID: "sess_debounce", entries: [assistantEntry("assistant-1", text: "Debounced")])

        await cache.schedule(tabID: tabID, snapshot: snapshot)
        let file = directory.appending(path: tabID.uuidString + ".json")
        while !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(10))
        }

        let reopened = AntigravityHistoryCache(directory: directory)
        #expect(await reopened.load(tabID: tabID, sessionID: "sess_debounce") == snapshot)
    }

    @Test func removalCancelsPendingWriteAndDeletesExistingSnapshot() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabID = UUID()
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)
        let snapshot = AntigravityHistoryCache.Snapshot(sessionID: "sess_1", entries: [assistantEntry("assistant-1")])

        await cache.schedule(tabID: tabID, snapshot: snapshot)
        await cache.flushAll()
        await cache.schedule(tabID: tabID, snapshot: snapshot)
        await cache.remove(tabID: tabID)
        await cache.flushAll()

        #expect(await cache.load(tabID: tabID, sessionID: "sess_1") == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: tabID.uuidString + ".json").path))
    }

    @Test func corruptAndUnsupportedVersionFilesAreCacheMisses() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabID = UUID()
        let file = directory.appending(path: tabID.uuidString + ".json")
        let cache = AntigravityHistoryCache(directory: directory)

        try Data("not json".utf8).write(to: file)
        #expect(await cache.load(tabID: tabID, sessionID: "sess_1") == nil)

        try Data(#"{"version":99,"sessionID":"sess_1","updatedAt":0,"order":[],"entries":{}}"#.utf8).write(to: file)
        #expect(await cache.load(tabID: tabID, sessionID: "sess_1") == nil)
    }

    @Test func entryAndByteLimitsKeepOrderedSuffixOfWholeEntries() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tabID = UUID()
        var limits = AntigravityHistoryCache.Limits()
        limits.maximumEntries = 2
        limits.maximumFileBytes = 600
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest, limits: limits)
        let e1 = assistantEntry("assistant-1", text: "one")
        let e2 = assistantEntry("assistant-2", text: String(repeating: "a", count: 250))
        let e3 = assistantEntry("assistant-3", text: String(repeating: "b", count: 250))
        let snapshot = AntigravityHistoryCache.Snapshot(sessionID: "sess_1", entries: [e1, e2, e3])

        await cache.schedule(tabID: tabID, snapshot: snapshot)
        await cache.flush(tabID: tabID)

        let loaded = try #require(await cache.load(tabID: tabID, sessionID: "sess_1"))
        #expect(loaded.order == ["assistant-3"])
        #expect(loaded.orderedEntries == [e3])
        let size = try directory.appending(path: tabID.uuidString + ".json").resourceValues(forKeys: [.fileSizeKey]).fileSize
        #expect(try #require(size) <= limits.maximumFileBytes)
    }

    @Test func directoryBudgetEvictsOldCacheFilesAndPreservesNonCacheFiles() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let unrelated = directory.appending(path: "notes.json")
        try Data("keep".utf8).write(to: unrelated)

        var limits = AntigravityHistoryCache.Limits()
        limits.maximumFiles = 1
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest, limits: limits)
        let first = UUID()
        let second = UUID()
        let snapshot = AntigravityHistoryCache.Snapshot(sessionID: "sess_1", entries: [assistantEntry("assistant-1")])

        await cache.schedule(tabID: first, snapshot: snapshot)
        await cache.flush(tabID: first)
        await cache.schedule(tabID: second, snapshot: snapshot)
        await cache.flush(tabID: second)

        #expect(await cache.load(tabID: first, sessionID: "sess_1") == nil)
        #expect(await cache.load(tabID: second, sessionID: "sess_1") == snapshot)
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    /// An image that doesn't fit costs its own data, never the messages before
    /// it, and older images go first.
    @Test func anOversizedImageLeavesTheRestOfTheHistory() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var limits = AntigravityHistoryCache.Limits()
        limits.maximumFileBytes = 4_000
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest, limits: limits)
        func image(_ bytes: Int) -> ChatImage { ChatImage(mediaType: "image/png", base64: String(repeating: "A", count: bytes)) }

        for (older, newest, survivors) in [(100, 5_000, [100, 0]), (2_500, 2_500, [0, 2_500])] {
            let tabID = UUID()
            let store = AntigravityItemStore(cache: cache)
            store.bind(tabID: tabID, sessionID: "sess")
            store.recordUserMessage(tabID: tabID, blocks: [.text("Older"), .image(image(older))])
            store.recordUserMessage(
                tabID: tabID, blocks: [.text("Newest"), .image(image(newest))],
                written: [.text("Newest"), .image(image(newest))]
            )
            await store.flush(tabID: tabID)
            #expect(store.unansweredMessages(forTab: tabID) == [[.text("Newest"), .image(image(newest))]])

            let relaunched = AntigravityItemStore(cache: cache)
            await relaunched.restore(tabID: tabID, sessionID: "sess")
            let blocks = relaunched.transcript(forTab: tabID)?.messages.map(\.blocks) ?? []
            #expect(blocks == [
                [.markdown("Older"), .image(image(survivors[0]))],
                [.markdown("Newest"), .image(image(survivors[1]))],
            ])
            let returned: [UserContentBlock] = survivors[1] == 0 ? [] : [.image(image(survivors[1]))]
            #expect(relaunched.unansweredMessages(forTab: tabID) == [[.text("Newest")] + returned])
            #expect(relaunched.holdsHistoryBeyondUnansweredMessages(forTab: tabID))
        }
    }

    @Test func anUnansweredImageIsSavedOnce() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest)
        let tabID = UUID()
        let store = AntigravityItemStore(cache: cache)
        store.bind(tabID: tabID, sessionID: "sess")
        let image = ChatImage(mediaType: "image/png", base64: "UniqueImageData")
        store.recordUserMessage(
            tabID: tabID, blocks: [.text("A note\n\nMine"), .image(image)], written: [.text("Mine"), .image(image)]
        )
        await store.flush(tabID: tabID)

        let saved = try String(contentsOf: directory.appending(path: tabID.uuidString + ".json"), encoding: .utf8)
        #expect(saved.components(separatedBy: "UniqueImageData").count == 2)
        #expect(store.unansweredMessages(forTab: tabID) == [[.text("Mine"), .image(image)]])
    }

    /// Text alone over the limit is dropped rather than taking the rest along.
    @Test func anEntryThatCannotFitDoesNotEmptyTheHistory() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var limits = AntigravityHistoryCache.Limits()
        limits.maximumFileBytes = 1_000
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest, limits: limits)
        let tabID = UUID()
        let kept = assistantEntry("assistant-1", text: "kept")
        let huge = assistantEntry("assistant-2", text: String(repeating: "a", count: 2_000))
        await cache.schedule(tabID: tabID, snapshot: .init(sessionID: "sess", entries: [kept, huge]))
        await cache.flush(tabID: tabID)

        #expect(await cache.load(tabID: tabID, sessionID: "sess")?.orderedEntries == [kept])
    }

    /// An entry whose ID expands under JSON escaping (`"`, `/`, `\`) must not
    /// slip past the per-entry size filter and empty the history.
    @Test(.hangGuard) func anOversizedEntryWithEscapedIDCharactersDoesNotEmptyTheHistory() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var limits = AntigravityHistoryCache.Limits()
        limits.maximumFileBytes = 1_000
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest, limits: limits)
        let tabID = UUID()
        let kept = assistantEntry("assistant-1", text: "kept")
        // 150 slashes/quotes expand to 300 bytes each time the ID is encoded (3x total: entry, order, key).
        let escapedID = String(repeating: "/\"", count: 75)
        let hugeEscaped = assistantEntry(escapedID, text: String(repeating: "x", count: 80))
        await cache.schedule(tabID: tabID, snapshot: .init(sessionID: "sess", entries: [kept, hugeEscaped]))
        await cache.flush(tabID: tabID)

        #expect(await cache.load(tabID: tabID, sessionID: "sess")?.orderedEntries == [kept])
    }

    /// Messages that alone fill the file make room for the newest image and
    /// the unanswered one, losing the oldest messages instead.
    @Test func imagesKeepRoomWhenTheTextFillsTheFile() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var limits = AntigravityHistoryCache.Limits()
        limits.maximumFileBytes = 8_000
        let cache = AntigravityHistoryCache(directory: directory, debounce: .neverInATest, limits: limits)
        func image(_ letter: String) -> ChatImage {
            ChatImage(mediaType: "image/png", base64: String(repeating: letter, count: 1_000))
        }
        let long = (1...30).map { assistantEntry("assistant-\($0)", text: String(repeating: "a", count: 300)) }
        func message(_ id: String, _ image: ChatImage, unanswered: Bool) -> AntigravityItemStore.Entry {
            .init(
                id: id, kind: .user(blocks: [.markdown(id), .image(image)]), isLive: false,
                unanswered: unanswered ? .init() : nil
            )
        }
        let waiting = message("user-31", image("U"), unanswered: true)
        let older = message("user-32", image("O"), unanswered: false)
        let newest = message("user-33", image("N"), unanswered: false)
        let tabID = UUID()
        await cache.schedule(tabID: tabID, snapshot: .init(sessionID: "sess", entries: long + [waiting, older, newest]))
        await cache.flush(tabID: tabID)

        let kept = try #require(await cache.load(tabID: tabID, sessionID: "sess")?.orderedEntries)
        #expect(kept.contains(waiting))
        #expect(kept.contains(newest))
        #expect(kept.contains(long[29]))
        #expect(!kept.contains(long[0]))
    }
}
