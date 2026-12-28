import AppKit
import Foundation
import GhosttyTerminal
import SwiftData
import SwiftUI
import Testing

@testable import Plume

/// Closing a tab, archiving its task and deleting its task each end the tab's
/// terminal. Only archiving keeps the last screen, which the tab shows again
/// when its task comes back.
@MainActor
@Suite(.serialized, .hangGuard)
struct ForgottenTerminalTests {
    enum Ending: CaseIterable {
        case close, archive, delete
    }

    private let context: ModelContext

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
    }

    private func terminalTab() -> (WorkTask, TaskTab) {
        let task = TaskStore.createTask(in: context, siblings: [])
        return (task, TaskStore.addTab(to: task, kind: .terminal, in: context))
    }

    private func end(_ ending: Ending, _ task: WorkTask, _ tab: TaskTab) {
        switch ending {
        case .close: TaskStore.closeTab(tab, in: context)
        case .archive: TaskStore.archive(task)
        case .delete: TaskStore.delete(task, in: context)
        }
    }

    @Test(arguments: Ending.allCases)
    func theTerminalCloses(ending: Ending) {
        let (task, tab) = terminalTab()
        let id = tab.id
        _ = SurfaceManager.shared.session(for: id, options: TerminalSurfaceOptions())
        defer { SurfaceManager.shared.closeSession(for: id) }

        end(ending, task, tab)

        #expect(SurfaceManager.shared.existingSession(for: id) == nil)
    }

    @Test(arguments: Ending.allCases)
    func onlyArchivingKeepsTheLastScreen(ending: Ending) async throws {
        try requireAwakeDisplay()
        let directory = FileManager.default.temporaryDirectory.appending(path: "forgotten-terminal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = TerminalHistoryDisk(directory: directory)
        let history = TerminalHistoryStore(disk: disk)
        history.isEnabled = { true }

        let (task, tab) = terminalTab()
        let id = tab.id
        let session = SurfaceManager.shared.session(for: id, options: TerminalSurfaceOptions(
            workingDirectory: NSTemporaryDirectory(),
            command: "/bin/sh -c 'echo last screen; sleep 600'"
        ))
        session.recordsHistory = true
        defer { SurfaceManager.shared.closeSession(for: id) }
        let host = NSHostingView(rootView: TerminalTabView(session: session))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
        }
        func screen() -> String? { session.newestOutput(lines: 100, maxBytes: 10_000) }
        for _ in 0..<600 where screen()?.contains("last screen") != true {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(screen()?.contains("last screen") == true)
        disk.write(screen: "an earlier screen", tabID: id)

        TaskStore.terminalHistory = history
        end(ending, task, tab)
        TaskStore.terminalHistory = .shared

        try #require(disk.waitForWrites(timeout: 30))
        let saved = try? String(contentsOf: disk.file(for: id), encoding: .utf8)
        if ending == .archive {
            #expect(saved?.contains("last screen") == true)
        } else {
            #expect(saved == nil)
        }
    }
}
