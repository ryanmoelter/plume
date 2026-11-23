import Foundation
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

        #expect(relaunched.draft(forTab: prose) == "half a thought")
        #expect(!relaunched.isCommandMode(forTab: prose))
        #expect(relaunched.attachments(forTab: prose).isEmpty)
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

    @Test func flushWritesAPendingDraftImmediately() {
        let file = scratchFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let tab = UUID()
        let store = DraftStore(file: file, writeDelay: .seconds(60))
        store.setDraft("before quit", forTab: tab)

        store.flush()

        #expect(DraftStore(file: file).draft(forTab: tab) == "before quit")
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
        store.setDraft("new", forTab: new)
        store.pruneRestored(keeping: [open])
        await store.waitForWrites()

        #expect(store.draft(forTab: open) == "open")
        #expect(store.draft(forTab: closed) == "")
        #expect(store.draft(forTab: new) == "new")
        #expect(DraftStore(file: file).draft(forTab: closed) == "")
    }
}
