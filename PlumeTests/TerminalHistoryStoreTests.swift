import Foundation
import GhosttyTerminal
import SwiftData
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

    @Test func theSameTextOnlyMovesTheDate() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 2_000)
        let disk = disk(now: now)
        let file = disk.file(for: tab)
        disk.write(screen: "a", tabID: tab)
        disk.waitForWrites(timeout: 5)
        let inode = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int

        disk.write(screen: "a\n\n", tabID: tab)
        disk.waitForWrites(timeout: 5)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.modificationDate] as? Date == now)
        #expect(attributes[.systemFileNumber] as? Int == inode)

        disk.write(screen: "b", tabID: tab)
        disk.waitForWrites(timeout: 5)
        #expect(contents(file) == "\u{1B}[0mb\u{1B}[0m\n")
    }

    @Test func theSameTextIsWrittenAgainWhenTheFileIsGone() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "a", tabID: tab)
        disk.waitForWrites(timeout: 5)
        try FileManager.default.removeItem(at: disk.file(for: tab))

        disk.write(screen: "a", tabID: tab)
        disk.waitForWrites(timeout: 5)

        #expect(FileManager.default.fileExists(atPath: disk.file(for: tab).path))
    }

    @Test func aBlankScreenKeepsTheCheckpoint() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "a", tabID: tab)
        disk.write(screen: "\n\n", tabID: tab)
        disk.waitForWrites(timeout: 5)

        #expect(contents(disk.file(for: tab)) == "\u{1B}[0ma\u{1B}[0m\n")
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

        let replay = try #require(await disk.makeReplay(tabID: tab))
        let copy = replay.copy

        #expect(replay.marker == TerminalHistoryDisk.replayMarker(capturedAt: captured))
        #expect(copy.deletingLastPathComponent().standardizedFileURL == disk.replayDirectory.standardizedFileURL)
        #expect(contents(copy) == "\u{1B}[0mhello\u{1B}[0m\n" + TerminalHistoryDisk.replayFooter(marker: replay.marker))
        #expect(permissions(copy) == 0o600)
        #expect(permissions(disk.replayDirectory) == 0o700)
        #expect(FileManager.default.fileExists(atPath: disk.file(for: tab).path))
        #expect(await disk.makeReplay(tabID: tab)?.copy != copy)
    }

    @Test func aCheckpointChangedOnDiskReplaysNoQuery() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "hello", tabID: tab)
        disk.waitForWrites(timeout: 5)
        try Data("a\u{1B}[c\u{1B}[6n\u{1B}]11;?\u{07}b\n".utf8).write(to: disk.file(for: tab))

        let replay = try #require(await disk.makeReplay(tabID: tab))

        #expect(contents(replay.copy) == "ab\n" + TerminalHistoryDisk.replayFooter(marker: replay.marker))
    }

    @Test func eachRestoreShowsOneMarker() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "hello", tabID: tab)
        let first = try #require(await disk.makeReplay(tabID: tab))

        disk.write(screen: "hello\n\(first.marker)   \n$ ", tabID: tab, droppingMarker: first.marker)
        let second = try #require(await disk.makeReplay(tabID: tab))

        #expect(contents(second.copy)?.components(separatedBy: "Restored · ").count == 2)
        #expect(contents(second.copy)?.hasPrefix("\u{1B}[0mhello\n$") == true)
    }

    @Test func relaunchingDropsTheLoginLinesAtTheTopOnly() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        let quoted = "Last login: Tue Dec  1 08:00:00 on ttys009"
        var screen = "Last login: Tue Dec 22 09:37:18 on console\n$ cat log\n\(quoted)"
        for time in ["09:38:50", "09:39:18"] {
            disk.write(screen: screen, tabID: tab)
            let replay = try #require(await disk.makeReplay(tabID: tab))
            #expect(contents(replay.copy) == "\u{1B}[0m$ cat log\n\(quoted)\u{1B}[0m\n" + TerminalHistoryDisk.replayFooter(marker: replay.marker))
            screen = "Last login: Tue Dec  2 \(time) from host.local\n$ cat log\n\(quoted)"
        }
    }

    @Test(arguments: ["Last login: yesterday", "Last login: Tue Dec 22 09:37:18 on ttys001 by me", "  Last login: Tue Dec 22 09:37:18 on console"])
    func aLineThatOnlyLooksLikeLoginsStays(line: String) {
        #expect(TerminalHistoryTrimmer.prepare("\(line)\n$ ")?.contains("Last login") == true)
    }

    @Test func theMarkerHoldsNoSpaceThatReadsBackDifferently() {
        let marker = TerminalHistoryDisk.replayMarker(capturedAt: Date(timeIntervalSince1970: 0))
        #expect(marker.allSatisfy { !$0.isWhitespace || $0 == " " })
    }

    @Test func aDeleteTakesTheReplayCopiesOfThatTabOnly() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        let other = UUID()
        for id in [tab, other] { disk.write(screen: "x", tabID: id) }
        let mine = try #require(await disk.makeReplay(tabID: tab))
        let theirs = try #require(await disk.makeReplay(tabID: other))

        disk.delete(tabID: tab)
        disk.waitForWrites(timeout: 5)

        #expect(!FileManager.default.fileExists(atPath: mine.copy.path))
        #expect(FileManager.default.fileExists(atPath: theirs.copy.path))
    }

    @Test func theMarkerIsDimAndClosesStyleAndLinks() {
        let footer = TerminalHistoryDisk.replayFooter(marker: "Restored · now")
        #expect(footer.hasPrefix("\u{1B}[0m\u{1B}]8;;\u{1B}\\\u{1B}[2mRestored · now"))
        #expect(footer.hasSuffix("\u{1B}[0m\n"))
    }

    @Test func noCheckpointMeansNoReplayCopy() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await disk().makeReplay(tabID: tab) == nil)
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
        let copy = try #require(await disk.makeReplay(tabID: kept)).copy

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

        let copy = try #require(await disk.makeReplay(tabID: tab)).copy

        #expect(contents(copy)?.hasPrefix("\u{1B}[0mnew\u{1B}[0m\n") == true)
        #expect(await disk.makeReplay(tabID: other) == nil)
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
        _ = await disk.makeReplay(tabID: tab)

        disk.deleteAll()
        disk.waitForWrites(timeout: 5)

        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}

@MainActor
struct TerminalHistoryStoreTests {
    @Test func onlyAShellTheTabsViewStartedRecords() {
        #expect(TerminalHistoryStore.recordsHistory(kind: .terminal))
        #expect(!TerminalHistoryStore.recordsHistory(kind: .agent))
    }

    @Test func anArchivedOrDeletedTabStartsNoShell() throws {
        let container = try ModelContainer(
            for: WorkTask.self, TaskGroup.self, TaskTab.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = TaskStore.addTab(to: task, kind: .terminal, in: context)
        #expect(TerminalHistoryStore.canStartShell(in: tab))

        task.isArchived = true
        #expect(!TerminalHistoryStore.canStartShell(in: tab))
        task.isArchived = false
        TaskStore.closeTab(tab, in: context)
        #expect(!TerminalHistoryStore.canStartShell(in: tab))
    }

    @Test func aCloseCountsWithNoSessionRunning() {
        let tab = UUID()
        let before = SurfaceManager.shared.closeCount(for: tab)
        SurfaceManager.shared.closeSession(for: tab)
        #expect(SurfaceManager.shared.closeCount(for: tab) != before)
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
        #expect(await store.makeReplay(for: tab) == nil)
        store.isEnabled = { true }
        #expect(await store.makeReplay(for: tab) != nil)
    }
}

/// A capture may replace the checkpoint only once the whole replay is on
/// screen, which its marker shows.
struct TerminalReplayTests {
    @Test func theMarkerOnScreenMeansPrinted() {
        let replay = TerminalReplay(copy: URL(filePath: "/nonexistent"), marker: "Restored · now")
        #expect(!replay.isPrinted(on: "old outp", sinceStart: .seconds(1)))
        #expect(!replay.isPrinted(on: "say Restored · now", sinceStart: .seconds(1)))
        #expect(replay.isPrinted(on: "old output\nRestored · now\n$ ", sinceStart: .seconds(1)))
    }

    @Test func aClearedMarkerCountsOnceTheShellTookTheCopy() throws {
        let copy = FileManager.default.temporaryDirectory.appending(path: "replay-\(UUID().uuidString)")
        try Data().write(to: copy)
        let replay = TerminalReplay(copy: copy, marker: "Restored · now")
        #expect(!replay.isPrinted(on: "$ ", sinceStart: .seconds(60)))
        replay.discard()
        #expect(replay.isPrinted(on: "$ ", sinceStart: .seconds(60)))
    }
}

/// The read covers the newest lines whatever the row count it is given.
struct TerminalScreenTailTests {
    /// Ghostty clamps a row past the end to the last one.
    private func reader(_ rows: [String], starts: @escaping (Int) -> Void = { _ in }) -> (Int) -> String? {
        { start in
            starts(start)
            return rows[min(start, rows.count - 1)...].joined(separator: "\n")
        }
    }

    private let rows = (0..<10_000).map { "line \($0)" }

    @Test func aLongScrollbackIsReadOnceNearItsEnd() throws {
        var starts: [Int] = []
        let tail = try #require(TerminalScreenTail.read(
            lines: 2000, maxBytes: .max, totalRows: 10_000, gridRows: 50, readFrom: reader(rows) { starts.append($0) }
        ))
        #expect(starts == [7900])
        #expect(!tail.isWholeScreen)
        #expect(tail.text.hasSuffix("line 9999"))
    }

    @Test func aRowCountFromBeforeAClearStillReadsEverything() throws {
        let tail = try #require(TerminalScreenTail.read(
            lines: 2000, maxBytes: .max, totalRows: 50_000, gridRows: 50, readFrom: reader(Array(rows.prefix(100)))
        ))
        #expect(tail.isWholeScreen)
        #expect(tail.lineCount == 100)
    }

    @Test func aRowCountThatTrailsKeepsTheNewestLines() throws {
        let tail = try #require(TerminalScreenTail.read(
            lines: 2000, maxBytes: .max, totalRows: 0, gridRows: 50, readFrom: reader(rows)
        ))
        #expect(tail.text.hasSuffix("line 9999"))
    }

    @Test func enoughBytesEndTheSearchForMoreLines() throws {
        var reads = 0
        let wide = Array(repeating: String(repeating: "x", count: 400), count: 10_000)
        _ = TerminalScreenTail.read(lines: 2000, maxBytes: 1000, totalRows: 10_000, gridRows: 50) { start in
            reads += 1
            return wide[start...].joined()
        }
        #expect(reads == 1)
    }

    @Test func noSurfaceReadsNothing() {
        #expect(TerminalScreenTail.read(lines: 1, maxBytes: 1, totalRows: 1, gridRows: 1) { _ in nil } == nil)
    }
}

/// A program that reads keys itself puts its tty in raw mode. The tab's own
/// shell does too, and is told apart by its place under the session leader.
struct TerminalForegroundTests {
    @Test func readsATtysMode() throws {
        var main: Int32 = 0, replica: Int32 = 0
        var name = [CChar](repeating: 0, count: 128)
        try #require(openpty(&main, &replica, &name, nil, nil) == 0)
        defer { close(main); close(replica) }
        let tty = String(cString: name)
        #expect(!TerminalForeground.isRaw(tty: tty))

        var settings = termios()
        tcgetattr(replica, &settings)
        cfmakeraw(&settings)
        tcsetattr(replica, TCSANOW, &settings)
        #expect(TerminalForeground.isRaw(tty: tty))
        #expect(!TerminalForeground.isRaw(tty: "/dev/no-such-tty"))
    }

    @Test func findsAProcessesParent() {
        #expect(TerminalForeground.parent(of: getpid()) == getppid())
    }

    @Test func onlyAShellInTheShellsPlaceIsTheTabsShell() throws {
        #expect(!TerminalForeground.isTabShell(getpid()))
        #expect(TerminalForeground.executableName(of: 1) == "launchd")
        #expect(TerminalForeground.isShell(named: "fish", loginShell: "/bin/zsh"))
        #expect(TerminalForeground.isShell(named: "myshell", loginShell: "/opt/bin/myshell"))
        for program in ["vim", "less", "login", "claude"] {
            #expect(!TerminalForeground.isShell(named: program, loginShell: "/bin/zsh"))
        }
    }

    @Test func aProgramThatKeepsSettingItsTitleCountsOnce() {
        var boundaries = CommandBoundaries()
        let reports: [pid_t?] = [nil, 10, 10, 10, nil, nil, 11, 11, 12]
        #expect(reports.map { boundaries.isBoundary(program: $0) } == [true, true, false, false, true, true, true, false, true])
    }
}

@MainActor
struct ClosedTerminalSessionTests {
    @Test func aLateTitleSavesNothing() {
        GhosttyRuntime.shared.start()
        let id = UUID()
        let session = SurfaceManager.shared.session(for: id, options: .init())
        session.recordsHistory = true
        #expect(session.onTitleReport != nil)

        SurfaceManager.shared.closeSession(for: id)

        #expect(!session.recordsHistory)
        #expect(session.onTitleReport == nil)
    }
}

@MainActor
struct MovedAsideStoreTests {
    @Test func aStoreMovedAsideCountsForAsLongAsItsOutputIsKept() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "moved-aside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appending(path: "Plume.store")
        try Data("not a database".utf8).write(to: store)
        try Data().write(to: directory.appending(path: "Plume.store.backup.bak"))
        #expect(!PlumeApp.wasMovedAsideRecently(store))

        _ = PlumeApp.makeModelContainer(at: store)

        #expect(PlumeApp.wasMovedAsideRecently(store))
        #expect(PlumeApp.wasMovedAsideRecently(store, now: .now + TerminalHistoryDisk.maxAge - 60))
        #expect(!PlumeApp.wasMovedAsideRecently(store, now: .now + TerminalHistoryDisk.maxAge + 60))
    }
}
