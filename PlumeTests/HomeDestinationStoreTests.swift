import Foundation
import Testing
@testable import Plume

/// Home's destination survives a relaunch in its own file, and comes back
/// only for a draft.
@MainActor
struct HomeDestinationStoreTests {
    private let destination = HomeDestination(
        groupID: UUID(),
        projectPath: "/repos/plume",
        workspace: .worktree(path: "/repos/plume/.plume/worktrees/fix", branch: "ryanm/fix"),
        subfolder: "Plume/UI"
    )

    private func scratchFolder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "HomeDestinationStoreTests-\(UUID().uuidString)")
    }

    @Test func aSavedDestinationSurvivesARelaunch() async {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "home-destination.json")
        let store = HomeDestinationStore(file: file, writeDelay: .zero)
        #expect(await store.restored() == nil)

        store.save(destination)
        await store.waitForWrites()

        #expect(await HomeDestinationStore(file: file).restored() == destination)
    }

    @Test func flushWritesAPendingSaveAtOnce() async {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "home-destination.json")
        let store = HomeDestinationStore(file: file, writeDelay: .neverInATest)

        store.save(destination)
        store.flush()

        #expect(HomeDestinationStore.load(from: file) == destination)
    }

    @Test func anUnreadableFileRestoresNothing() throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "home-destination.json")
        try Data("not json".utf8).write(to: file)

        #expect(HomeDestinationStore.load(from: file) == nil)
    }

    @Test func onlyADraftRestoresTheDestination() async {
        let tab = UUID()
        let drafts = DraftStore()
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "home-destination.json")
        let writer = HomeDestinationStore(file: file, writeDelay: .zero)
        writer.save(destination)
        await writer.waitForWrites()
        let relaunched = HomeDestinationStore(file: file)

        #expect(await HomeComposerTab.restoredDestination(forTab: tab, drafts: drafts, destinations: relaunched) == nil)

        drafts.setDraft("Fix the sidebar", forTab: tab)
        #expect(
            await HomeComposerTab.restoredDestination(forTab: tab, drafts: drafts, destinations: relaunched)
                == destination
        )
    }
}
