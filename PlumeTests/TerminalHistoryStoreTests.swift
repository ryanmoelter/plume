import Foundation
import Testing
@testable import Plume

/// Checkpoints are private, rewritten only when the trimmed text changes, and
/// deleted in the order calls arrive. Replay reads a copy, so the checkpoint
/// survives it. The launch sweep keeps known tabs' recent files.
struct TerminalHistoryDiskTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "terminal-history-\(UUID().uuidString)")
    private let tab = UUID()

    private func disk(now: Date = Date()) -> TerminalHistoryDisk {
        TerminalHistoryDisk(directory: directory, now: { now })
    }

    private func permissions(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
    }

    private func contents(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    @Test func writesATrimmedPrivateCheckpoint() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "$ ls\nfile\u{1B}]0;title\u{07}\n\n", tabID: tab)
        disk.waitForWrites(timeout: 5)

        #expect(contents(disk.file(for: tab)) == "\u{1B}[0m$ ls\nfile\u{1B}[0m\n")
        #expect(permissions(disk.file(for: tab)) == 0o600)
        #expect(permissions(directory) == 0o700)
    }

    @Test func rewritesOnlyWhenTheTextChanges() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        let file = disk.file(for: tab)
        disk.write(screen: "a", tabID: tab)
        disk.waitForWrites(timeout: 5)
        let old = Date(timeIntervalSince1970: 1_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)

        disk.write(screen: "a\n\n", tabID: tab)
        disk.waitForWrites(timeout: 5)
        #expect((try FileManager.default.attributesOfItem(atPath: file.path))[.modificationDate] as? Date == old)

        disk.write(screen: "b", tabID: tab)
        disk.waitForWrites(timeout: 5)
        #expect(contents(file) == "\u{1B}[0mb\u{1B}[0m\n")
    }

    @Test func aBlankScreenDeletesTheCheckpoint() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "a", tabID: tab)
        disk.write(screen: "\n\n", tabID: tab)
        disk.waitForWrites(timeout: 5)

        #expect(!FileManager.default.fileExists(atPath: disk.file(for: tab).path))
    }

    @Test func aWriteQueuedBeforeADeleteDoesNotRecreateTheFile() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: String(repeating: "line\n", count: 2000), tabID: tab)
        disk.delete(tabID: tab)
        disk.waitForWrites(timeout: 5)

        #expect(!FileManager.default.fileExists(atPath: disk.file(for: tab).path))
    }

    @Test func theSameTextIsWrittenAgainAfterADelete() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "a", tabID: tab)
        disk.delete(tabID: tab)
        disk.write(screen: "a", tabID: tab)
        disk.waitForWrites(timeout: 5)

        #expect(FileManager.default.fileExists(atPath: disk.file(for: tab).path))
    }

    @Test func aReplayCopyEndsWithADatedMarkerAndLeavesTheCheckpoint() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "hello", tabID: tab)
        disk.waitForWrites(timeout: 5)
        let captured = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: captured], ofItemAtPath: disk.file(for: tab).path)

        let copy = try #require(await disk.makeReplayCopy(tabID: tab))

        #expect(copy.deletingLastPathComponent().standardizedFileURL == disk.replayDirectory.standardizedFileURL)
        #expect(contents(copy) == "\u{1B}[0mhello\u{1B}[0m\n" + TerminalHistoryDisk.replayFooter(capturedAt: captured))
        #expect(permissions(copy) == 0o600)
        #expect(permissions(disk.replayDirectory) == 0o700)
        #expect(FileManager.default.fileExists(atPath: disk.file(for: tab).path))
        #expect(await disk.makeReplayCopy(tabID: tab) != copy)
    }

    @Test func theMarkerIsDimAndClosesStyleAndLinks() {
        let footer = TerminalHistoryDisk.replayFooter(capturedAt: Date(timeIntervalSince1970: 0))
        #expect(footer.hasPrefix("\u{1B}[0m\u{1B}]8;;\u{1B}\\\u{1B}[2mRestored · "))
        #expect(footer.hasSuffix("\u{1B}[0m\n"))
    }

    @Test func noCheckpointMeansNoReplayCopy() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await disk().makeReplayCopy(tabID: tab) == nil)
    }

    @Test func theSweepEmptiesReplayAndDropsOrphansAndOldFiles() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let disk = disk(now: now)
        let kept = UUID(), orphan = UUID(), stale = UUID()
        for id in [kept, orphan, stale] { disk.write(screen: "x", tabID: id) }
        disk.waitForWrites(timeout: 5)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-31 * 24 * 60 * 60)],
            ofItemAtPath: disk.file(for: stale).path
        )
        let copy = try #require(await disk.makeReplayCopy(tabID: kept))

        disk.sweep(keeping: [kept, stale])
        disk.waitForWrites(timeout: 5)

        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(FileManager.default.fileExists(atPath: disk.file(for: kept).path))
        #expect(!FileManager.default.fileExists(atPath: disk.file(for: orphan).path))
        #expect(!FileManager.default.fileExists(atPath: disk.file(for: stale).path))
    }

    @Test func aReplayCopyWaitsForQueuedChanges() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        let other = UUID()
        disk.write(screen: "old", tabID: tab)
        disk.write(screen: "new", tabID: tab)
        disk.write(screen: "gone", tabID: other)
        disk.delete(tabID: other)

        let copy = try #require(await disk.makeReplayCopy(tabID: tab))

        #expect(contents(copy)?.hasPrefix("\u{1B}[0mnew\u{1B}[0m\n") == true)
        #expect(await disk.makeReplayCopy(tabID: other) == nil)
    }

    @Test func aSweepWithoutKnownTabsKeepsOrphans() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "x", tabID: tab)
        disk.waitForWrites(timeout: 5)

        disk.sweep(keeping: nil)
        disk.waitForWrites(timeout: 5)

        #expect(FileManager.default.fileExists(atPath: disk.file(for: tab).path))
    }

    @Test func deleteAllRemovesEverything() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "x", tabID: tab)
        disk.waitForWrites(timeout: 5)
        _ = await disk.makeReplayCopy(tabID: tab)

        disk.deleteAll()
        disk.waitForWrites(timeout: 5)

        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}

@MainActor
struct TerminalHistoryStoreTests {
    @Test func onlyAShellTheTabsViewStartedRecords() {
        #expect(TerminalHistoryStore.recordsHistory(kind: .terminal, hasExistingSession: false))
        #expect(!TerminalHistoryStore.recordsHistory(kind: .terminal, hasExistingSession: true))
        #expect(!TerminalHistoryStore.recordsHistory(kind: .agent, hasExistingSession: false))
        #expect(!TerminalHistoryStore.recordsHistory(kind: .agent, hasExistingSession: true))
    }

    @Test func turnedOffMakesNoReplayCopy() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "terminal-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = TerminalHistoryDisk(directory: directory)
        let tab = UUID()
        disk.write(screen: "x", tabID: tab)
        disk.waitForWrites(timeout: 5)
        let store = TerminalHistoryStore(disk: disk)

        store.isEnabled = { false }
        #expect(await store.replayCopy(for: tab) == nil)
        store.isEnabled = { true }
        #expect(await store.replayCopy(for: tab) != nil)
    }
}
