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

    private func runningSession(for tab: TaskTab) throws -> HeadlessSession {
        let task = try #require(tab.task)
        return try #require(AgentSessionManager.shared.session(
            for: tab.id, taskID: task.id, provider: .claudeCode, initialEffort: nil
        ) as? HeadlessSession)
    }

    @Test func aRestartWithNoFolderLeavesTheSessionRunning() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        tab.agentSessionID = "no-such-session-\(UUID())"
        let running = try runningSession(for: tab)
        defer { forget(tab) }

        let result = AgentLauncher.restartHeadless(
            task: task, tab: tab, isTrusted: { _ in true }, isCLIAvailable: { true }
        )

        #expect(result == .refused(.missingFolder(path: worktree)))
        #expect(try session(of: tab) === running)
        #expect(!running.hasExited)
        #expect(!running.isRestarting)
    }

    @Test(arguments: [true, false])
    func refreshingWithNoFolderKeepsTheSessionAndSaysWhy(hasConversation: Bool) throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        if hasConversation { tab.agentSessionID = "no-such-session-\(UUID())" }
        let running = try runningSession(for: tab)
        running.requeue([QueuedMessage(parts: [.user([.text("waiting")])])])
        defer { forget(tab) }

        AgentLauncher.refresh(task: task, tab: tab)

        #expect(try session(of: tab) === running)
        #expect(!running.hasExited)
        #expect(running.queue.count == 1)
        #expect(running.restartRefusal == .missingFolder(path: worktree))
        #expect(running.restartRefusal?.message.contains(worktree) == true)
    }

    @Test func refreshingInAnUntrustedFolderKeepsTheSessionAndSaysWhy() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let folder = try makeFolder()
        tab.agentSessionID = "no-such-session-\(UUID())"
        tab.workingDirectoryPath = folder.path
        let running = try runningSession(for: tab)
        defer {
            forget(tab)
            try? FileManager.default.removeItem(at: folder)
        }

        AgentLauncher.refresh(task: task, tab: tab)

        #expect(try session(of: tab) === running)
        #expect(!running.hasExited)
        #expect(running.restartRefusal == .untrustedFolder(path: folder.path))
    }

    @Test func aRefusedRestartNowKeepsTheSideQuestionAndSaysWhy() throws {
        let tab = makeTab()
        tab.agentSessionID = "no-such-session-\(UUID())"
        let running = try runningSession(for: tab)
        running.debugLineSink = { _ in }
        defer { forget(tab) }
        running.askSideQuestion("Why?")
        running.restartWhenIdle { false }
        #expect(AdditionalDirectoryStore.canRestartNow(running))

        AdditionalDirectoryStore.restartNow(tab)

        #expect(running.restartBlockers == [.sideQuestion])
        #expect(running.restartRefusal == .missingFolder(path: worktree))
    }

    @Test func aMissingCLIRefusesTheRestart() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let folder = try makeFolder()
        tab.agentSessionID = "no-such-session-\(UUID())"
        tab.workingDirectoryPath = folder.path
        let running = try runningSession(for: tab)
        defer {
            forget(tab)
            try? FileManager.default.removeItem(at: folder)
        }

        let result = AgentLauncher.restartHeadless(
            task: task, tab: tab, isTrusted: { _ in true }, isCLIAvailable: { false }
        )

        #expect(result == .refused(.missingCLI))
        #expect(!running.isRestarting)
        #expect(HeadlessRestart.Refusal.missingCLI.message.hasSuffix("Claude Code isn't on PATH."))
    }

    @Test func aMissingCLIRefusalForgetsTheCachedMiss() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let folder = try makeFolder()
        let tool = folder.appending(path: "tool").path
        tab.agentSessionID = "no-such-session-\(UUID())"
        tab.workingDirectoryPath = folder.path
        _ = try runningSession(for: tab)
        defer {
            forget(tab)
            try? FileManager.default.removeItem(at: folder)
        }
        #expect(!ClaudeCLILocator.isAvailable(commandName: tool))
        #expect(FileManager.default.createFile(
            atPath: tool, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755]
        ))

        _ = AgentLauncher.restartHeadless(
            task: task, tab: tab, isTrusted: { _ in true }, isCLIAvailable: { false }
        )

        #expect(ClaudeCLILocator.isAvailable(commandName: tool))
    }

    @Test func anExitClearsTheRestartRefusal() throws {
        let tab = makeTab()
        let running = try runningSession(for: tab)
        defer { forget(tab) }
        running.refuseRestart(.missingCLI)

        running.debugExit(status: 1, errorLine: "boom")

        #expect(running.restartRefusal == nil)
        #expect(running.lastError == "boom")
    }

    @Test(arguments: [TaskStatus.done, .interruptedByRestart])
    func openingWithNoFolderLeavesTheStatusUntilSomethingIsAskedFor(status: TaskStatus) throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        tab.agentSessionID = "no-such-session-\(UUID())"
        StatusEngine.shared.setStatus(status, taskID: task.id, tabID: tab.id, notifiable: false)
        defer {
            forget(tab)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
        }

        AgentLauncher.launch(
            message: nil, task: task, tab: tab, resumeSessionID: tab.agentSessionID, isOpening: true
        )

        #expect(try session(of: tab).startFailure == .missingDirectory(path: worktree))
        #expect(StatusEngine.shared.ownStatus(forTab: tab.id) == status)

        AgentLauncher.relaunchHeadless(task: task, tab: tab)

        #expect(StatusEngine.shared.ownStatus(forTab: tab.id) == .error)
    }

    @Test func sendingAfterOpeningWithNoFolderMarksTheError() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        tab.agentSessionID = "no-such-session-\(UUID())"
        defer {
            forget(tab)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
        }
        AgentLauncher.launch(
            message: nil, task: task, tab: tab, resumeSessionID: tab.agentSessionID, isOpening: true
        )

        try session(of: tab).submit(blocks: [.text("hello")])

        #expect(StatusEngine.shared.ownStatus(forTab: tab.id) == .error)
    }

    /// The empty home and bare PATH keep the login shell from finding `claude`.
    @Test func aProcessThatStartsClearsAFailedLaunchsError() throws {
        let home = try makeFolder()
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine)
        defer {
            session.stop()
            try? FileManager.default.removeItem(at: home)
        }
        session.failToLaunch(failure: .missingDirectory(path: worktree))
        #expect(engine.ownStatus(forTab: session.tabID) == .error)

        #expect(session.start(
            workingDirectory: home.path, permissionMode: nil, resumeSessionID: nil, settingsPath: nil,
            environment: ["HOME": home.path, "ZDOTDIR": home.path, "PATH": "/usr/bin:/bin"]
        ))

        #expect(engine.ownStatus(forTab: session.tabID) == .awaitingReply)
    }

    @Test func refreshingAnExitedSessionRelaunchesIt() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        tab.agentSessionID = "no-such-session-\(UUID())"
        let exited = try runningSession(for: tab)
        exited.failToLaunch(reason: "boom")
        defer { forget(tab) }

        AgentLauncher.refresh(task: task, tab: tab)

        #expect(try session(of: tab) !== exited)
        #expect(try session(of: tab).startFailure == .missingDirectory(path: worktree))
    }

    @Test func sendingWithNoFolderKeepsNamingItWhileTheMessageWaits() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        tab.agentSessionID = "no-such-session-\(UUID())"
        defer { forget(tab) }
        AgentLauncher.launch(message: nil, task: task, tab: tab, resumeSessionID: tab.agentSessionID)

        AgentLauncher.relaunchHeadless(task: task, tab: tab)?.submit(blocks: [.text("Hello")])

        let failed = try session(of: tab)
        #expect(failed.lastError == ChatStartFailure.missingDirectory(path: worktree).detail)
        #expect(failed.queuedMessages.map(\.plainText) == ["Hello"])
    }

    /// The untrusted folder stands in for a launch that starts, which would
    /// need a real CLI: it closes the failed session the same way.
    @Test func reconnectingAfterAMissingFolderKeepsTheCutOffTurnsMarker() async throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let folder = try makeFolder()
        try FileManager.default.removeItem(at: folder)
        tab.workingDirectoryPath = folder.path
        tab.agentSessionID = "no-such-session-\(UUID())"
        defer {
            forget(tab)
            try? FileManager.default.removeItem(at: folder)
        }
        let since = Date(timeIntervalSince1970: 1_797_335_400)
        TurnInFlightMarkers.shared.record(since, tabID: tab.id)
        AgentLauncher.launch(message: nil, task: task, tab: tab, resumeSessionID: tab.agentSessionID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        AgentLauncher.relaunchHeadless(task: task, tab: tab)

        #expect(try session(of: tab).startFailure == .untrustedDirectory(path: folder.path))
        #expect(await TurnInFlightMarkers.shared.start(tabID: tab.id) == since)

        AgentSessionManager.shared.closeSession(for: tab.id)
        #expect(await TurnInFlightMarkers.shared.start(tabID: tab.id) == nil)
    }

    /// The restored folder is untrusted, which shows Continue relaunched
    /// without starting a real CLI.
    @Test func continuingAfterARelaunchWithNoFolderTriesAgainAndKeepsTheContinue() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        let folder = try makeFolder()
        try FileManager.default.removeItem(at: folder)
        tab.workingDirectoryPath = folder.path
        tab.agentSessionID = "no-such-session-\(UUID())"
        defer {
            forget(tab)
            try? FileManager.default.removeItem(at: folder)
        }
        let cutOff = try runningSession(for: tab)
        cutOff.failToLaunch(reason: "boom")
        cutOff.turnRecovery.autoContinuesStoppedReplies = { false }
        cutOff.turnRecovery.show(.stoppedEarly(.exitedMidTurn), error: "boom")
        AgentLauncher.relaunchHeadless(task: task, tab: tab)
        let failed = try session(of: tab)
        #expect(failed.startFailure == .missingDirectory(path: folder.path))
        #expect(failed.turnRecovery.reason == .stoppedEarly(.exitedMidTurn))
        #expect(failed.turnRecovery.autoContinueTask == nil)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        failed.turnRecovery.continueNow()

        #expect(try session(of: tab).startFailure == .untrustedDirectory(path: folder.path))
        #expect(try session(of: tab).queue.map(\.isRecoveryContinue) == [true])
    }

    @Test func aForkWithNoFolderOffersNoReconnect() throws {
        let tab = makeTab()
        let task = try #require(tab.task)
        defer { forget(tab) }

        AgentLauncher.launch(
            blocks: [], task: task, tab: tab, resumeSessionID: "no-such-session-\(UUID())",
            fork: HeadlessCommand.Fork(newSessionID: "fork", cutAfterMessageUUID: nil)
        )

        let failure = try #require(try session(of: tab).startFailure)
        #expect(failure.remedy == .closeTab)
        #expect(failure.replacesInheritedHistory)
        #expect(failure.detail?.contains(worktree) == true)
    }

    @Test func onlyATabWithNoFolderLeftReportsItOnOpening() async throws {
        let tab = makeTab()
        let folder = try makeFolder()
        let url = try writeTranscript([#"{"type":"user","cwd":"\#(folder.path)"}"#])
        defer { for item in [folder, url] { try? FileManager.default.removeItem(at: item) } }
        tab.agentSessionID = "abc"
        tab.sessionJSONLPath = url.path

        #expect(await !AgentLauncher.hasNoFolderToResumeFrom(tab))
        try FileManager.default.removeItem(at: folder)
        #expect(await AgentLauncher.hasNoFolderToResumeFrom(tab))
        tab.provider = .codex
        #expect(await !AgentLauncher.hasNoFolderToResumeFrom(tab))
    }

    @Test func theOpeningCheckReadsTheTranscriptOffTheMainThread() async {
        let tab = makeTab()
        tab.agentSessionID = "abc"

        let readOffMain = await AgentLauncher.hasNoFolderToResumeFrom(tab) { _ in
            Thread.isMainThread ? nil : "/no-such-folder"
        }

        #expect(readOffMain)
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
