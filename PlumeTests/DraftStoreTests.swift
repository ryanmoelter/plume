import Foundation
import Observation
import Synchronization
import Testing

@testable import Plume

@MainActor
struct DraftStoreTests {
    @Test func remembersADraftPerTab() {
        let store = DraftStore()
        let first = UUID()
        let second = UUID()

        store.setDraft("half a thought", forTab: first)

        #expect(store.draft(forTab: first) == "half a thought")
        #expect(store.draft(forTab: second) == "")
    }

    @Test func emptyTextClearsTheDraft() {
        let store = DraftStore()
        let tab = UUID()
        store.setDraft("typed", forTab: tab)

        store.setDraft("", forTab: tab)

        #expect(store.draft(forTab: tab) == "")
    }

    @Test func forgettingATabDropsItsDraft() {
        let store = DraftStore()
        let kept = UUID()
        let closed = UUID()
        store.setDraft("kept", forTab: kept)
        store.setDraft("closed", forTab: closed)

        store.forget(tabID: closed)

        #expect(store.draft(forTab: closed) == "")
        #expect(store.draft(forTab: kept) == "kept")
    }

    /// Command mode outlives an empty draft: clearing the text to retype a
    /// command must not drop the user back into prose.
    @Test func commandModeSurvivesAnEmptiedDraft() {
        let store = DraftStore()
        let tab = UUID()
        store.setCommandMode(true, forTab: tab)
        store.setDraft("ls", forTab: tab)

        store.setDraft("", forTab: tab)

        #expect(store.isCommandMode(forTab: tab))
    }

    @Test func forgettingATabLeavesCommandMode() {
        let store = DraftStore()
        let tab = UUID()
        store.setCommandMode(true, forTab: tab)

        store.forget(tabID: tab)

        #expect(!store.isCommandMode(forTab: tab))
    }

    @Test func planFeedbackSurvivesARelaunchUntilCleared() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let tab = UUID()
        let store = DraftStore(file: file, writeDelay: .zero)
        store.setPlanFeedback("split step 2", forTab: tab)
        await store.waitForWrites()

        let relaunched = await loaded(file)
        #expect(relaunched.planFeedback(forTab: tab) == "split step 2")
        #expect(relaunched.draft(forTab: tab) == "")
        #expect(!relaunched.hasDraft(forTab: tab))

        relaunched.setPlanFeedback("", forTab: tab)
        await relaunched.waitForWrites()
        #expect(await loaded(file).planFeedback(forTab: tab) == "")
    }

    @Test func anIssueDraftSurvivesARelaunchWithoutATab() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        func owner(_ viewer: String) -> IssueDraft.Owner { .init(orgID: "org", viewerID: viewer, issueID: "APP-1") }
        let draft = IssueDraft(owner: owner("alex"), text: "Half a comment", attempt: .init(id: "c", body: "Half a comment"))
        let store = DraftStore(file: file, writeDelay: .neverInATest)
        store.setIssueDraft(draft)
        store.flush()

        let relaunched = await loaded(file)
        relaunched.pruneRestored(keeping: [])
        #expect(relaunched.issueDraft(for: owner("alex")) == draft)
        #expect(relaunched.issueDraft(for: owner("sam")).text.isEmpty)

        let sam = LinearAccount(orgID: "org", orgName: "Org", urlKey: "org", viewerName: "Sam", viewerID: "sam")
        let loading = DraftStore(file: file, writeDelay: .neverInATest)
        loading.keepIssueDrafts(of: [sam])
        await loading.waitForLoad()
        #expect(loading.issueDraft(for: owner("alex")).text.isEmpty)

        relaunched.keepIssueDrafts(of: [sam])
        #expect(relaunched.issueDraft(for: owner("alex")).text.isEmpty)
    }

    private func scratchFile() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "DraftStoreTests-\(UUID().uuidString)")
            .appending(path: "drafts.json")
    }

    @Test func aDraftAndCommandModeSurviveARelaunch() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (prose, command) = (UUID(), UUID())
        let store = DraftStore(file: file, writeDelay: .zero)
        store.setDraft("half a thought", forTab: prose)
        store.setCommandMode(true, forTab: command)
        store.setDraft("ls", forTab: command)
        store.attach([ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")], toTab: prose)
        await store.waitForWrites()

        let relaunched = DraftStore(file: file)
        await relaunched.waitForLoad()

        #expect(relaunched.draft(forTab: prose) == "half a thought")
        #expect(!relaunched.isCommandMode(forTab: prose))
        #expect(relaunched.attachments(forTab: prose) == [ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")])
        #expect(relaunched.draft(forTab: command) == "ls")
        #expect(relaunched.isCommandMode(forTab: command))
    }

    @Test func forgettingATabRemovesItFromDisk() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (kept, closed) = (UUID(), UUID())
        let store = DraftStore(file: file, writeDelay: .zero)
        store.setDraft("kept", forTab: kept)
        store.setDraft("closed", forTab: closed)
        await store.waitForWrites()

        store.forget(tabID: closed)
        await store.waitForWrites()

        let relaunched = DraftStore(file: file)
        await relaunched.waitForLoad()
        #expect(relaunched.draft(forTab: closed) == "")
        #expect(relaunched.draft(forTab: kept) == "kept")
    }

    @Test func clearingEveryDraftRemovesTheFile() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let tab = UUID()
        let store = DraftStore(file: file, writeDelay: .zero)
        store.setDraft("typed", forTab: tab)
        await store.waitForWrites()

        store.setDraft("", forTab: tab)
        await store.waitForWrites()

        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func flushWritesAPendingDraftImmediately() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let tab = UUID()
        let store = DraftStore(file: file, writeDelay: .neverInATest)
        store.setDraft("before quit", forTab: tab)

        store.flush()

        #expect(await loaded(file).draft(forTab: tab) == "before quit")
    }

    /// A tab made this launch is not in the keep set yet, so pruning must
    /// spare everything that did not come from the file.
    @Test func pruningDropsOnlyRestoredDraftsOfGoneTabs() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (open, closed, new) = (UUID(), UUID(), UUID())
        let earlier = DraftStore(file: file, writeDelay: .zero)
        earlier.setDraft("open", forTab: open)
        earlier.setDraft("closed", forTab: closed)
        await earlier.waitForWrites()

        let store = DraftStore(file: file, writeDelay: .zero)
        await store.waitForLoad()
        store.setDraft("new", forTab: new)
        store.pruneRestored(keeping: [open])
        await store.waitForWrites()

        #expect(store.draft(forTab: open) == "open")
        #expect(store.draft(forTab: closed) == "")
        #expect(store.draft(forTab: new) == "new")
        #expect(await loaded(file).draft(forTab: closed) == "")
    }

    private func loaded(_ file: URL) async -> DraftStore {
        let store = DraftStore(file: file)
        await store.waitForLoad()
        return store
    }

    /// Restore runs before the file is read on a fast launch, so the prune it
    /// asks for waits for the load.
    @Test func pruningBeforeTheLoadAppliesOnceItLands() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (open, closed) = (UUID(), UUID())
        let earlier = DraftStore(file: file, writeDelay: .zero)
        earlier.setDraft("open", forTab: open)
        earlier.setDraft("closed", forTab: closed)
        await earlier.waitForWrites()

        let store = DraftStore(file: file, writeDelay: .zero)
        store.pruneRestored(keeping: [open])
        await store.waitForLoad()
        await store.waitForWrites()

        #expect(store.draft(forTab: open) == "open")
        #expect(store.draft(forTab: closed) == "")
        #expect(await loaded(file).draft(forTab: closed) == "")
    }

    @Test func anEditBeforeTheLoadWinsOverTheFile() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (edited, cleared, untouched) = (UUID(), UUID(), UUID())
        let earlier = DraftStore(file: file, writeDelay: .zero)
        earlier.setDraft("old", forTab: edited)
        earlier.setDraft("old", forTab: cleared)
        earlier.setDraft("kept", forTab: untouched)
        await earlier.waitForWrites()

        let store = DraftStore(file: file, writeDelay: .zero)
        store.setDraft("new", forTab: edited)
        store.forget(tabID: cleared)
        await store.waitForLoad()
        await store.waitForWrites()

        #expect(store.draft(forTab: edited) == "new")
        #expect(store.draft(forTab: cleared) == "")
        #expect(store.draft(forTab: untouched) == "kept")
        #expect(store.hasDraft(forTab: untouched))
        let relaunched = await loaded(file)
        #expect(relaunched.draft(forTab: edited) == "new")
        #expect(relaunched.draft(forTab: cleared) == "")
        #expect(relaunched.draft(forTab: untouched) == "kept")
    }

    @Test func flushBeforeTheLoadKeepsTheFile() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (saved, typed) = (UUID(), UUID())
        let earlier = DraftStore(file: file, writeDelay: .zero)
        earlier.setDraft("saved", forTab: saved)
        await earlier.waitForWrites()

        let store = DraftStore(file: file, writeDelay: .neverInATest)
        store.setDraft("typed", forTab: typed)
        store.flush()

        let relaunched = await loaded(file)
        #expect(relaunched.draft(forTab: saved) == "saved")
        #expect(relaunched.draft(forTab: typed) == "typed")
    }

    /// An empty snapshot deletes the file, so an unreadable one has to be out
    /// of the way before the first write.
    @Test func anUnreadableFileIsMovedAsideBeforeAnyWrite() async throws {
        let file = scratchFile()
        let folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let garbage = Data("{not json".utf8)
        try garbage.write(to: file)
        let tab = UUID()

        let store = DraftStore(file: file, writeDelay: .zero)
        await store.waitForLoad()
        store.setDraft("typed", forTab: tab)
        store.setDraft("", forTab: tab)
        await store.waitForWrites()

        let backups = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".bak") }
        #expect(backups.count == 1)
        let backup = try #require(backups.first)
        #expect(backup.hasPrefix("drafts.json."))
        #expect(try Data(contentsOf: folder.appending(path: backup)) == garbage)
    }

    @Test func aMissingFileLoadsEmptyAndLeavesNoBackup() async throws {
        let file = scratchFile()
        let folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        guard case .loaded(let entries) = DraftStore.load(from: file) else {
            Issue.record("a missing file should load as empty")
            return
        }
        #expect(entries.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func keysDifferingOnlyInCaseLoadWithoutTrapping() throws {
        let file = scratchFile()
        let folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        let json = """
        {"\(id.uuidString.lowercased())": {"text": "a", "isCommandMode": false},
         "\(id.uuidString.uppercased())": {"text": "b", "isCommandMode": false}}
        """
        try Data(json.utf8).write(to: file)

        guard case .loaded(let entries) = DraftStore.load(from: file) else {
            Issue.record("the file should load")
            return
        }
        #expect(entries.count == 1)
        #expect(entries[id] != nil)
    }

    private let image = ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")

    private func attachmentFile(_ tab: UUID, beside file: URL) -> URL {
        DraftStore.attachmentsFolder(beside: file).appending(path: "\(tab.uuidString).json")
    }

    @Test func anImageOnlyDraftSurvivesARelaunchOutsideTheTextFile() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let tab = UUID()
        let store = DraftStore(file: file, writeDelay: .zero)
        store.attach([image, image], toTab: tab)
        await store.waitForWrites()

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: attachmentFile(tab, beside: file).path))
        let relaunched = await loaded(file)
        #expect(relaunched.attachments(forTab: tab) == [image, image])
        #expect(relaunched.hasDraft(forTab: tab))
    }

    @Test func clearingAttachmentsDeletesTheirFile() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (sent, removed) = (UUID(), UUID())
        let store = DraftStore(file: file, writeDelay: .zero)
        store.attach([image], toTab: sent)
        store.attach([image], toTab: removed)
        await store.waitForWrites()

        store.clearAttachments(forTab: sent)
        store.removeAttachment(at: 0, fromTab: removed)
        await store.waitForWrites()

        #expect(!FileManager.default.fileExists(atPath: attachmentFile(sent, beside: file).path))
        #expect(!FileManager.default.fileExists(atPath: attachmentFile(removed, beside: file).path))
        #expect(await loaded(file).attachments(forTab: sent).isEmpty)
    }

    @Test func forgettingATabDeletesItsAttachmentFile() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let tab = UUID()
        let store = DraftStore(file: file, writeDelay: .zero)
        store.attach([image], toTab: tab)
        await store.waitForWrites()

        store.forget(tabID: tab)
        await store.waitForWrites()

        #expect(!FileManager.default.fileExists(atPath: attachmentFile(tab, beside: file).path))
    }

    @Test func pruningDeletesAttachmentsOfGoneTabsAndOrphans() async throws {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (open, closed, new) = (UUID(), UUID(), UUID())
        let earlier = DraftStore(file: file, writeDelay: .zero)
        earlier.attach([image], toTab: open)
        earlier.attach([image], toTab: closed)
        await earlier.waitForWrites()
        let orphan = UUID()
        try FileManager.default.copyItem(at: attachmentFile(open, beside: file), to: attachmentFile(orphan, beside: file))

        let store = DraftStore(file: file, writeDelay: .zero)
        await store.waitForLoad()
        store.attach([image], toTab: new)
        store.pruneRestored(keeping: [open])
        await store.waitForWrites()

        #expect(store.attachments(forTab: closed).isEmpty)
        #expect(!store.hasDraft(forTab: closed))
        let remaining = try Set(FileManager.default.contentsOfDirectory(atPath: DraftStore.attachmentsFolder(beside: file).path))
        #expect(remaining == ["\(open.uuidString).json", "\(new.uuidString).json"])
    }

    @Test func anAttachBeforeTheLoadWinsOverTheFile() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (attached, typed) = (UUID(), UUID())
        let earlier = DraftStore(file: file, writeDelay: .zero)
        earlier.attach([image], toTab: attached)
        earlier.attach([image], toTab: typed)
        await earlier.waitForWrites()

        let store = DraftStore(file: file, writeDelay: .zero)
        let pasted = ChatImage(mediaType: "image/jpeg", base64: "cGFzdGVk")
        store.attach([pasted], toTab: attached)
        store.setDraft("caption", forTab: typed)
        await store.waitForLoad()
        await store.waitForWrites()

        #expect(store.attachments(forTab: attached) == [pasted])
        #expect(store.attachments(forTab: typed) == [image])
        let relaunched = await loaded(file)
        #expect(relaunched.attachments(forTab: attached) == [pasted])
        #expect(relaunched.attachments(forTab: typed) == [image])
    }

    @Test func anUnreadableAttachmentFileIsDropped() async throws {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let tab = UUID()
        let folder = DraftStore.attachmentsFolder(beside: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: attachmentFile(tab, beside: file))

        let store = await loaded(file)

        #expect(store.attachments(forTab: tab).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func flushWritesPendingAttachmentsBeforeTheLoad() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let tab = UUID()
        let store = DraftStore(file: file, writeDelay: .neverInATest)
        store.attach([image], toTab: tab)

        store.flush()

        #expect(FileManager.default.fileExists(atPath: attachmentFile(tab, beside: file).path))
    }

    @Test func resetDeletesEveryAttachmentFile() async {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = DraftStore(file: file, writeDelay: .zero)
        store.attach([image], toTab: UUID())
        await store.waitForWrites()

        store.reset()
        await store.waitForWrites()

        #expect(!FileManager.default.fileExists(atPath: DraftStore.attachmentsFolder(beside: file).path))
    }

    /// Typing that keeps a draft non-blank must not redraw every status view.
    @Test func hasDraftChangesOnlyWhenADraftAppearsOrGoes() {
        let store = DraftStore()
        let tab = UUID()
        func tracksChange(_ edit: () -> Void) -> Bool {
            let changed = Mutex(false)
            withObservationTracking { _ = store.hasDraft(forTab: tab) } onChange: { changed.withLock { $0 = true } }
            edit()
            return changed.withLock { $0 }
        }

        #expect(tracksChange { store.setDraft("a", forTab: tab) })
        #expect(!tracksChange { store.setDraft("ab", forTab: tab) })
        #expect(!tracksChange { store.attach([ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")], toTab: tab) })
        #expect(!tracksChange { store.setDraft("", forTab: tab) })
        #expect(store.hasDraft(forTab: tab))
        #expect(tracksChange { store.clearAttachments(forTab: tab) })
        #expect(!store.hasDraft(forTab: tab))
    }
}
