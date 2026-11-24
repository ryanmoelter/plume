import Foundation
import Observation
import os

/// The unsent composer text and attached images of every tab, and whether
/// that text is a shell command rather than a message.
///
/// A chat tab's view is unmounted whenever it stops being the selected tab,
/// so a draft held as view state disappears the moment the user looks at
/// anything else. Keeping it here, keyed by tab, is what lets a half-written
/// message survive a tab or task switch.
///
/// Text and command mode also survive a relaunch, in a JSON file read off the
/// main thread at init and rewritten off it after a short delay. Images stay in
/// memory, since one can run to megabytes. A store made with no file keeps
/// everything in memory.
@MainActor
@Observable
final class DraftStore {
    /// The test host has no bundle ID, so `AppPaths` falls back to the
    /// installed app's directory; tests keep their drafts in memory instead.
    static let shared = DraftStore(file: NSClassFromString("XCTestCase") == nil ? defaultFile : nil)

    static var defaultFile: URL {
        AppPaths.applicationSupport.appending(path: "drafts.json")
    }

    private var drafts: [UUID: String] = [:]
    private var attachments: [UUID: [ChatImage]] = [:]
    /// Tabs with non-blank text or an image. Changes only when a tab gains or
    /// loses its draft, so a status view reading it is not redrawn per keystroke.
    private var draftedTabs: Set<UUID> = []
    /// Tabs whose composer is in command mode. Kept beside the draft because
    /// it is part of the same unsent state: the `!` that starts the mode is
    /// taken out of the text, so nothing in the draft records it.
    private var commandModeTabs: Set<UUID> = []

    @ObservationIgnored private let file: URL?
    @ObservationIgnored private let writeDelay: Duration
    /// Serial, so writes land on disk in order and `flush()` can wait for them.
    @ObservationIgnored private let disk = DispatchQueue(label: "DraftStore", qos: .utility)
    @ObservationIgnored private var pendingWrite: Task<Void, Never>?
    /// Tabs read from the file and not yet checked against the store's tabs.
    @ObservationIgnored private var restoredTabIDs: Set<UUID> = []

    /// Until the file is read, a write would replace it with a snapshot that
    /// lacks what it holds, so writes wait for the load.
    @ObservationIgnored private var isLoaded: Bool
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var writeAfterLoad = false
    /// Tabs changed before the load landed. Their live state wins over the file.
    @ObservationIgnored private var editedBeforeLoad: Set<UUID> = []
    @ObservationIgnored private var pruneAfterLoad: Set<UUID>?
    /// Set when the file could be neither read nor moved aside, so no write
    /// replaces what the user may still recover from it.
    @ObservationIgnored private var isFileKept = false

    init(file: URL? = nil, writeDelay: Duration = .milliseconds(500)) {
        self.file = file
        self.writeDelay = writeDelay
        isLoaded = file == nil
        guard let file else { return }
        loading = Task { [weak self, disk] in
            let stored = await withCheckedContinuation { continuation in
                disk.async { continuation.resume(returning: Self.load(from: file)) }
            }
            self?.apply(stored)
        }
    }

    /// Waits for the file read at init to be applied.
    func waitForLoad() async {
        await loading?.value
    }

    /// Whether the tab holds anything the user would lose by closing it:
    /// non-blank text or an image.
    func hasDraft(forTab id: UUID) -> Bool {
        draftedTabs.contains(id)
    }

    private func updateDrafted(_ id: UUID) {
        let drafted = !(attachments[id] ?? []).isEmpty
            || !(drafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard drafted != draftedTabs.contains(id) else { return }
        if drafted {
            draftedTabs.insert(id)
        } else {
            draftedTabs.remove(id)
        }
    }

    func attachments(forTab id: UUID) -> [ChatImage] {
        attachments[id] ?? []
    }

    func attach(_ images: [ChatImage], toTab id: UUID) {
        guard !images.isEmpty else { return }
        attachments[id, default: []].append(contentsOf: images)
        updateDrafted(id)
    }

    func removeAttachment(at index: Int, fromTab id: UUID) {
        guard var existing = attachments[id], existing.indices.contains(index) else { return }
        existing.remove(at: index)
        attachments[id] = existing.isEmpty ? nil : existing
        updateDrafted(id)
    }

    func clearAttachments(forTab id: UUID) {
        guard attachments.removeValue(forKey: id) != nil else { return }
        updateDrafted(id)
    }

    func draft(forTab id: UUID) -> String {
        drafts[id] ?? ""
    }

    func setDraft(_ text: String, forTab id: UUID) {
        guard drafts[id] ?? "" != text else { return }
        if text.isEmpty {
            drafts.removeValue(forKey: id)
        } else {
            drafts[id] = text
        }
        updateDrafted(id)
        noteEdit(id)
        scheduleWrite()
    }

    func isCommandMode(forTab id: UUID) -> Bool {
        commandModeTabs.contains(id)
    }

    func setCommandMode(_ isCommandMode: Bool, forTab id: UUID) {
        let changed = isCommandMode ? commandModeTabs.insert(id).inserted : commandModeTabs.remove(id) != nil
        guard changed else { return }
        noteEdit(id)
        scheduleWrite()
    }

    func forget(tabID: UUID) {
        drafts.removeValue(forKey: tabID)
        attachments.removeValue(forKey: tabID)
        commandModeTabs.remove(tabID)
        updateDrafted(tabID)
        noteEdit(tabID)
        scheduleWrite()
    }

    /// Drops drafts read from the file whose tab no longer exists. Only those:
    /// a tab created this launch may not be in `tabIDs` yet. Called before the
    /// file is read, it prunes once the load lands.
    func pruneRestored(keeping tabIDs: Set<UUID>) {
        guard isLoaded else {
            pruneAfterLoad = tabIDs
            return
        }
        let gone = restoredTabIDs.subtracting(tabIDs)
        restoredTabIDs.removeAll()
        guard !gone.isEmpty else { return }
        for id in gone {
            drafts.removeValue(forKey: id)
            commandModeTabs.remove(id)
            updateDrafted(id)
        }
        scheduleWrite()
    }

    /// Also discards a file read still in flight.
    func reset() {
        isLoaded = true
        pruneAfterLoad = nil
        editedBeforeLoad.removeAll()
        drafts.removeAll()
        attachments.removeAll()
        commandModeTabs.removeAll()
        draftedTabs.removeAll()
        restoredTabIDs.removeAll()
        scheduleWrite()
    }

    private func noteEdit(_ id: UUID) {
        if !isLoaded { editedBeforeLoad.insert(id) }
    }

    private func apply(_ result: LoadResult) {
        guard !isLoaded else { return }
        isLoaded = true
        let stored: [UUID: Entry]
        switch result {
        case .loaded(let entries): stored = entries
        case .kept:
            stored = [:]
            isFileKept = true
        }
        var drafts = drafts
        var commandModeTabs = commandModeTabs
        var restored: Set<UUID> = []
        for (id, entry) in stored where !editedBeforeLoad.contains(id) {
            restored.insert(id)
            if !entry.text.isEmpty { drafts[id] = entry.text }
            if entry.isCommandMode { commandModeTabs.insert(id) }
        }
        editedBeforeLoad.removeAll()
        self.drafts = drafts
        self.commandModeTabs = commandModeTabs
        restored.forEach(updateDrafted)
        restoredTabIDs = restored
        if let kept = pruneAfterLoad {
            pruneAfterLoad = nil
            pruneRestored(keeping: kept)
        }
        if writeAfterLoad {
            writeAfterLoad = false
            scheduleWrite()
        }
    }

    // MARK: - Persistence

    nonisolated struct Entry: Codable, Equatable, Sendable {
        var text: String
        var isCommandMode: Bool
    }

    private func snapshot() -> [UUID: Entry] {
        var stored: [UUID: Entry] = [:]
        for (id, text) in drafts { stored[id] = Entry(text: text, isCommandMode: false) }
        for id in commandModeTabs { stored[id, default: Entry(text: "", isCommandMode: true)].isCommandMode = true }
        return stored
    }

    private func scheduleWrite() {
        guard file != nil, !isFileKept else { return }
        guard isLoaded else {
            writeAfterLoad = true
            return
        }
        guard pendingWrite == nil else { return }
        pendingWrite = Task { [weak self, writeDelay] in
            do { try await Task.sleep(for: writeDelay) } catch { return }
            await self?.write()
        }
    }

    private func write() async {
        pendingWrite = nil
        guard let file else { return }
        let stored = snapshot()
        await withCheckedContinuation { continuation in
            disk.async {
                Self.persist(stored, to: file)
                continuation.resume()
            }
        }
    }

    /// Waits for the load, the pending write, if any, and everything queued
    /// before it.
    func waitForWrites() async {
        await loading?.value
        await pendingWrite?.value
        await withCheckedContinuation { continuation in disk.async { continuation.resume() } }
    }

    /// Writes any pending change now, blocking until it is on disk. For
    /// termination, when a delayed write would never run, so it reads the
    /// file itself if the load has not landed.
    func flush() {
        guard let file else { return }
        if !isLoaded { apply(disk.sync { Self.load(from: file) }) }
        guard let pending = pendingWrite else {
            disk.sync {}
            return
        }
        pending.cancel()
        pendingWrite = nil
        let stored = snapshot()
        disk.sync { Self.persist(stored, to: file) }
    }

    nonisolated enum LoadResult: Sendable {
        case loaded([UUID: Entry])
        /// The file is unreadable and still in place.
        case kept
    }

    /// A file that exists but cannot be read is moved aside before anything
    /// can write over it, since an empty snapshot deletes the file.
    nonisolated static func load(from file: URL) -> LoadResult {
        guard FileManager.default.fileExists(atPath: file.path) else { return .loaded([:]) }
        do {
            let raw = try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))
            return .loaded(Dictionary(uniqueKeysWithValues: raw.compactMap { key, entry in UUID(uuidString: key).map { ($0, entry) } }))
        } catch {
            Log.app.error("Could not read the saved drafts: \(error, privacy: .public)")
        }
        let backup = file.path + ".\(Int(Date.now.timeIntervalSince1970)).bak"
        do {
            try FileManager.default.moveItem(atPath: file.path, toPath: backup)
            Log.app.error("Moved the unreadable drafts aside to \(backup, privacy: .public)")
            return .loaded([:])
        } catch {
            Log.app.error("Could not move the unreadable drafts aside, so drafts will not be saved: \(error, privacy: .public)")
            return .kept
        }
    }

    /// An empty snapshot removes the file.
    private nonisolated static func persist(_ stored: [UUID: Entry], to file: URL) {
        guard !stored.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let raw = Dictionary(uniqueKeysWithValues: stored.map { ($0.key.uuidString, $0.value) })
            try JSONEncoder().encode(raw).write(to: file, options: .atomic)
        } catch {
            Log.app.error("Could not write the drafts: \(error, privacy: .public)")
        }
    }
}
