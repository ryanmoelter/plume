import AppKit
import Foundation
import Testing

@testable import Plume

/// A markdown document reads its file off the main thread, turns dirty on
/// the first edit and clean on save, reloads in place when the file changes
/// under a clean buffer, raises the banner when it changes under edits, and
/// ignores the watcher event its own save causes.
@MainActor
@Suite(.hangGuard)
struct MarkdownDocumentTests {
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "MarkdownDocumentTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func file(_ text: String, named name: String = "notes.md") throws -> URL {
        let url = directory.appending(path: name)
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func open(_ url: URL) async -> (MarkdownDocument, NSWindow) {
        let document = MarkdownDocument(tabID: UUID(), path: url.path, debounce: .milliseconds(50))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        document.editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView = document.editor
        document.load()
        await document.loaded()
        return (document, window)
    }

    private func type(_ text: String, at location: Int, in document: MarkdownDocument) {
        let textView = document.editor.textView
        textView.setSelectedRange(NSRange(location: location, length: 0))
        textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    /// Holds the write of `generation` until the returned release runs, and
    /// returns once that write is waiting.
    private func holdWrite(_ generation: Int, of document: MarkdownDocument, until start: () -> Void) async -> @Sendable () -> Void {
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        document.writeGate.willWrite = { written in
            guard written == generation else { return }
            signal.yield()
            release.wait()
        }
        start()
        var waiting = entered.makeAsyncIterator()
        _ = await waiting.next()
        return { release.signal() }
    }

    private func close(_ document: MarkdownDocument, _ window: NSWindow) {
        document.close()
        window.contentView = nil
        window.close()
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func loadsTheFile() async throws {
        let (document, window) = await open(try file("hello world\n"))
        defer { close(document, window) }
        #expect(document.loadState == .loaded)
        #expect(document.text == "hello world\n")
        #expect(!document.isDirty)
        #expect(document.diskState == .inSync)
    }

    @Test func anEditMakesItDirtyAndSavingWritesAndCleansIt() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }

        type("big ", at: 6, in: document)
        #expect(document.isDirty)

        try await document.save()
        #expect(!document.isDirty)
        #expect(try String(contentsOf: url, encoding: .utf8) == "hello big world\n")
    }

    @Test func anOutsideWriteReloadsACleanBufferAndKeepsTheCaret() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        document.editor.textView.setSelectedRange(NSRange(location: 3, length: 0))

        let checks = document.diskCheckCount
        try Data("hello there, world\n".utf8).write(to: url, options: .atomic)
        await document.diskCheck(after: checks)

        #expect(document.text == "hello there, world\n")
        #expect(document.editor.textView.selectedRange() == NSRange(location: 3, length: 0))
        #expect(!document.isDirty)
        #expect(document.diskState == .inSync)
        #expect(document.reloadCount == 1)
    }

    @Test func anOutsideWriteUnderEditsRaisesTheBannerAndKeepsTheBuffer() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        type("big ", at: 6, in: document)

        let checks = document.diskCheckCount
        try Data("someone else\n".utf8).write(to: url, options: .atomic)
        await document.diskCheck(after: checks)

        #expect(document.diskState == .changedOnDisk)
        #expect(document.text == "hello big world\n")
        #expect(document.isDirty)
        #expect(document.reloadCount == 0)

        document.keepMine()
        #expect(document.diskState == .inSync)
        #expect(document.isDirty)
    }

    @Test func reloadingDiscardsTheEdits() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        type("big ", at: 6, in: document)
        try Data("someone else\n".utf8).write(to: url, options: .atomic)

        await document.reload()

        #expect(document.text == "someone else\n")
        #expect(!document.isDirty)
        #expect(document.diskState == .inSync)
    }

    @Test func itsOwnSaveChangesNothing() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        type("big ", at: 6, in: document)

        let checks = document.diskCheckCount
        try await document.save()
        await document.diskCheck(after: checks)

        #expect(document.diskState == .inSync)
        #expect(document.reloadCount == 0)
        #expect(document.text == "hello big world\n")
    }

    @Test func aFileReturningToTheKnownTextClearsTheBanner() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        type("big ", at: 6, in: document)

        var checks = document.diskCheckCount
        try Data("someone else\n".utf8).write(to: url, options: .atomic)
        await document.diskCheck(after: checks)
        #expect(document.diskState == .changedOnDisk)
        #expect(document.saveReplacesOutsideChange)

        checks = document.diskCheckCount
        try Data("hello world\n".utf8).write(to: url, options: .atomic)
        await document.diskCheck(after: checks)
        #expect(document.diskState == .inSync)
        #expect(!document.saveReplacesOutsideChange)
        #expect(document.isDirty)
    }

    @Test func keepMineLetsASaveReplaceTheOutsideChangeWithoutAsking() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        type("big ", at: 6, in: document)

        let checks = document.diskCheckCount
        try Data("someone else\n".utf8).write(to: url, options: .atomic)
        await document.diskCheck(after: checks)
        #expect(document.saveReplacesOutsideChange)

        document.keepMine()
        #expect(!document.saveReplacesOutsideChange)
    }

    @Test func savingNowDuringAnAsyncSaveLeavesTheNewerTextOnDisk() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }

        type("big ", at: 6, in: document)
        var older: Task<Void, Error>?
        let release = await holdWrite(1, of: document) { older = Task { try await document.save() } }
        type("very ", at: 6, in: document)
        try document.saveNow()
        release()
        try await older?.value

        #expect(try String(contentsOf: url, encoding: .utf8) == "hello very big world\n")
        #expect(!document.isDirty)
        #expect(document.diskState == .inSync)
    }

    @Test func deletingTheFileIsReportedAndSavingRecreatesIt() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }

        let checks = document.diskCheckCount
        try FileManager.default.removeItem(at: url)
        await document.diskCheck(after: checks)
        #expect(document.diskState == .deletedOnDisk)
        #expect(document.text == "hello world\n")

        try await document.save()
        #expect(document.diskState == .inSync)
        #expect(try String(contentsOf: url, encoding: .utf8) == "hello world\n")
    }

    @Test func aFileThatIsNotUTF8FailsToLoad() async throws {
        let url = directory.appending(path: "binary.md")
        try Data([0xFF, 0xFE, 0x00, 0xC3, 0x28]).write(to: url)
        let (document, window) = await open(url)
        defer { close(document, window) }
        guard case .failed = document.loadState else {
            Issue.record("expected a failed load, got \(document.loadState)")
            return
        }
    }

    @Test func aMissingFileOpensEmptyAsDeleted() async throws {
        let (document, window) = await open(directory.appending(path: "absent.md"))
        defer { close(document, window) }
        #expect(document.loadState == .loaded)
        #expect(document.text.isEmpty)
        #expect(document.diskState == .deletedOnDisk)
    }

    @Test func savingWritesThroughASymlink() async throws {
        let target = try file("hello world\n", named: "target.md")
        let link = directory.appending(path: "link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let (document, window) = await open(link)
        defer { close(document, window) }
        type("big ", at: 6, in: document)

        try await document.save()

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8) == "hello big world\n")
    }

    @Test func aReloadThatCantReadTheFileKeepsTheEditsSavable() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        type("big ", at: 6, in: document)
        try Data([0xFF, 0xFE, 0x00, 0xC3, 0x28]).write(to: url)

        await document.reload()

        #expect(document.loadState == .loaded)
        #expect(document.diskState == .unreadableOnDisk)
        #expect(document.diskError != nil)
        #expect(document.text == "hello big world\n")
        #expect(document.needsSave)
        #expect(document.saveReplacesOutsideChange)

        try await document.save()
        #expect(!document.needsSave)
        #expect(document.diskState == .inSync)
        #expect(try String(contentsOf: url, encoding: .utf8) == "hello big world\n")
    }

    @Test(arguments: [false, true])
    func aFileTheWatcherCantReadAsksBeforeASave(edited: Bool) async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        if edited { type("big ", at: 6, in: document) }

        let checks = document.diskCheckCount
        try Data([0xFF, 0xFE, 0x00, 0xC3, 0x28]).write(to: url, options: .atomic)
        await document.diskCheck(after: checks)

        #expect(document.diskState == .unreadableOnDisk)
        #expect(document.diskError != nil)
        #expect(document.saveReplacesOutsideChange)
        #expect(document.text == (edited ? "hello big world\n" : "hello world\n"))

        document.keepMine()
        #expect(!document.saveReplacesOutsideChange)
    }

    @Test func tryingAgainUnderEditsOffersTheChoiceRatherThanReloading() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        document.close()
        type("big ", at: 6, in: document)
        try Data([0xFF, 0xFE, 0x00, 0xC3, 0x28]).write(to: url)
        await document.reload()
        #expect(document.diskState == .unreadableOnDisk)
        type("very ", at: 6, in: document)

        try Data("someone else\n".utf8).write(to: url)
        await document.checkDisk()
        #expect(document.diskState == .changedOnDisk)
        #expect(document.text == "hello very big world\n")
        #expect(document.isDirty)
        #expect(document.reloadCount == 0)

        try Data("hello world\n".utf8).write(to: url)
        await document.checkDisk()
        #expect(document.diskState == .inSync)
        #expect(document.text == "hello very big world\n")
    }

    @Test func tryingAgainOnACleanBufferReloadsInPlace() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        let checks = document.diskCheckCount
        try Data([0xFF, 0xFE, 0x00, 0xC3, 0x28]).write(to: url, options: .atomic)
        await document.diskCheck(after: checks)
        #expect(document.diskState == .unreadableOnDisk)

        document.close()
        try Data("someone else\n".utf8).write(to: url)
        await document.checkDisk()

        #expect(document.diskState == .inSync)
        #expect(document.text == "someone else\n")
        #expect(!document.isDirty)
    }

    @Test func onlyALoadedDocumentThatNeedsSavingCanSave() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        #expect(!document.canSave)

        type("big ", at: 6, in: document)
        #expect(document.canSave)

        let binary = directory.appending(path: "binary.md")
        try Data([0xFF, 0xFE]).write(to: binary)
        let (failed, failedWindow) = await open(binary)
        defer { close(failed, failedWindow) }
        #expect(!failed.canSave)
    }

    @Test func aCleanBufferWhoseFileWasDeletedNeedsSaving() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        #expect(!document.needsSave)

        let checks = document.diskCheckCount
        try FileManager.default.removeItem(at: url)
        await document.diskCheck(after: checks)

        #expect(!document.isDirty)
        #expect(document.needsSave)
    }

    @Test func aFileMissingWhenOpenedNeedsSavingOnlyOnceEdited() async throws {
        let (document, window) = await open(directory.appending(path: "absent.md"))
        defer { close(document, window) }
        #expect(!document.needsSave)

        type("new", at: 0, in: document)
        #expect(document.needsSave)
    }

    @Test func overlappingSavesRaiseNoBanner() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }
        let checks = document.diskCheckCount

        type("big ", at: 6, in: document)
        var first: Task<Void, Error>?
        let release = await holdWrite(1, of: document) { first = Task { try await document.save() } }
        type("very ", at: 6, in: document)
        let second = Task { try await document.save() }
        while document.requestedGeneration < 2 { await Task.yield() }
        release()
        try await first?.value
        try await second.value
        await document.diskCheck(after: checks)
        try await Task.sleep(for: .milliseconds(300))

        #expect(document.diskState == .inSync)
        #expect(document.reloadCount == 0)
        #expect(!document.isDirty)
        #expect(document.text == "hello very big world\n")
        #expect(try String(contentsOf: url, encoding: .utf8) == "hello very big world\n")
    }

    @Test func reloadingDuringASaveEndsMatchingTheDisk() async throws {
        let url = try file("hello world\n")
        let (document, window) = await open(url)
        defer { close(document, window) }

        type("big ", at: 6, in: document)
        let checks = document.diskCheckCount
        try Data("outside\n".utf8).write(to: url, options: .atomic)
        await document.diskCheck(after: checks)
        #expect(document.diskState == .changedOnDisk)

        var save: Task<Void, Error>?
        let release = await holdWrite(1, of: document) { save = Task { try await document.save() } }
        let reload = Task.immediate { await document.reload() }
        // A reload that didn't wait for the save would have read the file by now.
        await document.checkDisk()
        release()
        try await save?.value
        await reload.value

        let disk = try String(contentsOf: url, encoding: .utf8)
        #expect(disk == "hello big world\n")
        #expect(document.text == disk)
        #expect(!document.isDirty)
        #expect(document.diskState == .inSync)
    }

    @Test func savingKeepsTheFilesPermissions() async throws {
        let url = try file("hello world\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let (document, window) = await open(url)
        defer { close(document, window) }

        type("big ", at: 6, in: document)
        try await document.save()
        type("very ", at: 6, in: document)
        try document.saveNow()

        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        #expect(try String(contentsOf: url, encoding: .utf8) == "hello very big world\n")
    }

    @Test func theEditorStaysOnTextKit2() throws {
        let editor = MarkdownEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        editor.setText("- a\n`b`\n```\nc\n```")
        let textView = editor.textView
        // `display()` draws nothing outside a window; caching the display
        // runs the real drawing path, decorations included.
        let bitmap = try #require(textView.bitmapImageRepForCachingDisplay(in: textView.visibleRect))
        textView.cacheDisplay(in: textView.visibleRect, to: bitmap)
        #expect(textView.textLayoutManager != nil)
        #expect(!textView.laysOutWholeText)
    }

    @Test(arguments: [
        (width: 1000.0, inset: 140.0),
        (width: 768.0, inset: 24.0),
        (width: 400.0, inset: 24.0),
    ])
    func theColumnIsCenteredAndCapped(width: CGFloat, inset: CGFloat) {
        #expect(MarkdownEditorTextView.inset(forWidth: width) == NSSize(width: inset, height: 20))
    }

    @Test func aKeptSelectionIsClampedToTheNewText() {
        #expect(MarkdownEditorView.clamp(NSRange(location: 8, length: 4), to: 10) == NSRange(location: 8, length: 2))
        #expect(MarkdownEditorView.clamp(NSRange(location: 12, length: 0), to: 10) == NSRange(location: 10, length: 0))
    }
}
