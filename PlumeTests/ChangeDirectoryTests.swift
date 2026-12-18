import Foundation
import Testing
@testable import Plume

/// `/cd`: parsing, the `set_cwd` request and its reply shapes as measured on
/// CLI 2.1.348, correlation through `HeadlessSession`, and what the command
/// does with each outcome — the tab's folder follows a move, a refusal puts
/// the typed text back with an error, and an untrusted folder asks first.
@MainActor
struct ChangeDirectoryTests {
    private func reply(_ requestID: String, _ payload: String) throws -> ControlResponse {
        let line = #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(requestID)","response":\#(payload)}}"#
        guard case .controlResponse(let response)? = StreamJSONDecoder.decode(line: line) else {
            Issue.record("expected a controlResponse")
            throw CancellationError()
        }
        return response
    }

    private func object(_ line: String) throws -> [String: JSONValue] {
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
        return try #require(value.objectValue)
    }

    private func lastLine(_ lines: [String]) throws -> [String: JSONValue] {
        let line = try #require(lines.last)
        return try object(line)
    }

    private func lastRequestID(_ lines: [String]) throws -> String {
        let id = try lastLine(lines)["request_id"]?.stringValue
        return try #require(id)
    }

    private func request(_ line: String?) throws -> [String: JSONValue] {
        let line = try #require(line)
        let request = try object(line)["request"]?.objectValue
        return try #require(request)
    }

    private func sessionCapturingLines() -> (HeadlessSession, () -> [String]) {
        let session = HeadlessSession(tabID: UUID(), taskID: UUID())
        var lines: [String] = []
        session.debugLineSink = { lines.append($0) }
        return (session, { lines })
    }

    private func makeTab() -> (WorkTask, TaskTab) {
        let task = WorkTask(title: "T", orderIndex: 0)
        let tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        task.tabs = [tab]
        tab.workingDirectoryPath = "/start"
        tab.agentSessionID = "session-1"
        return (task, tab)
    }

    // MARK: - Parsing

    @Test func parsesThePathAfterTheCommand() {
        #expect(PlumeSlashCommand.parse("/cd ../other") == .changeDirectory(path: "../other"))
        #expect(PlumeSlashCommand.parse("/cd ~/My Projects/app") == .changeDirectory(path: "~/My Projects/app"))
        #expect(PlumeSlashCommand.parse(#"/cd "/tmp/a b""#) == .changeDirectory(path: "/tmp/a b"))
        #expect(PlumeSlashCommand.parse(#"/cd /tmp/a\ b"#) == .changeDirectory(path: "/tmp/a b"))
    }

    @Test func aBareCommandParsesWithAnEmptyPath() {
        #expect(PlumeSlashCommand.parse("/cd") == .changeDirectory(path: ""))
    }

    @Test func multipleLinesAreAMessage() {
        #expect(PlumeSlashCommand.parse("/cd /tmp\nand more") == nil)
        #expect(PlumeSlashCommand.parse("/cdx /tmp") == nil)
    }

    // MARK: - Request and reply

    @Test func encodesThePathAsTyped() throws {
        let body = try request(StreamJSONEncoder.setWorkingDirectory(path: "~/x", trustedDirectory: nil, requestID: "c1"))

        #expect(body == ["subtype": .string("set_cwd"), "path": .string("~/x")])
    }

    @Test func acceptingTrustEchoesTheDirectory() throws {
        let body = try request(
            StreamJSONEncoder.setWorkingDirectory(path: "/private/tmp/x", trustedDirectory: "/private/tmp/x", requestID: "c1")
        )

        #expect(body["trust_accepted"] == .bool(true))
        #expect(body["trusted_directory"] == .string("/private/tmp/x"))
    }

    @Test func readsEveryReplyShape() throws {
        #expect(ChangeDirectoryOutcome(response: try reply("c", #"{"status":"ok","cwd":"/a/b","changed":true,"transcript_relocated":true}"#))
            == .moved(cwd: "/a/b"))
        #expect(ChangeDirectoryOutcome(response: try reply("c", #"{"status":"needs_trust","directory":"/private/tmp/x"}"#))
            == .needsTrust(directory: "/private/tmp/x"))
        #expect(ChangeDirectoryOutcome(response: try reply("c", #"{"status":"needs_trust","directory":"/r/wt","trust_root":"/r/main"}"#))
            == .needsTrust(directory: "/r/wt", trustRoot: "/r/main"))
        #expect(ChangeDirectoryOutcome(response: try reply("c", #"{"status":"rejected","reason":"not_found","message":"Couldn't find a directory at /nope."}"#))
            == .rejected(reason: "not_found", message: "Couldn't find a directory at /nope."))
        #expect(ChangeDirectoryOutcome(response: ControlResponse(
            requestID: "c", subtype: "error", payload: [:],
            errorMessage: "set_cwd: invalid request — path must be a non-empty string"
        )) == .failed("set_cwd: invalid request — path must be a non-empty string"))
    }

    @Test func anUnrecognizedReplyIsAFailure() throws {
        guard case .failed = ChangeDirectoryOutcome(response: try reply("c", #"{"status":"ok"}"#)) else {
            Issue.record("an ok with no cwd should fail")
            return
        }
        guard case .failed = ChangeDirectoryOutcome(response: try reply("c", #"{}"#)) else {
            Issue.record("a reply with no status should fail")
            return
        }
    }

    @Test func theReplyReachesItsRequestsCompletion() throws {
        let (session, lines) = sessionCapturingLines()
        var outcome: ChangeDirectoryOutcome?
        session.setWorkingDirectory("/a/b") { outcome = $0 }
        let id = try lastRequestID(lines())

        session.handle(.controlResponse(try reply("someone-else", #"{"status":"ok","cwd":"/x"}"#)))
        #expect(outcome == nil)
        session.handle(.controlResponse(try reply(id, #"{"status":"ok","cwd":"/a/b"}"#)))
        #expect(outcome == .moved(cwd: "/a/b"))
    }

    @Test func noProcessFailsAtOnce() {
        let session = HeadlessSession(tabID: UUID(), taskID: UUID())
        var outcome: ChangeDirectoryOutcome?
        session.setWorkingDirectory("/a/b") { outcome = $0 }

        #expect(outcome == .failed("claude is not running."))
    }

    @Test func stoppingFailsAMoveStillInFlight() {
        let (session, _) = sessionCapturingLines()
        var outcomes: [ChangeDirectoryOutcome] = []
        session.setWorkingDirectory("/a/b") { outcomes.append($0) }

        session.stop()

        #expect(outcomes == [.failed("claude exited before changing the folder.")])
    }

    // MARK: - The command

    @Test func aMoveSetsTheTabsFolderAndRecordsItForResume() throws {
        let (task, tab) = makeTab()
        let (session, lines) = sessionCapturingLines()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in session }

        command.run("../there", typed: "/cd ../there", tab: tab, task: task) { _ in }
        let id = try lastRequestID(lines())
        session.handle(.controlResponse(try reply(id, #"{"status":"ok","cwd":"/there","changed":true}"#)))

        #expect(TabDirectoryStore.shared.directory(for: tab) == "/there")
        #expect(tab.workingDirectoryPath == "/there")
        #expect(tab.movedDirectoryPath == "/there")
        #expect(tab.movedDirectorySessionID == "session-1")
        #expect(command.prompt == nil)
    }

    @Test func aBusySessionPutsTheTextBackAndSaysWhy() throws {
        let (task, tab) = makeTab()
        let (session, lines) = sessionCapturingLines()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in session }
        var restored: String?

        command.run("/there", typed: "/cd /there", tab: tab, task: task) { restored = $0 }
        let id = try lastRequestID(lines())
        session.handle(.controlResponse(try reply(id, #"{"status":"rejected","reason":"busy","message":"A turn is in progress."}"#)))

        #expect(restored == "/cd /there")
        #expect(command.prompt == .error(message: ChangeDirectoryCommand.busyMessage, draft: "/cd /there"))
        #expect(tab.workingDirectoryPath == "/start")
        command.draftChanged("/cd /there")
        #expect(command.prompt != nil)
        command.draftChanged("/cd /elsewhere")
        #expect(command.prompt == nil)
    }

    @Test func anotherRefusalShowsTheCLIsMessage() throws {
        let (task, tab) = makeTab()
        let (session, lines) = sessionCapturingLines()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in session }

        command.run("/nope", typed: "/cd /nope", tab: tab, task: task) { _ in }
        let id = try lastRequestID(lines())
        session.handle(.controlResponse(try reply(id, #"{"status":"rejected","reason":"not_found","message":"Couldn't find a directory at /nope."}"#)))

        #expect(command.prompt == .error(message: "Not a folder: /nope", draft: "/cd /nope"))
    }

    @Test func anUntrustedFolderAsksThenTrustsAndMoves() async throws {
        let (task, tab) = makeTab()
        let (session, lines) = sessionCapturingLines()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in session }
        var granted: [String] = []
        command.grantTrust = { granted.append($0); return nil }

        command.run("/tmp/x", typed: "/cd /tmp/x", tab: tab, task: task) { _ in }
        let first = try lastRequestID(lines())
        session.handle(.controlResponse(try reply(first, #"{"status":"needs_trust","directory":"/private/tmp/x"}"#)))
        #expect(command.prompt == .needsTrust(directory: "/private/tmp/x", isTrusting: false, failure: nil))

        command.trustAndMove()
        while lines().count < 2 { await Task.yield() }

        #expect(granted == ["/private/tmp/x"])
        let body = try request(lines().last)
        #expect(body["path"] == .string("/private/tmp/x"))
        #expect(body["trusted_directory"] == .string("/private/tmp/x"))
        let second = try lastRequestID(lines())
        session.handle(.controlResponse(try reply(second, #"{"status":"ok","cwd":"/private/tmp/x"}"#)))
        #expect(tab.workingDirectoryPath == "/private/tmp/x")
        #expect(command.prompt == nil)
    }

    @Test func cancelDoesNothingOnceTrustAndMoveIsUnderWay() async throws {
        let (task, tab) = makeTab()
        let (session, lines) = sessionCapturingLines()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in session }
        command.grantTrust = { _ in nil }

        command.run("/tmp/x", typed: "/cd /tmp/x", tab: tab, task: task) { _ in }
        let first = try lastRequestID(lines())
        session.handle(.controlResponse(try reply(first, #"{"status":"needs_trust","directory":"/private/tmp/x"}"#)))
        command.trustAndMove()
        command.cancel()
        while lines().count < 2 { await Task.yield() }
        command.cancel()
        session.handle(.controlResponse(try reply(try lastRequestID(lines()), #"{"status":"ok","cwd":"/private/tmp/x"}"#)))

        #expect(tab.workingDirectoryPath == "/private/tmp/x")
        #expect(tab.movedDirectorySessionID != nil)
        #expect(command.prompt == nil)
    }

    @Test func aFailedGrantStaysInTheQuestion() async throws {
        let (task, tab) = makeTab()
        let (session, lines) = sessionCapturingLines()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in session }
        command.grantTrust = { _ in .keptChanging }

        command.run("/tmp/x", typed: "/cd /tmp/x", tab: tab, task: task) { _ in }
        let id = try lastRequestID(lines())
        session.handle(.controlResponse(try reply(id, #"{"status":"needs_trust","directory":"/private/tmp/x"}"#)))
        command.trustAndMove()
        while case .needsTrust(_, true, _)? = command.prompt { await Task.yield() }

        #expect(command.prompt == .needsTrust(
            directory: "/private/tmp/x",
            isTrusting: false,
            failure: ClaudeTrustStore.GrantError.keptChanging.errorDescription
        ))
        #expect(lines().count == 1)
    }

    @Test func noConversationMovesOnlyTheTab() throws {
        let (task, tab) = makeTab()
        tab.agentSessionID = nil
        let base = FileManager.default.temporaryDirectory.appending(path: "cd-\(UUID().uuidString)")
        let target = base.appending(path: "target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        tab.workingDirectoryPath = base.path
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in nil }

        command.run("target", typed: "/cd target", tab: tab, task: task) { _ in }

        #expect(tab.workingDirectoryPath == target.path)
        #expect(tab.movedDirectoryPath == nil)

        var restored: String?
        command.run("missing", typed: "/cd missing", tab: tab, task: task) { restored = $0 }
        #expect(restored == "/cd missing")
        #expect(command.prompt == .error(message: "Not a folder: missing", draft: "/cd missing"))
        #expect(tab.workingDirectoryPath == target.path)
    }

    @Test func anEmptyPathAsksForOne() {
        let (task, tab) = makeTab()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in
            Issue.record("an empty path should never reach a session")
            return nil
        }

        command.run("", typed: "/cd", tab: tab, task: task) { _ in }

        #expect(command.prompt == .error(message: ChangeDirectoryCommand.emptyPathMessage, draft: "/cd"))
    }

    @Test func resolvesLikeTheCLI() {
        #expect(ChangeDirectoryCommand.resolvedPath("../b", relativeTo: "/x/a") == "/x/b")
        #expect(ChangeDirectoryCommand.resolvedPath("/abs/./c", relativeTo: "/x") == "/abs/c")
        #expect(ChangeDirectoryCommand.resolvedPath("~/p", relativeTo: "/x") == NSHomeDirectory() + "/p")
    }

    @Test func aSecondMoveWhileOneIsInFlightIsRefused() throws {
        let (task, tab) = makeTab()
        let (session, lines) = sessionCapturingLines()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in session }
        var restored: String?

        command.run("/a", typed: "/cd /a", tab: tab, task: task) { _ in }
        command.run("/b", typed: "/cd /b", tab: tab, task: task) { restored = $0 }

        #expect(lines().count == 1)
        #expect(restored == "/cd /b")
        #expect(command.prompt == .error(message: ChangeDirectoryCommand.alreadyMovingMessage, draft: "/cd /b"))

        let id = try lastRequestID(lines())
        session.handle(.controlResponse(try reply(id, #"{"status":"ok","cwd":"/a"}"#)))
        #expect(tab.workingDirectoryPath == "/a")
        #expect(tab.movedDirectoryPath == "/a")
    }

    @Test func aConversationThatCannotRestartFailsInsteadOfMovingOnlyTheTab() {
        let (task, tab) = makeTab()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in nil }

        command.run("/there", typed: "/cd /there", tab: tab, task: task) { _ in }

        #expect(command.prompt == .error(message: ChangeDirectoryCommand.restartFailedMessage, draft: "/cd /there"))
        #expect(tab.workingDirectoryPath == "/start")
    }

    @Test func aForkInheritsTheParentsMove() throws {
        let (_, parent) = makeTab()
        let moved = FileManager.default.temporaryDirectory.appending(path: "moved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: moved) }
        parent.recordMove(to: moved.path, sessionID: "session-1")
        let child = TaskTab(kind: .agent, orderIndex: 1, task: nil)
        child.workingDirectoryPath = "/start"

        child.inheritMove(from: parent, parentSessionID: "session-1", forkSessionID: "fork-1")

        #expect(AgentLauncher.claudeLaunchDirectory(for: child, resumeSessionID: "session-1") == moved.path)
        #expect(AgentLauncher.claudeLaunchDirectory(for: child, resumeSessionID: "fork-1") == moved.path)
    }

    @Test func aForksNewConversationKeepsNoInheritedMove() throws {
        let (_, parent) = makeTab()
        let moved = FileManager.default.temporaryDirectory.appending(path: "moved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: moved) }
        parent.recordMove(to: moved.path, sessionID: "session-1")
        let child = TaskTab(kind: .agent, orderIndex: 1, task: nil)
        child.inheritMove(from: parent, parentSessionID: "session-1", forkSessionID: "fork-1")

        #expect(child.movedDirectory(forSession: "after-clear") == nil)
    }

    // MARK: - Resume

    @Test func aResumeOfTheMovedSessionRunsFromTheFolderMovedTo() throws {
        let (_, tab) = makeTab()
        let moved = FileManager.default.temporaryDirectory.appending(path: "moved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: moved) }
        let transcript = FileManager.default.temporaryDirectory.appending(path: "resume-\(UUID().uuidString).jsonl")
        try #"{"type":"user","cwd":"/start"}"#.write(to: transcript, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: transcript) }
        tab.sessionJSONLPath = transcript.path
        tab.recordMove(to: moved.path, sessionID: "session-1")

        #expect(AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: "session-1") == moved.path)
        #expect(AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: "another") == "/start")
    }

    @Test func aMovedToFolderThatIsGoneFallsBackToTheTranscript() throws {
        let (_, tab) = makeTab()
        let transcript = FileManager.default.temporaryDirectory.appending(path: "resume-\(UUID().uuidString).jsonl")
        try #"{"type":"user","cwd":"/start"}"#.write(to: transcript, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: transcript) }
        tab.sessionJSONLPath = transcript.path
        tab.recordMove(to: "/no/such/folder-\(UUID())", sessionID: "session-1")

        #expect(AgentLauncher.claudeLaunchDirectory(for: tab, resumeSessionID: "session-1") == "/start")
    }

    // MARK: - Repository

    private func makeRepository(branch: String) throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appending(path: "plume-cd-\(UUID().uuidString)").resolvingSymlinksInPath().path
        try FileManager.default.createDirectory(atPath: "\(path)/sub", withIntermediateDirectories: true)
        try GitRunner.run(["init", "-b", branch], in: path)
        try GitRunner.run(["config", "user.email", "test@example.com"], in: path)
        try GitRunner.run(["config", "user.name", "Test"], in: path)
        try GitRunner.run(["config", "commit.gpgsign", "false"], in: path)
        try GitRunner.run(["commit", "--allow-empty", "-m", "init"], in: path)
        return path
    }

    @Test func aMoveIntoAnotherRepositoryTakesItsRepositoryAndBranch() async throws {
        let start = try makeRepository(branch: "main")
        let other = try makeRepository(branch: "feature")
        defer {
            try? FileManager.default.removeItem(atPath: start)
            try? FileManager.default.removeItem(atPath: other)
        }

        let checkout = await TaskTab.checkoutAfterMove(from: start, to: "\(other)/sub", repoPath: start)

        #expect(checkout == MovedCheckout(repoPath: other, branchName: "feature"))
    }

    @Test func aMoveWithinTheCheckoutKeepsTheWorkspace() async throws {
        let start = try makeRepository(branch: "main")
        defer { try? FileManager.default.removeItem(atPath: start) }

        #expect(await TaskTab.checkoutAfterMove(from: start, to: "\(start)/sub", repoPath: start) == nil)
    }

    @Test func aMoveToASiblingWorktreeTakesItsBranch() async throws {
        let repository = try makeRepository(branch: "main")
        let worktree = repository + "-wt"
        try GitRunner.run(["worktree", "add", "-b", "plume/made", worktree], in: repository)
        defer {
            try? FileManager.default.removeItem(atPath: repository)
            try? FileManager.default.removeItem(atPath: worktree)
        }

        let checkout = await TaskTab.checkoutAfterMove(from: worktree, to: repository, repoPath: repository)

        #expect(checkout == MovedCheckout(repoPath: repository, branchName: "main"))
    }

    @Test func aMoveOutOfGitClearsTheRepositoryAndBranch() async throws {
        let start = try makeRepository(branch: "main")
        let plain = FileManager.default.temporaryDirectory.appending(path: "plume-cd-plain-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: start)
            try? FileManager.default.removeItem(atPath: plain)
        }

        let checkout = await TaskTab.checkoutAfterMove(from: start, to: plain, repoPath: start)

        #expect(checkout == MovedCheckout(repoPath: nil, branchName: nil))
    }

    @Test func adoptingACheckoutMakesTheWorkspaceAPlainFolder() {
        let (_, tab) = makeTab()
        tab.workspace = TabWorkspace(kind: .worktree, directory: "/start", repoPath: "/start", branchName: "main")

        tab.adopt(MovedCheckout(repoPath: "/other", branchName: "feature"))

        #expect(tab.workspace == TabWorkspace(kind: .directory, directory: "/start", repoPath: "/other", branchName: "feature"))
    }

    // MARK: - Worktree trust

    @Test func aWorktreesTrustIsGrantedOnItsMainCheckout() async throws {
        let (task, tab) = makeTab()
        let (session, lines) = sessionCapturingLines()
        let command = ChangeDirectoryCommand()
        command.resolveSession = { _, _ in session }
        var granted: [String] = []
        command.grantTrust = { granted.append($0); return nil }

        command.run("/r/wt", typed: "/cd /r/wt", tab: tab, task: task) { _ in }
        session.handle(.controlResponse(try reply(
            try lastRequestID(lines()),
            #"{"status":"needs_trust","directory":"/r/wt","trust_root":"/r/main"}"#
        )))
        #expect(command.trustTarget == "/r/main")

        command.trustAndMove()
        while lines().count < 2 { await Task.yield() }

        #expect(granted == ["/r/main"])
        #expect(try request(lines().last)["trusted_directory"] == .string("/r/wt"))
    }
}
