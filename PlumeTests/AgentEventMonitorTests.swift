import Foundation
import Testing
@testable import Plume

@Suite(.hangGuard)
@MainActor
struct AgentEventMonitorTests {
    /// Creates a missing file, as a hook's `>>` does.
    private func append(sessionID: String, to url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let line = #"{"hook_event_name":"UserPromptSubmit","session_id":"\#(sessionID)"}"# + "\n"
        try handle.write(contentsOf: Data(line.utf8))
    }

    @Test
    func watchingATabUnderAnotherTaskFollowsThatTasksFile() async throws {
        let firstTask = UUID()
        let secondTask = UUID()
        let tabID = UUID()
        let monitor = AgentEventMonitor(statusEngine: StatusEngine())
        let (sessions, discovered) = AsyncStream.makeStream(of: String.self)
        monitor.onSessionIDDiscovered = { _, sessionID in discovered.yield(sessionID) }
        defer {
            monitor.stopAll()
            for taskID in [firstTask, secondTask] {
                let folder = AppPaths.eventsFile(taskID: taskID, tabID: tabID).deletingLastPathComponent()
                try? FileManager.default.removeItem(at: folder)
            }
        }

        monitor.watch(taskID: firstTask, tabID: tabID)
        monitor.watch(taskID: secondTask, tabID: tabID)
        try append(sessionID: "moved", to: AppPaths.eventsFile(taskID: secondTask, tabID: tabID))

        var iterator = sessions.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first == "moved")
    }

    @Test
    func restoringAMovedTabKeepsFollowingItsRunningProcess() async throws {
        let firstTask = UUID()
        let secondTask = UUID()
        let tabID = UUID()
        let monitor = AgentEventMonitor(statusEngine: StatusEngine())
        let (sessions, discovered) = AsyncStream.makeStream(of: String.self)
        monitor.onSessionIDDiscovered = { _, sessionID in discovered.yield(sessionID) }
        defer {
            monitor.stopAll()
            for taskID in [firstTask, secondTask] {
                let folder = AppPaths.eventsFile(taskID: taskID, tabID: tabID).deletingLastPathComponent()
                try? FileManager.default.removeItem(at: folder)
            }
        }

        monitor.watch(taskID: firstTask, tabID: tabID)
        monitor.restoreWatching(taskID: secondTask, tabID: tabID)
        try append(sessionID: "still running", to: AppPaths.eventsFile(taskID: firstTask, tabID: tabID))

        var iterator = sessions.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first == "still running")
    }
}
