import Foundation
import Testing
@testable import Plume

/// A Claude Code resume runs from the directory the session was launched in,
/// which the transcript's first `cwd` records, even after the tab has moved
/// into a worktree. A fresh launch, or a resume with no transcript to read or
/// whose launch folder was deleted, runs from wherever the tab is now.
@MainActor
struct ClaudeResumeDirectoryTests {
    private let checkout = "/Users/me/Notability"
    private let worktree = "/Users/me/Notability/.worktrees/babysit"

    private func makeTab() -> TaskTab {
        let task = WorkTask(title: "T", orderIndex: 0)
        let tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        task.tabs = [tab]
        tab.workingDirectoryPath = worktree
        return tab
    }

    private func writeTranscript(_ lines: [String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "resume-\(UUID().uuidString).jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func aResumeRunsFromTheTranscriptsLaunchDirectory() throws {
        let tab = makeTab()
        let url = try writeTranscript([
            #"{"type":"permission-mode","permissionMode":"plan"}"#,
            #"{"type":"user","cwd":"\#(checkout)"}"#,
            #"{"type":"assistant","cwd":"\#(worktree)"}"#,
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        tab.sessionJSONLPath = url.path

        #expect(AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: "abc") == checkout)
    }

    @Test func aMoveInsideAnEnteredWorktreeFallsBackToTheTranscript() throws {
        let tab = makeTab()
        let moved = FileManager.default.temporaryDirectory.appending(path: "wt-\(UUID().uuidString)")
        let inside = moved.appending(path: "sub")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: moved) }
        let url = try writeTranscript([
            #"{"type":"user","cwd":"\#(checkout)"}"#,
            #"{"type":"user","toolUseResult":{"worktreePath":"\#(moved.path)"}}"#,
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        tab.sessionJSONLPath = url.path
        tab.recordMove(to: inside.path, sessionID: "abc")

        #expect(AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: "abc") == checkout)
    }

    @Test func aMoveAfterLeavingTheWorktreeIsKept() throws {
        let tab = makeTab()
        let moved = FileManager.default.temporaryDirectory.appending(path: "wt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: moved) }
        let url = try writeTranscript([
            #"{"type":"user","cwd":"\#(checkout)"}"#,
            #"{"type":"user","toolUseResult":{"worktreePath":"\#(moved.path)"}}"#,
            #"{"type":"user","toolUseResult":{"worktreePath":"\#(moved.path)","restoredCwd":"\#(checkout)"}}"#,
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        tab.sessionJSONLPath = url.path
        tab.recordMove(to: moved.path, sessionID: "abc")

        #expect(AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: "abc") == moved.path)
    }

    @Test func aFreshLaunchRunsFromTheTabsCurrentDirectory() throws {
        let tab = makeTab()
        let url = try writeTranscript([#"{"type":"user","cwd":"\#(checkout)"}"#])
        defer { try? FileManager.default.removeItem(at: url) }
        tab.sessionJSONLPath = url.path

        #expect(AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: nil) == worktree)
    }

    @Test func aResumeWithNoTranscriptRunsFromTheTabsCurrentDirectory() {
        let tab = makeTab()

        #expect(
            AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: "no-such-session-\(UUID())")
                == worktree
        )
    }

    private func makeFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func anExistingLaunchFolderWinsOverTheCurrentOne() throws {
        let tab = makeTab()
        let launched = try makeFolder(), current = try makeFolder()
        let url = try writeTranscript([#"{"type":"user","cwd":"\#(launched.path)"}"#])
        defer { for item in [launched, current, url] { try? FileManager.default.removeItem(at: item) } }
        tab.sessionJSONLPath = url.path
        tab.workingDirectoryPath = current.path

        #expect(AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: "abc") == launched.path)
    }

    @Test func aDeletedLaunchFolderFallsBackToTheTabsCurrentOne() throws {
        let tab = makeTab()
        let current = try makeFolder()
        let url = try writeTranscript([
            #"{"type":"user","cwd":"\#(checkout)"}"#,
            #"{"type":"user","toolUseResult":{"worktreePath":"\#(current.path)"}}"#,
        ])
        defer { for item in [current, url] { try? FileManager.default.removeItem(at: item) } }
        tab.sessionJSONLPath = url.path
        tab.workingDirectoryPath = current.path

        #expect(AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: "abc") == current.path)
    }

    @Test func aResumeWithNoFolderLeftNamesTheMissingOneAndKeepsTheMessage() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let url = try writeTranscript([#"{"type":"user","cwd":"\#(checkout)"}"#])
        defer {
            AgentSessionManager.shared.closeSession(for: tab.id)
            try? FileManager.default.removeItem(at: url)
        }
        tab.sessionJSONLPath = url.path

        AgentLauncher.launch(message: "Hello", task: task, tab: tab, resumeSessionID: "abc")

        let session = try #require(AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession)
        #expect(session.startFailure == .missingDirectory(path: checkout))
        #expect(session.startFailure?.detail?.contains(checkout) == true)
        #expect(session.queuedMessages.map(\.plainText) == ["Hello"])
    }

    @Test func aFallbackFolderStillNeedsTrust() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let current = try makeFolder()
        let url = try writeTranscript([#"{"type":"user","cwd":"\#(checkout)"}"#])
        defer {
            forget(tab)
            for item in [current, url] { try? FileManager.default.removeItem(at: item) }
        }
        tab.sessionJSONLPath = url.path
        tab.workingDirectoryPath = current.path

        AgentLauncher.launch(message: nil, task: task, tab: tab, resumeSessionID: "abc")

        #expect(try session(of: tab).startFailure == .untrustedDirectory(path: current.path))
    }

    @Test func aMessageHeldForTrustSurvivesItsFolderBeingDeleted() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let folder = try makeFolder()
        defer { forget(tab) }
        tab.workingDirectoryPath = folder.path
        AgentLauncher.launch(message: "Hello", task: task, tab: tab)
        #expect(try session(of: tab).startFailure == .untrustedDirectory(path: folder.path))
        try FileManager.default.removeItem(at: folder)

        AgentLauncher.relaunchHeadless(task: task, tab: tab)?.submit(blocks: [.text("World")])

        #expect(try session(of: tab).queuedMessages.map(\.plainText) == ["Hello", "World"])
    }

    @Test func trustingAFolderDeletedMeanwhileKeepsTheMessageOnce() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let folder = try makeFolder()
        defer { forget(tab) }
        tab.workingDirectoryPath = folder.path
        AgentLauncher.launch(message: "Hello", task: task, tab: tab)
        try FileManager.default.removeItem(at: folder)

        let held = try #require(UntrustedDirectoryStore.shared.refusedMessage(forTab: tab.id))
        AgentLauncher.relaunchHeadless(task: task, tab: tab, opening: held)

        #expect(try session(of: tab).queuedMessages.map(\.plainText) == ["Hello"])
    }

    /// The restored folder is untrusted, so the relaunch stops there instead
    /// of starting a real CLI.
    @Test func reconnectingAfterTheFolderIsRestoredUsesItAndKeepsTheMessage() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let folder = try makeFolder()
        try FileManager.default.removeItem(at: folder)
        defer {
            forget(tab)
            try? FileManager.default.removeItem(at: folder)
        }
        tab.workingDirectoryPath = folder.path
        AgentLauncher.launch(message: "Hello", task: task, tab: tab)
        #expect(try session(of: tab).startFailure == .missingDirectory(path: folder.path))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        AgentLauncher.relaunchHeadless(task: task, tab: tab)

        #expect(try session(of: tab).startFailure == .untrustedDirectory(path: folder.path))
        #expect(try session(of: tab).queuedMessages.map(\.plainText) == ["Hello"])
    }

    @Test func aMissingFolderStillReturnsRemovedHostMessages() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        defer { forget(tab) }

        AgentLauncher.launch(message: nil, task: task, tab: tab, resumeSessionID: "no-such-session-\(UUID())")

        #expect(try session(of: tab).onHostMessagesReturned != nil)
    }

    @Test func aRestartWithNoFolderLeavesTheSessionRunning() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        tab.agentSessionID = "no-such-session-\(UUID())"
        let running = AgentSessionManager.shared.session(for: tab.id, taskID: task.id, provider: .claudeCode, initialEffort: nil)
        defer { forget(tab) }

        #expect(!AgentLauncher.restartHeadless(task: task, tab: tab, isTrusted: { _ in true }))
        #expect(try session(of: tab) === running)
        #expect(!running.hasExited)
        #expect(try !session(of: tab).isRestarting)
    }

    @Test func onlyATabWithNoFolderLeftReportsItOnOpening() throws {
        let tab = makeTab()
        let folder = try makeFolder()
        let url = try writeTranscript([#"{"type":"user","cwd":"\#(folder.path)"}"#])
        defer { for item in [folder, url] { try? FileManager.default.removeItem(at: item) } }
        tab.agentSessionID = "abc"
        tab.sessionJSONLPath = url.path

        #expect(!AgentLauncher.hasNoFolderToResumeFrom(tab))
        try FileManager.default.removeItem(at: folder)
        #expect(AgentLauncher.hasNoFolderToResumeFrom(tab))
        tab.provider = .codex
        #expect(!AgentLauncher.hasNoFolderToResumeFrom(tab))
    }

    private func session(of tab: TaskTab) throws -> HeadlessSession {
        try #require(AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession)
    }

    private func forget(_ tab: TaskTab) {
        AgentSessionManager.shared.closeSession(for: tab.id)
        UntrustedDirectoryStore.shared.clear(tabID: tab.id)
    }

    @Test func reportedErrorTakesTheLastErrorLine() {
        let stderr = """
            /Users/me/.zshrc:bindkey:50: cannot bind to an empty key sequence
            Error: first
            Error: The worktree contains the directory this resume ran from.
            """

        #expect(AgentProcess.reportedError(in: stderr) == "The worktree contains the directory this resume ran from.")
    }

    @Test func stderrWithoutAnErrorLineReportsNothing() {
        #expect(AgentProcess.reportedError(in: "SessionEnd hook failed: Read-only file system") == nil)
        #expect(AgentProcess.reportedError(in: "Error:") == nil)
    }
}
