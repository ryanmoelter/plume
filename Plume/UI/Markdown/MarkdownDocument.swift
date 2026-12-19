import AppKit
import Foundation
import Observation

/// One markdown document per tab ID, kept while the tab lives so a task
/// switch keeps the text, undo, selection and scroll position.
/// `TaskStore.forgetTab` drops it.
@MainActor
@Observable
final class MarkdownDocumentStore {
    static let shared = MarkdownDocumentStore()

    private var documents: [UUID: MarkdownDocument] = [:]

    @ObservationIgnored var watchDebounce: Duration = .milliseconds(250)

    /// The tab's document, opening `path` when it has none yet or edits
    /// another file.
    func document(for tabID: UUID, path: String) -> MarkdownDocument {
        if let existing = documents[tabID], existing.path == path { return existing }
        documents[tabID]?.close()
        let document = MarkdownDocument(tabID: tabID, path: path, debounce: watchDebounce)
        documents[tabID] = document
        document.load()
        return document
    }

    func existingDocument(for tabID: UUID) -> MarkdownDocument? {
        documents[tabID]
    }

    func needsSave(tabID: UUID) -> Bool {
        documents[tabID]?.needsSave ?? false
    }

    var unsavedDocuments: [MarkdownDocument] {
        documents.values.filter(\.needsSave).sorted { $0.path < $1.path }
    }

    func forget(tabID: UUID) {
        documents.removeValue(forKey: tabID)?.close()
    }
}

/// A markdown file a tab edits. The text lives in the editor's text storage,
/// never in observable state, so a keystroke costs no SwiftUI update.
@MainActor
@Observable
final class MarkdownDocument {
    enum LoadState: Equatable {
        case loading
        case loaded
        case failed(String)

        var word: String {
            switch self {
            case .loading: "loading"
            case .loaded: "loaded"
            case .failed: "failed"
            }
        }
    }

    enum DiskState: String {
        case inSync
        case changedOnDisk
        case deletedOnDisk
        /// The file exists but couldn't be read; `diskError` says why.
        case unreadableOnDisk
    }

    let tabID: UUID
    let path: String
    private(set) var loadState: LoadState = .loading
    private(set) var isDirty = false
    private(set) var diskState: DiskState = .inSync
    private(set) var diskError: String?

    /// Created once and handed back on every remount.
    @ObservationIgnored let editor: MarkdownEditorView
    /// The mounted editor slot holding `editor`. A tab shown in two windows
    /// has two slots, and the editor can be in only one of them.
    var editorOwner: UUID?

    /// What the file held when last read or written, so a watcher event for
    /// our own save changes nothing.
    @ObservationIgnored private var lastDiskText: String?
    /// Every save still writing, oldest first: a watcher event can land
    /// while any of them is in flight.
    @ObservationIgnored private var savingTexts: [String] = []
    /// Counts finished writes, so a disk check can tell a save finished
    /// while it read.
    @ObservationIgnored private var writeCount = 0
    /// Numbers every save in the order it was asked for.
    @ObservationIgnored private(set) var requestedGeneration = 0
    /// The newest save `didWrite` has recorded, so an older one finishing
    /// later can't roll back what is recorded.
    @ObservationIgnored private var recordedGeneration = 0
    @ObservationIgnored let writeGate = MarkdownWriteGate()
    /// The latest save's write. Each write waits for the one before, so an
    /// older text never lands after a newer one.
    @ObservationIgnored private var lastWrite: Task<Void, Never>?
    /// The disk text a `changedOnDisk` banner is about.
    @ObservationIgnored private var changedDiskText: String?
    /// Counts edits without copying the text, so a save can tell whether
    /// typing continued while it wrote.
    @ObservationIgnored private var editCount = 0
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var pendingCheck: Task<Void, Never>?
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var diskCheckWaiters: [(after: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// Watcher events handled so far. Read by tests.
    @ObservationIgnored private(set) var diskCheckCount = 0
    /// Reloads in place after an outside change. Read by tests.
    @ObservationIgnored private(set) var reloadCount = 0

    init(tabID: UUID, path: String, debounce: Duration = .milliseconds(250)) {
        self.tabID = tabID
        self.path = path
        self.debounce = debounce
        editor = MarkdownEditorView()
        editor.fontSize = CGFloat(AppSettings.shared.chatFontSize)
        editor.coordinator.accentTint = AppSettings.shared.accentTint
        editor.coordinator.onEdit = { [weak self] in self?.markEdited() }
    }

    var url: URL { URL(fileURLWithPath: path) }
    var fileName: String { (path as NSString).lastPathComponent }
    var text: String { editor.textView.string }

    /// Whether closing would lose anything: unsaved edits, or a file deleted
    /// on disk whose only copy is the buffer. A file that was missing when
    /// opened and is still empty loses nothing.
    var needsSave: Bool {
        isDirty || (diskState == .deletedOnDisk && (editor.textView.textStorage?.length ?? 0) > 0)
    }

    /// What ⌘S and the chip's Save act on.
    var canSave: Bool {
        loadState == .loaded && needsSave
    }

    /// Whether saving now would replace a change made outside Plume, or a
    /// file whose content can't be read. A user's save asks first; Keep
    /// Mine clears it.
    var saveReplacesOutsideChange: Bool {
        diskState == .changedOnDisk || diskState == .unreadableOnDisk
    }

    /// Atomic writes replace the file, so a symlink is written through to
    /// its target rather than replaced.
    private var writeURL: URL { url.resolvingSymlinksInPath() }

    func load() {
        loadState = .loading
        let url = url
        Task {
            let read = await Self.read(url)
            apply(loadedFrom: read)
            startWatching()
        }
    }

    private func apply(loadedFrom read: FileRead) {
        switch read {
        case .text(let text):
            lastDiskText = text
            setDiskState(.inSync)
            editor.setText(text)
            loadState = .loaded
        case .missing:
            // Saving recreates it.
            lastDiskText = nil
            setDiskState(.deletedOnDisk)
            editor.setText("")
            loadState = .loaded
        case .failed(let message):
            loadState = .failed(message)
        }
        let waiters = loadWaiters
        loadWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once the first read has been applied.
    func loaded() async {
        guard loadState == .loading else { return }
        await withCheckedContinuation { loadWaiters.append($0) }
    }

    /// Returns once a watcher event after the `count`th has been handled.
    /// For tests.
    func diskCheck(after count: Int) async {
        guard diskCheckCount <= count else { return }
        await withCheckedContinuation { diskCheckWaiters.append((count, $0)) }
    }

    private func markEdited() {
        editCount += 1
        if !isDirty { isDirty = true }
    }

    // MARK: Saving

    struct SaveError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func save() async throws {
        guard loadState == .loaded else { throw SaveError(message: "\(fileName) isn't open.") }
        let text = text
        let edits = editCount
        requestedGeneration += 1
        let generation = requestedGeneration
        savingTexts.append(text)
        defer { savingTexts.remove(at: savingTexts.firstIndex(of: text)!) }
        let previous = lastWrite
        let write = Task { [writeURL, writeGate] in
            await previous?.value
            return try await Self.write(text, to: writeURL, generation: generation, through: writeGate)
        }
        lastWrite = Task { _ = try? await write.value }
        let wrote: Bool
        do {
            wrote = try await write.value
        } catch {
            throw SaveError(message: "Couldn't save \(fileName): \(error.localizedDescription)")
        }
        if wrote { didWrite(text, edits: edits, generation: generation) }
    }

    /// Writes on the main thread, for quitting, which can't wait on a task.
    /// A save still in flight finishes first or skips itself, so its older
    /// text never lands after this.
    func saveNow() throws {
        guard loadState == .loaded else { throw SaveError(message: "\(fileName) isn't open.") }
        let text = text
        requestedGeneration += 1
        let generation = requestedGeneration
        do {
            _ = try writeGate.write(text, to: writeURL, generation: generation)
        } catch {
            throw SaveError(message: "Couldn't save \(fileName): \(error.localizedDescription)")
        }
        didWrite(text, edits: editCount, generation: generation)
    }

    private func didWrite(_ text: String, edits: Int, generation: Int) {
        writeCount += 1
        guard generation > recordedGeneration else { return }
        recordedGeneration = generation
        lastDiskText = text
        changedDiskText = nil
        setDiskState(.inSync)
        if editCount == edits, isDirty { isDirty = false }
        if watcher == nil { startWatching() }
    }

    // MARK: Disk changes

    func reloadFromDisk() {
        Task { await reload() }
    }

    /// Discards edits for what the file holds now.
    func reload() async {
        // A save that lands after the read would leave the editor showing
        // text the disk no longer holds, so read only once none is in flight.
        var read: FileRead
        repeat {
            let pending = lastWrite
            await pending?.value
            let writes = writeCount
            read = await Self.read(url)
            if writeCount == writes, lastWrite == pending { break }
        } while true
        switch read {
        case .text(let text):
            lastDiskText = text
            changedDiskText = nil
            replaceInPlace(with: text)
            isDirty = false
            setDiskState(.inSync)
        case .missing:
            setDiskState(.deletedOnDisk)
        case .failed(let message):
            // The buffer stays editable, so its edits can still be saved.
            setDiskState(.unreadableOnDisk, error: message)
        }
    }

    /// Try Again on the unreadable banner. Edits are never discarded here: a
    /// dirty buffer whose file now reads differently gets the changed-on-disk
    /// banner instead, and only a clean buffer reloads in place.
    func checkDiskAgain() {
        Task { await checkDisk() }
    }

    func checkDisk() async {
        let writes = writeCount
        let read = await Self.read(url)
        guard writeCount == writes else { return }
        handle(Self.diskChange(read, known: knownDiskTexts))
    }

    private var knownDiskTexts: [String] {
        [lastDiskText].compactMap { $0 } + savingTexts
    }

    /// Keeps the edits; the next save overwrites the file.
    func keepMine() {
        if let changedDiskText { lastDiskText = changedDiskText }
        changedDiskText = nil
        setDiskState(.inSync)
    }

    private func setDiskState(_ state: DiskState, error: String? = nil) {
        if diskState != state { diskState = state }
        if diskError != error { diskError = error }
    }

    private func startWatching() {
        guard watcher == nil else { return }
        let watcher = FileWatcher(url: url, createsFile: false) { [weak self] in
            self?.scheduleDiskCheck()
        }
        watcher.start()
        self.watcher = watcher
    }

    private func scheduleDiskCheck() {
        pendingCheck?.cancel()
        pendingCheck = Task { [debounce, url] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            let writes = writeCount
            let read = await Self.read(url)
            guard !Task.isCancelled else { return }
            // A save that finished during the read may have replaced what
            // was read, and its own watcher event checks again.
            if writeCount == writes {
                handle(Self.diskChange(read, known: knownDiskTexts))
            }
            diskCheckCount += 1
            let ready = diskCheckWaiters.filter { $0.after < diskCheckCount }
            diskCheckWaiters.removeAll { $0.after < diskCheckCount }
            for waiter in ready { waiter.continuation.resume() }
        }
    }

    private func handle(_ change: DiskChange) {
        guard loadState == .loaded else {
            if case .changed = change { load() }
            return
        }
        switch change {
        case .known:
            changedDiskText = nil
            setDiskState(.inSync)
        case .changed(let text):
            if isDirty {
                changedDiskText = text
                setDiskState(.changedOnDisk)
            } else {
                lastDiskText = text
                replaceInPlace(with: text)
                setDiskState(.inSync)
            }
        case .missing:
            setDiskState(.deletedOnDisk)
        case .unreadable(let message):
            setDiskState(.unreadableOnDisk, error: message)
        }
    }

    private func replaceInPlace(with text: String) {
        reloadCount += 1
        editor.replaceTextKeepingPosition(text)
    }

    func close() {
        pendingCheck?.cancel()
        watcher?.stop()
        watcher = nil
    }

    // MARK: Off the main thread

    nonisolated enum FileRead: Sendable, Equatable {
        case text(String)
        case missing
        case failed(String)
    }

    nonisolated enum DiskChange: Sendable, Equatable {
        /// Matches what was last read or written.
        case known
        case changed(String)
        case missing
        case unreadable(String)
    }

    @concurrent
    nonisolated static func read(_ url: URL) async -> FileRead {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .failed(error.localizedDescription)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return .failed("The file isn't UTF-8 text.")
        }
        return .text(text)
    }

    nonisolated static func diskChange(_ read: FileRead, known: [String]) -> DiskChange {
        switch read {
        case .text(let text): known.contains(text) ? .known : .changed(text)
        case .missing: .missing
        case .failed(let message): .unreadable(message)
        }
    }

    @concurrent
    nonisolated static func write(
        _ text: String, to url: URL, generation: Int, through gate: MarkdownWriteGate
    ) async throws -> Bool {
        try gate.write(text, to: url, generation: generation)
    }

    /// Replaces an existing file through `replaceItemAt`, which keeps its
    /// permissions; a plain atomic write would reset them.
    nonisolated static func writeFile(_ text: String, to url: URL) throws {
        let data = Data(text.utf8)
        let files = FileManager.default
        guard files.fileExists(atPath: url.path),
              let scratch = try? files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        else { return try data.write(to: url, options: .atomic) }
        defer { try? files.removeItem(at: scratch) }
        let replacement = scratch.appending(path: url.lastPathComponent)
        try data.write(to: replacement)
        _ = try files.replaceItemAt(url, withItemAt: replacement)
    }
}

/// One document's writes, one at a time on any thread. A write older than
/// one already on disk is dropped, so a quit's main-thread save can't be
/// overtaken by an async save that started before it.
nonisolated final class MarkdownWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var writtenGeneration = 0
    /// Called with each write's generation before it takes the lock, so a
    /// test can hold one write while a newer one is asked for. Set it before
    /// any write starts.
    var willWrite: (@Sendable (Int) -> Void)?

    /// False when a newer generation is already on disk, so nothing was written.
    func write(_ text: String, to url: URL, generation: Int) throws -> Bool {
        willWrite?(generation)
        lock.lock()
        defer { lock.unlock() }
        guard generation > writtenGeneration else { return false }
        try MarkdownDocument.writeFile(text, to: url)
        writtenGeneration = generation
        return true
    }
}
