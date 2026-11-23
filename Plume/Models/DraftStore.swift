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
/// Text and command mode also survive a relaunch, in a JSON file read once at
/// init and rewritten off the main thread after a short delay. Images stay in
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

    init(file: URL? = nil, writeDelay: Duration = .milliseconds(500)) {
        self.file = file
        self.writeDelay = writeDelay
        guard let file, let stored = Self.load(from: file) else { return }
        for (id, entry) in stored {
            if !entry.text.isEmpty { drafts[id] = entry.text }
            if entry.isCommandMode { commandModeTabs.insert(id) }
        }
        restoredTabIDs = Set(stored.keys)
    }

    /// Whether the tab holds anything the user would lose by closing it:
    /// non-blank text or an image.
    func hasDraft(forTab id: UUID) -> Bool {
        !(attachments[id] ?? []).isEmpty
            || !(drafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func attachments(forTab id: UUID) -> [ChatImage] {
        attachments[id] ?? []
    }

    func attach(_ images: [ChatImage], toTab id: UUID) {
        guard !images.isEmpty else { return }
        attachments[id, default: []].append(contentsOf: images)
    }

    func removeAttachment(at index: Int, fromTab id: UUID) {
        guard var existing = attachments[id], existing.indices.contains(index) else { return }
        existing.remove(at: index)
        attachments[id] = existing.isEmpty ? nil : existing
    }

    func clearAttachments(forTab id: UUID) {
        attachments.removeValue(forKey: id)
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
        scheduleWrite()
    }

    func isCommandMode(forTab id: UUID) -> Bool {
        commandModeTabs.contains(id)
    }

    func setCommandMode(_ isCommandMode: Bool, forTab id: UUID) {
        let changed = isCommandMode ? commandModeTabs.insert(id).inserted : commandModeTabs.remove(id) != nil
        if changed { scheduleWrite() }
    }

    func forget(tabID: UUID) {
        drafts.removeValue(forKey: tabID)
        attachments.removeValue(forKey: tabID)
        commandModeTabs.remove(tabID)
        scheduleWrite()
    }

    /// Drops drafts read from the file whose tab no longer exists. Only those:
    /// a tab created this launch may not be in `tabIDs` yet.
    func pruneRestored(keeping tabIDs: Set<UUID>) {
        let gone = restoredTabIDs.subtracting(tabIDs)
        restoredTabIDs.removeAll()
        guard !gone.isEmpty else { return }
        for id in gone {
            drafts.removeValue(forKey: id)
            commandModeTabs.remove(id)
        }
        scheduleWrite()
    }

    func reset() {
        drafts.removeAll()
        attachments.removeAll()
        commandModeTabs.removeAll()
        restoredTabIDs.removeAll()
        scheduleWrite()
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
        guard file != nil, pendingWrite == nil else { return }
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

    /// Waits for the pending write, if any, and everything queued before it.
    func waitForWrites() async {
        await pendingWrite?.value
        await withCheckedContinuation { continuation in disk.async { continuation.resume() } }
    }

    /// Writes any pending change now, blocking until it is on disk. For
    /// termination, when a delayed write would never run.
    func flush() {
        guard let file else { return }
        guard let pending = pendingWrite else {
            disk.sync {}
            return
        }
        pending.cancel()
        pendingWrite = nil
        let stored = snapshot()
        disk.sync { Self.persist(stored, to: file) }
    }

    private nonisolated static func load(from file: URL) -> [UUID: Entry]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        do {
            let raw = try JSONDecoder().decode([String: Entry].self, from: data)
            return Dictionary(uniqueKeysWithValues: raw.compactMap { key, entry in UUID(uuidString: key).map { ($0, entry) } })
        } catch {
            Log.app.error("Could not read the saved drafts: \(error, privacy: .public)")
            return nil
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
