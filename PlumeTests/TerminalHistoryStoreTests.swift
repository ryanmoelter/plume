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

    @Test func backupsSkipTheFolder() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        func isExcluded() throws -> Bool? {
            try URL(filePath: directory.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        disk.write(screen: "a", tabID: tab)
        disk.waitForWrites(timeout: 5)
        #expect(try isExcluded() == true)

        disk.deleteAll()
        disk.write(screen: "a", tabID: tab)
        disk.waitForWrites(timeout: 5)
        #expect(try isExcluded() == true)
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

    @Test func whatAnInterruptedWriteLeftIsDeleted() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        let other = UUID()
        func leaveTemporary(_ id: UUID) throws -> URL {
            let url = directory.appending(path: "\(id.uuidString).txt.sb-1a2b3c4d-AbCdEf")
            try Data("partial".utf8).write(to: url)
            return url
        }
        disk.write(screen: "a", tabID: tab)
        disk.write(screen: "b", tabID: other)
        disk.waitForWrites(timeout: 5)

        let mine = try leaveTemporary(tab), others = try leaveTemporary(other)
        disk.delete(tabID: tab)
        disk.waitForWrites(timeout: 5)
        #expect(!FileManager.default.fileExists(atPath: mine.path))
        #expect(FileManager.default.fileExists(atPath: others.path))

        disk.sweep(keeping: nil)
        disk.waitForWrites(timeout: 5)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["\(other.uuidString).txt"])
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

        let replay = try #require(try await disk.makeReplay(tabID: tab))
        let copy = replay.copy

        #expect(replay.marker == TerminalHistoryDisk.replayMarker(capturedAt: captured))
        #expect(copy.deletingLastPathComponent().standardizedFileURL == disk.replayDirectory.standardizedFileURL)
        #expect(contents(copy) == "\u{1B}[0mhello\u{1B}[0m\n" + TerminalHistoryDisk.replayFooter(marker: replay.marker))
        #expect(permissions(copy) == 0o600)
        #expect(permissions(disk.replayDirectory) == 0o700)
        #expect(FileManager.default.fileExists(atPath: disk.file(for: tab).path))
        #expect(try await disk.makeReplay(tabID: tab)?.copy != copy)
    }

    @Test func aCheckpointChangedOnDiskReplaysNoQuery() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "hello", tabID: tab)
        disk.waitForWrites(timeout: 5)
        try Data("a\u{1B}[c\u{1B}[6n\u{1B}]11;?\u{07}b\n".utf8).write(to: disk.file(for: tab))

        let replay = try #require(try await disk.makeReplay(tabID: tab))

        #expect(contents(replay.copy) == "ab\n" + TerminalHistoryDisk.replayFooter(marker: replay.marker))
    }

    @Test func eachRestoreShowsOneMarker() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "hello", tabID: tab)
        let first = try #require(try await disk.makeReplay(tabID: tab))

        disk.write(screen: "hello\n\(first.marker)   \n$ ", tabID: tab, droppingMarker: first.marker)
        let second = try #require(try await disk.makeReplay(tabID: tab))

        #expect(contents(second.copy)?.components(separatedBy: "Restored from ").count == 2)
        #expect(contents(second.copy)?.hasPrefix("\u{1B}[0mhello\n$") == true)
    }

    @Test func relaunchingDropsTheLoginLinesAtTheTopOnly() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        let quoted = "Last login: Tue Dec  1 08:00:00 on ttys009"
        var screen = "Last login: Tue Dec 22 09:37:18 on console\n$ cat log\n\(quoted)"
        for time in ["09:38:50", "09:39:18"] {
            disk.write(screen: screen, tabID: tab)
            let replay = try #require(try await disk.makeReplay(tabID: tab))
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
        let mine = try #require(try await disk.makeReplay(tabID: tab))
        let theirs = try #require(try await disk.makeReplay(tabID: other))

        disk.delete(tabID: tab)
        disk.waitForWrites(timeout: 5)

        #expect(!FileManager.default.fileExists(atPath: mine.copy.path))
        #expect(FileManager.default.fileExists(atPath: theirs.copy.path))
    }

    @Test func theMarkerIsDimAndClosesStyleAndLinks() {
        let footer = TerminalHistoryDisk.replayFooter(marker: "Restored from now")
        #expect(footer.hasPrefix("\u{1B}[0m\u{1B}]8;;\u{1B}\\\u{1B}[2mRestored from now"))
        #expect(footer.hasSuffix("\u{1B}[0m\n"))
    }

    @Test func noCheckpointMeansNoReplayCopy() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try await disk().makeReplay(tabID: tab) == nil)
    }

    @Test func aCopyThatFailsIsNotMistakenForNothingSaved() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "saved", tabID: tab)
        disk.waitForWrites(timeout: 5)
        try Data().write(to: disk.replayDirectory)

        await #expect(throws: (any Error).self) { try await disk.makeReplay(tabID: tab) }
        #expect(contents(disk.file(for: tab))?.contains("saved") == true)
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
        let copy = try #require(try await disk.makeReplay(tabID: kept)).copy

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

        let copy = try #require(try await disk.makeReplay(tabID: tab)).copy

        #expect(contents(copy)?.hasPrefix("\u{1B}[0mnew\u{1B}[0m\n") == true)
        #expect(try await disk.makeReplay(tabID: other) == nil)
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

    @Test func deleteAllRemovesEverything() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = disk()
        disk.write(screen: "x", tabID: tab)
        disk.waitForWrites(timeout: 5)
        _ = try await disk.makeReplay(tabID: tab)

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
        #expect(try await store.makeReplay(for: tab) == nil)
        store.isEnabled = { true }
        #expect(try await store.makeReplay(for: tab) != nil)
    }
}

/// A capture may replace the checkpoint only once the whole replay is on
/// screen, which its marker shows.
struct TerminalReplayTests {
    @Test func theMarkerOnScreenMeansPrinted() {
        let replay = TerminalReplay(copy: URL(filePath: "/nonexistent"), marker: "Restored from now")
        #expect(!replay.isPrinted(on: "old outp", sinceStart: .seconds(1)))
        #expect(!replay.isPrinted(on: "say Restored from now", sinceStart: .seconds(1)))
        #expect(replay.isPrinted(on: "old output\nRestored from now\n$ ", sinceStart: .seconds(1)))
    }

    @Test func aClearedMarkerCountsOnceTheShellTookTheCopy() throws {
        let copy = FileManager.default.temporaryDirectory.appending(path: "replay-\(UUID().uuidString)")
        try Data().write(to: copy)
        let replay = TerminalReplay(copy: copy, marker: "Restored from now")
        #expect(!replay.isPrinted(on: "$ ", sinceStart: .seconds(60)))
        replay.discard()
        #expect(replay.isPrinted(on: "$ ", sinceStart: .seconds(60)))
    }
}

/// The read covers the newest lines and little else, with no row count to go by.
struct TerminalScreenTailTests {
    private final class Screen {
        let rows: [String]
        private(set) var rowsRead = 0
        private(set) var longestRead = 0

        init(_ rows: [String]) { self.rows = rows }

        /// Reads as Ghostty does: rows past the end clamp to the last one, and
        /// blank rows at the end of the range are left out.
        func read(_ range: ClosedRange<Int>) -> String {
            let last = rows.count - 1
            var part = rows[min(range.lowerBound, last)...min(range.upperBound, last)]
            rowsRead += part.count
            longestRead = max(longestRead, part.count)
            while let row = part.last, row.isEmpty { part.removeLast() }
            return part.joined(separator: "\n")
        }

        func tail(lines: Int = 2000, maxBytes: Int = .max) -> TerminalScreenTail? {
            TerminalScreenTail.read(lines: lines, maxBytes: maxBytes, gridRows: 50, columns: 80, readRows: read)
        }
    }

    @Test(arguments: [2_200, 10_000, 65_536, 300_000]) func aLongScrollbackIsReadOnlyNearItsEnd(count: Int) throws {
        let screen = Screen((0..<count).map { "line \($0)" })
        let tail = try #require(screen.tail())
        #expect(!tail.isWholeScreen)
        #expect(tail.text.hasSuffix("line \(count - 1)"))
        #expect((2000...2200).contains(tail.lineCount))
        #expect(screen.rowsRead < 2500)
    }

    @Test(arguments: [1, 2, 60, 1000]) func aShortScreenIsReadWhole(count: Int) throws {
        let tail = try #require(Screen((0..<count).map { "line \($0)" }).tail())
        #expect(tail.isWholeScreen)
        #expect(tail.lineCount == count)
    }

    @Test func aBlankRunWhereAProbeLandsKeepsTheReadShort() throws {
        var rows = (0..<60_000).map { "line \($0)" }
        for row in 32_768...32_775 { rows[row] = "" }
        let screen = Screen(rows)
        #expect(try #require(screen.tail()).text.hasSuffix("line 59999"))
        #expect(screen.longestRead < 2200)
    }

    /// The rows a probe lands on may all be blank, or all belong to one line.
    @Test func blankRowsLoseNoOutput() throws {
        let rows = (0..<20_000).map { "line \($0)" } + Array(repeating: "", count: 30_000) + ["last"]
        let tail = try #require(Screen(rows).tail())
        #expect(tail.text.hasSuffix("\nlast"))
        #expect(tail.lineCount >= 2000)
    }

    @Test func aLineWrappedOverManyRowsStillFindsTheEnd() throws {
        let row = String(repeating: "x", count: 80)
        var longest = 0
        let tail = try #require(TerminalScreenTail.read(lines: 2000, maxBytes: 100_000, gridRows: 50, columns: 80) { range in
            let count = min(range.upperBound, 99_999) - min(range.lowerBound, 99_999) + 1
            longest = max(longest, count)
            return String(repeating: row, count: count)
        })
        #expect(!tail.isWholeScreen)
        #expect(longest < 2200)
    }

    @Test func noSurfaceReadsNothing() {
        #expect(TerminalScreenTail.read(lines: 1, maxBytes: 1, gridRows: 1, columns: 1) { _ in nil } == nil)
    }
}

/// A command boundary soon after a capture waits its turn instead of being lost.
@MainActor
struct CommandCaptureDelayTests {
    @Test func waitsOutTheRestOfTheInterval() {
        let now = ContinuousClock.now
        #expect(TerminalHistoryStore.commandCaptureDelay(lastTried: nil, now: now) == .zero)
        #expect(TerminalHistoryStore.commandCaptureDelay(lastTried: now - .milliseconds(300), now: now) == .milliseconds(700))
        #expect(TerminalHistoryStore.commandCaptureDelay(lastTried: now - .seconds(5), now: now) == .zero)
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

    /// An interactive shell that leads a session on its own pty.
    private final class PtyShell {
        let pid: pid_t
        private let main: Int32
        /// Held open, or reading the tty's mode before the shell opens it
        /// would hang it up.
        private let replica: Int32
        let tty: String

        init(_ command: [String]) throws {
            var main: Int32 = 0, replica: Int32 = 0
            var name = [CChar](repeating: 0, count: 128)
            var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
            try #require(openpty(&main, &replica, &name, nil, &size) == 0)
            tty = String(cString: name)
            self.main = main
            self.replica = replica

            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
            defer { posix_spawnattr_destroy(&attributes) }
            // A tty controls the session only when its leader opens it.
            let openingTTY = ["/bin/sh", "-c", "exec \"$@\" <>\(tty) >&0 2>&0", "sh"] + command
            var arguments = openingTTY.map { strdup($0) } + [nil]
            defer { arguments.forEach { free($0) } }
            var environment = [strdup("TERM=xterm"), strdup("PATH=/usr/bin:/bin"), nil]
            defer { environment.forEach { free($0) } }
            var pid: pid_t = 0
            try #require(posix_spawn(&pid, openingTTY[0], nil, &attributes, &arguments, &environment) == 0)
            self.pid = pid
            // Nothing else reads the output, and a full pty would block the shell.
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while read(main, &buffer, buffer.count) > 0 {}
            }
        }

        /// Waits for the prompt, since a shell scrambles what arrives earlier.
        func run(_ line: String) async throws {
            #expect(try await wait(for: { TerminalForeground.isRaw(tty: self.tty) }))
            _ = Array((line + "\n").utf8).withUnsafeBytes { write(main, $0.baseAddress, $0.count) }
        }

        func wait(for condition: () -> Bool) async throws -> Bool {
            for _ in 0..<600 {
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        /// Whether the shell's own process group has a program called `name`.
        func isRunning(_ name: String) -> Bool {
            var pids = [pid_t](repeating: 0, count: 64)
            let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pid), &pids, Int32(pids.count * 4))
            return pids.prefix(Int(bytes) / 4).contains { TerminalForeground.executableName(of: $0) == name }
        }

        deinit {
            kill(-pid, SIGKILL)
            close(replica)
            close(main)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
    }

    private static let shells = [["/bin/zsh", "-f", "-i"], ["/bin/bash", "--noprofile", "--norc", "-i"]]

    /// The shell itself still leads the foreground group in all of these.
    @Test(arguments: shells) func aProgramInACommandSubstitutionIsInFront(shell: [String]) async throws {
        let shell = try PtyShell(shell)
        try await shell.run("x=$(vim -u NONE -N)")
        #expect(try await shell.wait(for: { TerminalForeground.isRaw(tty: shell.tty) && shell.isRunning("vim") }))
        let program = try #require(TerminalForeground.program(inFront: shell.pid))
        #expect(TerminalForeground.executableName(of: program) == "vim")
        #expect(getpgid(program) == shell.pid)
    }

    @Test(arguments: shells) func aPickerFedByAPipeIsInFront(shell: [String]) async throws {
        let shell = try PtyShell(shell)
        try await shell.run("x=$(echo a | sh -c 'exec 3</dev/tty; exec sleep 600')")
        #expect(try await shell.wait(for: { shell.isRunning("sleep") }))
        #expect(TerminalForeground.program(inFront: shell.pid) != nil)
    }

    @Test(arguments: shells) func aHelperThatDoesNotReadTheTerminalIsNotInFront(shell: [String]) async throws {
        let shell = try PtyShell(shell)
        try await shell.run("x=$(sleep 600 </dev/null)")
        #expect(try await shell.wait(for: { shell.isRunning("sleep") }))
        #expect(TerminalForeground.program(inFront: shell.pid) == nil)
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
