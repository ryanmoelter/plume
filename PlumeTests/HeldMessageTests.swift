import Foundation
import Testing
@testable import Plume

@MainActor
struct HeldMessageTests {
    private static let untrusted = ClaudePreflight(isTrusted: { _ in false }, isCLIAvailable: { true })

    private func withTab(_ body: (WorkTask, TaskTab) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "held-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let task = WorkTask(title: "T", orderIndex: 0)
        let tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        task.tabs = [tab]
        tab.workingDirectoryPath = folder.path
        defer {
            AgentSessionManager.shared.closeSession(for: tab.id)
            UntrustedDirectoryStore.shared.clear(tabID: tab.id)
            PendingFirstMessageStore.shared.forget(tabID: tab.id)
            DraftStore.shared.setDraft("", forTab: tab.id)
            DraftStore.shared.clearAttachments(forTab: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
            try? FileManager.default.removeItem(at: folder)
        }
        try body(task, tab)
    }

    // MARK: - Launches refused before a process starts

    @Test func tryAgainWithNothingToSendReturnsToTheEmptyState() throws {
        try withTab { (task, tab) throws in
            AgentLauncher.launch(blocks: [], task: task, tab: tab, preflight: Self.untrusted)

            AgentLauncher.retryFailedStart(task: task, tab: tab, preflight: Self.untrusted)

            #expect(AgentSessionManager.shared.existingSession(for: tab.id) == nil)
            #expect(UntrustedDirectoryStore.shared.path(forTab: tab.id) == nil)
        }
    }
}
