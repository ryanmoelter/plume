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

    func isDirty(tabID: UUID) -> Bool {
        documents[tabID]?.isDirty ?? false
    }

    var dirtyDocuments: [MarkdownDocument] {
        documents.values.filter(\.isDirty).sorted { $0.path < $1.path }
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
    }

    let tabID: UUID
    let path: String
    private(set) var loadState: LoadState = .loading
    private(set) var isDirty = false
    private(set) var diskState: DiskState = .inSync

    /// Created once and handed back on every remount.
    @ObservationIgnored let editor: MarkdownEditorView

    /// What the file held when last read or written, so a watcher event for
    /// our own save changes nothing.
    @ObservationIgnored private var lastDiskText: String?
    @ObservationIgnored private var savingText: String?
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
            diskState = .inSync
            editor.setText(text)
            loadState = .loaded
        case .missing:
            // Saving recreates it.
            lastDiskText = nil
            diskState = .deletedOnDisk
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
        savingText = text
        defer { savingText = nil }
        do {
            try await Self.write(text, to: writeURL)
        } catch {
            throw SaveError(message: "Couldn't save \(fileName): \(error.localizedDescription)")
        }
        didWrite(text, edits: edits)
    }

    /// Writes on the main thread, for quitting, which can't wait on a task.
    func saveNow() throws {
        guard loadState == .loaded else { throw SaveError(message: "\(fileName) isn't open.") }
        let text = text
        do {
            try Data(text.utf8).write(to: writeURL, options: .atomic)
        } catch {
            throw SaveError(message: "Couldn't save \(fileName): \(error.localizedDescription)")
        }
        didWrite(text, edits: editCount)
    }

    private func didWrite(_ text: String, edits: Int) {
        lastDiskText = text
        changedDiskText = nil
        diskState = .inSync
        if editCount == edits, isDirty { isDirty = false }
        if watcher == nil { startWatching() }
    }

    // MARK: Disk changes

    func reloadFromDisk() {
        Task { await reload() }
    }

    /// Discards edits for what the file holds now.
    func reload() async {
        switch await Self.read(url) {
        case .text(let text):
            lastDiskText = text
            changedDiskText = nil
            replaceInPlace(with: text)
            isDirty = false
            diskState = .inSync
        case .missing:
            diskState = .deletedOnDisk
        case .failed(let message):
            loadState = .failed(message)
        }
    }

    /// Keeps the edits; the next save overwrites the file.
    func keepMine() {
        if let changedDiskText { lastDiskText = changedDiskText }
        changedDiskText = nil
        diskState = .inSync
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
            let known = [lastDiskText, savingText].compactMap { $0 }
            let change = await Self.diskChange(at: url, known: known)
            guard !Task.isCancelled else { return }
            handle(change)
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
            if diskState == .deletedOnDisk { diskState = .inSync }
        case .changed(let text):
            if isDirty {
                changedDiskText = text
                if diskState != .changedOnDisk { diskState = .changedOnDisk }
            } else {
                lastDiskText = text
                replaceInPlace(with: text)
                diskState = .inSync
            }
        case .missing:
            if diskState != .deletedOnDisk { diskState = .deletedOnDisk }
        case .unreadable:
            break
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
        case unreadable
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

    @concurrent
    nonisolated static func diskChange(at url: URL, known: [String]) async -> DiskChange {
        switch await read(url) {
        case .text(let text): known.contains(text) ? .known : .changed(text)
        case .missing: .missing
        case .failed: .unreadable
        }
    }

    @concurrent
    nonisolated static func write(_ text: String, to url: URL) async throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }
}
