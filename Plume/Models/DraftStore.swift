import CryptoKit
import Foundation
import Observation
import os

/// An unsent comment on a Linear issue. It belongs to the issue and the Linear
/// user writing it rather than to a tab, so it outlives the issue's tab.
nonisolated struct IssueDraft: Codable, Equatable, Sendable {
    struct Owner: Codable, Equatable, Sendable {
        let orgID: String
        let viewerID: String?
        let issueID: String

        var id: UUID {
            let digest = SHA256.hash(data: Data([orgID, viewerID ?? "", issueID].joined(separator: "\n").utf8))
            return Array(digest).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        }

        func belongs(to account: LinearAccount) -> Bool {
            account.orgID == orgID && account.viewerID == viewerID
        }
    }

    /// A comment Plume sent without learning whether Linear accepted it.
    /// Sending the same text again reuses its ID.
    struct Attempt: Codable, Equatable, Sendable {
        let id: String
        let body: String

        func matches(_ text: String) -> Bool {
            body.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    let owner: Owner
    var text = ""
    var attempt: Attempt?
}

/// The unsent composer text and attached images of every tab, and whether
/// that text is a shell command rather than a message.
///
/// A chat tab's view is unmounted whenever it stops being the selected tab,
/// so a draft held as view state disappears the moment the user looks at
/// anything else. Keeping it here, keyed by tab, is what lets a half-written
/// message survive a tab or task switch.
///
/// Everything also survives a relaunch, read off the main thread at init.
/// Text and command mode share one JSON file, rewritten off the main thread
/// after a short delay. Images, which can run to megabytes, get a file per tab
/// in `draft-attachments/` beside it, written only when that tab's images
/// change, so typing never rewrites image data. Sending clears a tab's images,
/// which deletes its file. A store made with no file keeps everything in
/// memory.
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
    /// Keyed by `IssueDraft.Owner.id`, not by tab.
    private var issueDrafts: [UUID: IssueDraft] = [:]
    /// The unsent note in a tab's plan feedback box. Not part of `draftedTabs`:
    /// it never blocks closing a tab.
    @ObservationIgnored private var planFeedbacks: [UUID: String] = [:]
    /// Tabs with non-blank text or an image. Changes only when a tab gains or
    /// loses its draft, so a status view reading it is not redrawn per keystroke.
    private var draftedTabs: Set<UUID> = []
    /// Tabs whose composer is in command mode. Kept beside the draft because
    /// it is part of the same unsent state: the `!` that starts the mode is
    /// taken out of the text, so nothing in the draft records it.
    private var commandModeTabs: Set<UUID> = []

    @ObservationIgnored private let file: URL?
    @ObservationIgnored private let attachmentsFolder: URL?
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
    /// Kept apart from `editedBeforeLoad` because each half has its own file:
    /// typing before the load must not discard the tab's restored images.
    @ObservationIgnored private var attachmentsEditedBeforeLoad: Set<UUID> = []
    @ObservationIgnored private var pruneAfterLoad: Set<UUID>?
    @ObservationIgnored private var issueAccountsAfterLoad: [LinearAccount]?
    /// Set when the file could be neither read nor moved aside, so no write
    /// replaces what the user may still recover from it.
    @ObservationIgnored private var isFileKept = false

    init(file: URL? = nil, writeDelay: Duration = .milliseconds(500)) {
        self.file = file
        attachmentsFolder = file.map(Self.attachmentsFolder(beside:))
        self.writeDelay = writeDelay
        isLoaded = file == nil
        guard let file, let attachmentsFolder else { return }
        loading = Task { [weak self, disk] in
            let stored = await withCheckedContinuation { continuation in
                disk.async {
                    continuation.resume(returning: (Self.load(from: file), Self.loadAttachments(in: attachmentsFolder)))
                }
            }
            self?.apply(stored.0, attachments: stored.1)
        }
    }

    nonisolated static func attachmentsFolder(beside file: URL) -> URL {
        file.deletingLastPathComponent().appending(path: "draft-attachments")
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
            || (drafts[id] ?? "").contains { !$0.isWhitespace }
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
        attachmentsChanged(id)
    }

    func removeAttachment(at index: Int, fromTab id: UUID) {
        guard var existing = attachments[id], existing.indices.contains(index) else { return }
        existing.remove(at: index)
        attachments[id] = existing.isEmpty ? nil : existing
        updateDrafted(id)
        attachmentsChanged(id)
    }

    func clearAttachments(forTab id: UUID) {
        guard attachments.removeValue(forKey: id) != nil else { return }
        updateDrafted(id)
        attachmentsChanged(id)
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

    func planFeedback(forTab id: UUID) -> String {
        planFeedbacks[id] ?? ""
    }

    func setPlanFeedback(_ text: String, forTab id: UUID) {
        guard planFeedbacks[id] ?? "" != text else { return }
        if text.isEmpty {
            planFeedbacks.removeValue(forKey: id)
        } else {
            planFeedbacks[id] = text
        }
        noteEdit(id)
        scheduleWrite()
    }

    func issueDraft(for owner: IssueDraft.Owner) -> IssueDraft {
        issueDrafts[owner.id] ?? IssueDraft(owner: owner)
    }

    func setIssueDraft(_ draft: IssueDraft) {
        guard issueDraft(for: draft.owner) != draft else { return }
        issueDrafts[draft.owner.id] = draft.text.isEmpty && draft.attempt == nil ? nil : draft
        noteEdit(draft.owner.id)
        scheduleWrite()
    }

    /// Drops the comment drafts of every Linear user but those in `accounts`.
    /// Called before the file is read, it drops the file's once the load lands.
    func keepIssueDrafts(of accounts: [LinearAccount]) {
        if !isLoaded { issueAccountsAfterLoad = accounts }
        for draft in issueDrafts.values where !accounts.contains(where: draft.owner.belongs(to:)) {
            setIssueDraft(IssueDraft(owner: draft.owner))
        }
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
        planFeedbacks.removeValue(forKey: tabID)
        attachments.removeValue(forKey: tabID)
        commandModeTabs.remove(tabID)
        updateDrafted(tabID)
        noteEdit(tabID)
        attachmentsChanged(tabID)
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
        for id in gone {
            drafts.removeValue(forKey: id)
            planFeedbacks.removeValue(forKey: id)
            attachments.removeValue(forKey: id)
            commandModeTabs.remove(id)
            updateDrafted(id)
        }
        sweepAttachmentFiles(keeping: tabIDs.union(attachments.keys))
        guard !gone.isEmpty else { return }
        scheduleWrite()
    }

    /// Also discards a file read still in flight.
    func reset() {
        isLoaded = true
        pruneAfterLoad = nil
        issueAccountsAfterLoad = nil
        editedBeforeLoad.removeAll()
        attachmentsEditedBeforeLoad.removeAll()
        drafts.removeAll()
        planFeedbacks.removeAll()
        attachments.removeAll()
        issueDrafts.removeAll()
        commandModeTabs.removeAll()
        draftedTabs.removeAll()
        restoredTabIDs.removeAll()
        if let attachmentsFolder {
            disk.async { try? FileManager.default.removeItem(at: attachmentsFolder) }
        }
        scheduleWrite()
    }

    private func noteEdit(_ id: UUID) {
        if !isLoaded { editedBeforeLoad.insert(id) }
    }

    /// Written straight away rather than debounced: images change a few times
    /// a message at most. The load was queued first at init, so a write
    /// before it lands never races the read.
    private func attachmentsChanged(_ id: UUID) {
        if !isLoaded { attachmentsEditedBeforeLoad.insert(id) }
        guard let attachmentsFolder else { return }
        let images = attachments[id] ?? []
        disk.async { Self.persistAttachments(images, forTab: id, in: attachmentsFolder) }
    }

    private func sweepAttachmentFiles(keeping tabIDs: Set<UUID>) {
        guard let attachmentsFolder else { return }
        disk.async { Self.removeAttachmentFiles(in: attachmentsFolder, except: tabIDs) }
    }

    private func apply(_ result: LoadResult, attachments storedAttachments: [UUID: [ChatImage]] = [:]) {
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
        var planFeedbacks = planFeedbacks
        var commandModeTabs = commandModeTabs
        var attachments = attachments
        var restored: Set<UUID> = []
        for (id, entry) in stored where !editedBeforeLoad.contains(id) {
            // Not a tab's, so `pruneRestored` must not see it.
            if let draft = entry.issue {
                issueDrafts[id] = draft
                continue
            }
            restored.insert(id)
            if !entry.text.isEmpty { drafts[id] = entry.text }
            if let feedback = entry.planFeedback, !feedback.isEmpty { planFeedbacks[id] = feedback }
            if entry.isCommandMode { commandModeTabs.insert(id) }
        }
        for (id, images) in storedAttachments where !attachmentsEditedBeforeLoad.contains(id) {
            restored.insert(id)
            attachments[id] = images
        }
        editedBeforeLoad.removeAll()
        attachmentsEditedBeforeLoad.removeAll()
        self.drafts = drafts
        self.planFeedbacks = planFeedbacks
        self.commandModeTabs = commandModeTabs
        self.attachments = attachments
        restored.forEach(updateDrafted)
        restoredTabIDs = restored
        if let kept = pruneAfterLoad {
            pruneAfterLoad = nil
            pruneRestored(keeping: kept)
        }
        if let accounts = issueAccountsAfterLoad {
            issueAccountsAfterLoad = nil
            keepIssueDrafts(of: accounts)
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
        var planFeedback: String?
        var issue: IssueDraft?
    }

    private func snapshot() -> [UUID: Entry] {
        var stored: [UUID: Entry] = [:]
        for (id, text) in drafts { stored[id] = Entry(text: text, isCommandMode: false) }
        for id in commandModeTabs { stored[id, default: Entry(text: "", isCommandMode: true)].isCommandMode = true }
        for (id, text) in planFeedbacks { stored[id, default: Entry(text: "", isCommandMode: false)].planFeedback = text }
        for (id, draft) in issueDrafts { stored[id] = Entry(text: "", isCommandMode: false, issue: draft) }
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
        guard let file, let attachmentsFolder else { return }
        if !isLoaded {
            let stored = disk.sync { (Self.load(from: file), Self.loadAttachments(in: attachmentsFolder)) }
            apply(stored.0, attachments: stored.1)
        }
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
            return .loaded(Dictionary(raw.compactMap { key, entry in UUID(uuidString: key).map { ($0, entry) } }, uniquingKeysWith: { _, last in last }))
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

    private nonisolated struct StoredImage: Codable {
        var mediaType: String
        var base64: String
    }

    private nonisolated static func attachmentFile(forTab id: UUID, in folder: URL) -> URL {
        folder.appending(path: "\(id.uuidString).json")
    }

    /// An unreadable file is deleted rather than moved aside: a half-written
    /// image is no use to recover by hand, and keeping one would pile up a
    /// multi-megabyte backup per failure.
    nonisolated static func loadAttachments(in folder: URL) -> [UUID: [ChatImage]] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [:] }
        var loaded: [UUID: [ChatImage]] = [:]
        for name in names where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.dropLast(".json".count))) else { continue }
            let file = folder.appending(path: name)
            do {
                let stored = try JSONDecoder().decode([StoredImage].self, from: Data(contentsOf: file))
                guard !stored.isEmpty else { continue }
                loaded[id] = stored.map { ChatImage(mediaType: $0.mediaType, base64: $0.base64) }
            } catch {
                Log.app.error("Dropping an unreadable draft attachment file \(name, privacy: .public): \(error, privacy: .public)")
                try? FileManager.default.removeItem(at: file)
            }
        }
        return loaded
    }

    /// No images removes the tab's file.
    private nonisolated static func persistAttachments(_ images: [ChatImage], forTab id: UUID, in folder: URL) {
        let file = attachmentFile(forTab: id, in: folder)
        guard !images.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let stored = images.map { StoredImage(mediaType: $0.mediaType, base64: $0.base64) }
            try JSONEncoder().encode(stored).write(to: file, options: .atomic)
        } catch {
            Log.app.error("Could not write the draft attachments: \(error, privacy: .public)")
        }
    }

    private nonisolated static func removeAttachmentFiles(in folder: URL, except tabIDs: Set<UUID>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.dropLast(".json".count))), !tabIDs.contains(id) else { continue }
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }
}

/// Messages that never reached an agent, as one draft. A message can be held
/// in more than one place at once, so a repeat is dropped.
nonisolated enum UnsentText {
    static func joined(_ messages: [String]) -> String {
        var seen: Set<String> = []
        return messages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .joined(separator: "\n\n")
    }
}
