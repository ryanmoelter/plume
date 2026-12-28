import Foundation
import Testing
@testable import Plume

/// A message sent to a chat that can't start stays in its session's queue,
/// whole and in order, until the chat starts. It goes back in the composer
/// only when no session can hold it.
@MainActor
struct HeldMessageTests {
    private static let image = ChatImage(mediaType: "image/png", base64: "abc")
    private static let missingCLI = ClaudePreflight(isTrusted: { _ in true }, isCLIAvailable: { false })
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

    private func session(of tab: TaskTab) throws -> HeadlessSession {
        try #require(AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession)
    }

    private func makeSession() -> HeadlessSession {
        let session = HeadlessSession(
            tabID: UUID(), taskID: UUID(), statusEngine: StatusEngine(backgroundTasks: BackgroundTaskTracker())
        )
        session.queuedMessageDelivery = { .endOfTurn }
        session.debugLineSink = { _ in }
        return session
    }

    /// A started session in `tab`, wired as a launch wires it, that writes to
    /// no process.
    private func startedSession(in tab: TaskTab, launch: ClaudeLaunch = ClaudeLaunch()) -> HeadlessSession {
        let session = AgentSessionManager.shared.session(for: tab.id, taskID: UUID()) as! HeadlessSession
        session.queuedMessageDelivery = { .endOfTurn }
        session.debugLineSink = { _ in }
        session.launch = launch
        AgentLauncher.returnUserMessages(of: session, to: tab)
        return session
    }

    /// `init`, which the CLI reports as the conversation begins.
    private func begin(_ session: HeadlessSession) throws {
        let line = #"{"type":"system","subtype":"init","session_id":"s1","cwd":"/tmp","tools":[],"model":"m","permissionMode":"default"}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: line)))
    }

    private func brief(_ text: String = "wire") -> HostMessage {
        HostMessage(display: [.text("shown")], wire: [.text(text)], origin: .fromParent(text: "shown"))
    }

    // MARK: - Launches refused before a process starts

    @Test func aMissingCLIKeepsTheMessageWithItsImage() throws {
        try withTab { (task, tab) throws in
            let message: [UserContentBlock] = [.text("Hello"), .image(Self.image)]

            AgentLauncher.launch(blocks: message, task: task, tab: tab, preflight: Self.missingCLI)

            #expect(try session(of: tab).startFailure?.remedy == .installCLI)
            #expect(try session(of: tab).queuedMessages == [message])
        }
    }

    @Test func anUntrustedFolderKeepsTheMessageUnsent() throws {
        try withTab { (task, tab) throws in
            AgentLauncher.launch(blocks: [.text("Hello")], task: task, tab: tab, preflight: Self.untrusted)

            let held = try session(of: tab)
            #expect(held.neverLaunched)
            #expect(held.queuedMessages.map(\.plainText) == ["Hello"])
        }
    }

    /// The CLI is missing once the folder is trusted, which stands in for a
    /// launch that starts: both get past the trust check the same way.
    @Test func trustingTheFolderElsewhereThenSendingAgainKeepsBothInOrder() throws {
        try withTab { (task, tab) throws in
            AgentLauncher.launch(blocks: [.text("First")], task: task, tab: tab, preflight: Self.untrusted)

            AgentLauncher.relaunchHeadless(task: task, tab: tab, preflight: Self.missingCLI)?
                .submit(blocks: [.text("Second")])

            #expect(UntrustedDirectoryStore.shared.path(forTab: tab.id) == nil)
            #expect(try session(of: tab).queuedMessages.map(\.plainText) == ["First", "Second"])
        }
    }

    @Test(arguments: [true, false])
    func tryAgainKeepsEveryQueuedMessage(isTrusted: Bool) throws {
        try withTab { (task, tab) throws in
            let preflight = isTrusted ? Self.missingCLI : Self.untrusted
            AgentLauncher.launch(blocks: [.text("First")], task: task, tab: tab, preflight: preflight)
            try session(of: tab).submit(text: "Second")

            for _ in 0..<2 { AgentLauncher.retryFailedStart(task: task, tab: tab, preflight: preflight) }

            #expect(try session(of: tab).queuedMessages.map(\.plainText) == ["First", "Second"])
        }
    }

    @Test func tryAgainWithNothingToSendReturnsToTheEmptyState() throws {
        try withTab { (task, tab) throws in
            AgentLauncher.launch(blocks: [], task: task, tab: tab, preflight: Self.untrusted)

            AgentLauncher.retryFailedStart(task: task, tab: tab, preflight: Self.untrusted)

            #expect(AgentSessionManager.shared.existingSession(for: tab.id) == nil)
            #expect(UntrustedDirectoryStore.shared.path(forTab: tab.id) == nil)
        }
    }

    @Test func aCodexConversationOpenElsewhereKeepsTheMessage() throws {
        try withTab { (task, tab) throws in
            tab.provider = .codex
            let threadID = "held-\(UUID().uuidString)", owner = UUID()
            _ = AgentSessionManager.shared.session(for: owner, taskID: UUID(), provider: .codex)
            defer { AgentSessionManager.shared.closeSession(for: owner) }
            #expect(AgentSessionManager.shared.claimCodexThread(threadID, for: owner))

            AgentLauncher.launch(message: "Hello", task: task, tab: tab, resumeSessionID: threadID)

            let held = try #require(AgentSessionManager.shared.existingSession(for: tab.id))
            #expect(held.hasExited)
            #expect(held.queuedMessages.map(\.plainText) == ["Hello"])
        }
    }

    // MARK: - Back to the composer

    @Test func aTabWithNoFolderReturnsTheMessageAheadOfTheDraft() throws {
        try withTab { (task, tab) throws in
            tab.workingDirectoryPath = nil
            PendingFirstMessageStore.shared.set(OptimisticFirstMessage(text: "Hello"), forTab: tab.id)
            DraftStore.shared.setDraft("typed since", forTab: tab.id)

            AgentLauncher.launch(blocks: [.text("Hello"), .image(Self.image)], task: task, tab: tab)

            #expect(DraftStore.shared.draft(forTab: tab.id) == "Hello\n\ntyped since")
            #expect(DraftStore.shared.attachments(forTab: tab.id) == [Self.image])
            #expect(PendingFirstMessageStore.shared.message(forTab: tab.id) == nil)
        }
    }

    @Test func changingTheProviderReturnsTheHeldMessageAheadOfTheDraft() throws {
        try withTab { (task, tab) throws in
            PendingFirstMessageStore.shared.set(OptimisticFirstMessage(text: "Hello"), forTab: tab.id)
            AgentLauncher.launch(blocks: [.text("Hello"), .image(Self.image)], task: task, tab: tab, preflight: Self.missingCLI)
            DraftStore.shared.setDraft("typed since", forTab: tab.id)

            let failed = try session(of: tab)
            let settings = ComposerSettings(session: failed, tab: tab, defaults: .resolved(task: task))
            #expect(settings.setProvider(.codex))

            #expect(DraftStore.shared.draft(forTab: tab.id) == "Hello\n\ntyped since")
            #expect(DraftStore.shared.attachments(forTab: tab.id) == [Self.image])
            #expect(AgentSessionManager.shared.existingSession(for: tab.id) == nil)
        }
    }

    @Test func changingTheProviderReturnsAMessageOnlyTheOldOneHeld() throws {
        try withTab { (task, tab) throws in
            let session = startedSession(in: tab)
            session.onUserMessagesReturned = nil
            session.submit(blocks: [.text("Hello"), .image(Self.image)])
            session.debugAnswerInitialize()
            session.debugExit(status: 1, errorLine: "boom")
            #expect(session.queuedMessages.isEmpty)

            let settings = ComposerSettings(session: session, tab: tab, defaults: .resolved(task: task))
            #expect(settings.setProvider(.codex))

            #expect(DraftStore.shared.draft(forTab: tab.id) == "Hello")
            #expect(DraftStore.shared.attachments(forTab: tab.id) == [Self.image])
        }
    }

    @Test func aRelaunchThatMakesNoSessionReturnsTheNewMessageAfterTheQueue() throws {
        try withTab { (task, tab) throws in
            AgentLauncher.launch(blocks: [.text("First")], task: task, tab: tab, preflight: Self.missingCLI)
            tab.workingDirectoryPath = nil

            let resumed = AgentLauncher.relaunchHeadless(task: task, tab: tab, returning: [.text("Second"), .image(Self.image)])

            #expect(resumed == nil)
            #expect(DraftStore.shared.draft(forTab: tab.id) == "First\n\nSecond")
            #expect(DraftStore.shared.attachments(forTab: tab.id) == [Self.image])
        }
    }

    @Test func tryAgainReturnsAMessageLeftOnlyUnanswered() throws {
        try withTab { (task, tab) throws in
            let session = startedSession(in: tab)
            session.onUserMessagesReturned = nil
            session.submit(text: "Hello")
            session.debugAnswerInitialize()
            session.debugExit(status: 1, errorLine: "boom")

            AgentLauncher.retryFailedStart(task: task, tab: tab, preflight: Self.missingCLI)

            #expect(DraftStore.shared.draft(forTab: tab.id) == "Hello")
        }
    }

    // MARK: - A process that exits while starting

    @Test(arguments: [Int32(1), 0])
    func aMessageTheCLIMayHaveReadGoesBackToTheComposer(status: Int32) throws {
        try withTab { (task, tab) throws in
            let session = startedSession(in: tab)
            session.submit(blocks: [.text("Hello"), .image(Self.image)])
            session.debugAnswerInitialize()
            DraftStore.shared.setDraft("typed since", forTab: tab.id)

            session.debugExit(status: status, errorLine: status == 0 ? nil : "boom")

            #expect(session.startFailure != nil)
            #expect(session.queuedMessages.isEmpty)
            #expect(session.unansweredMessages.isEmpty)
            #expect(DraftStore.shared.draft(forTab: tab.id) == "Hello\n\ntyped since")
            #expect(DraftStore.shared.attachments(forTab: tab.id) == [Self.image])
            // Kept so the chat shows the failure beside the composer.
            #expect(PendingFirstMessageStore.shared.message(forTab: tab.id)?.isBlank == true)

            let relaunched = AgentLauncher.relaunchHeadless(task: task, tab: tab, preflight: Self.missingCLI)
            #expect(relaunched?.queuedMessages.isEmpty == true)
            #expect(DraftStore.shared.draft(forTab: tab.id) == "Hello\n\ntyped since")
        }
    }

    /// The user's words leave the turn before its preamble finds a place.
    @Test(arguments: [true, false])
    func thePreambleOfAReturnedMessageWaitsForTheNextOne(carriesHost: Bool) throws {
        try withTab { (_, tab) throws in
            let session = startedSession(in: tab)
            let preamble = HostMessage(display: [.text("note")], wire: [.text("held note")], origin: .preamble(.init()))
            session.userMessagePreamble = { preamble }
            var returned: [HostMessage] = []
            session.onHostMessagesReturned = { messages, _ in returned += messages }
            let brief = brief()
            session.submit(QueuedMessage(parts: [.user([.text("Hello")])] + (carriesHost ? [.host(brief)] : [])))
            session.debugAnswerInitialize()

            session.debugExit(status: 1, errorLine: "boom")

            #expect(DraftStore.shared.draft(forTab: tab.id) == "Hello")
            #expect(session.queue.flatMap(\.parts) == (carriesHost ? [.host(brief)] : []))
            #expect(returned.isEmpty)

            let relaunched = makeSession()
            var lines: [String] = []
            relaunched.debugLineSink = { lines.append($0) }
            relaunched.inherit(from: session)
            relaunched.submit(text: "Again")
            #expect(lines.last?.contains("held note") == true && lines.last?.contains("Again") == true)
        }
    }

    @Test func aConversationThatStartedKeepsItsMessageWhereItIs() throws {
        try withTab { (_, tab) throws in
            let session = startedSession(in: tab)
            session.submit(text: "Hello")
            try begin(session)

            session.debugExit(status: 1, errorLine: "boom")

            #expect(session.unansweredMessages == [[.text("Hello")]])
            #expect(session.queuedMessages.isEmpty)
            #expect(DraftStore.shared.draft(forTab: tab.id).isEmpty)
        }
    }

    @Test func aMessageStoppedBeforeTheExitGoesBackToTheComposer() throws {
        try withTab { (_, tab) throws in
            let session = startedSession(in: tab)
            session.submit(text: "Stopped")
            session.submit(text: "Queued")
            session.interrupt()

            session.debugExit(status: 1, errorLine: "boom")

            #expect(session.queuedMessages.map(\.plainText) == ["Queued"])
            #expect(DraftStore.shared.draft(forTab: tab.id) == "Stopped")
        }
    }

    @Test func aRetryStartsTheSessionThatNeverBegan() throws {
        try withTab { (task, tab) throws in
            tab.agentSessionID = "new-id"
            let session = startedSession(in: tab, launch: ClaudeLaunch(sessionID: "new-id"))
            let brief = brief()
            session.submit(QueuedMessage(parts: [.host(brief)], opensChat: true))
            session.debugExit(status: 1, errorLine: "boom")

            for _ in 0..<2 { AgentLauncher.retryFailedStart(task: task, tab: tab, preflight: Self.missingCLI) }

            let retried = try self.session(of: tab)
            #expect(retried.launch?.sessionID == "new-id")
            #expect(retried.launch?.resumeSessionID == nil)
            #expect(retried.queue.flatMap(\.parts.hosts) == [brief])
        }
    }

    @Test(arguments: [Int32(1), 0])
    func aRetryForksAgain(status: Int32) throws {
        try withTab { (task, tab) throws in
            tab.agentSessionID = "fork-id"
            let fork = HeadlessCommand.Fork(newSessionID: "fork-id", cutAfterMessageUUID: "cut")
            let session = startedSession(in: tab, launch: ClaudeLaunch(resumeSessionID: "parent-id", fork: fork))
            session.debugMarkAsFork(cut: "cut")
            session.submit(text: "Hello")
            session.debugExit(status: status, errorLine: status == 0 ? nil : "boom")

            AgentLauncher.relaunchHeadless(task: task, tab: tab, preflight: Self.missingCLI)

            let retried = try self.session(of: tab)
            #expect(retried.launch?.resumeSessionID == "parent-id")
            #expect(retried.launch?.fork == fork)
            #expect(retried.queuedMessages.map(\.plainText) == ["Hello"])
        }
    }

    @Test func aRetryResumesASessionThatLeftATranscript() throws {
        try withTab { (task, tab) throws in
            let transcript = URL(filePath: try #require(tab.workingDirectoryPath)).appending(path: "new-id.jsonl")
            try Data("{}".utf8).write(to: transcript)
            tab.agentSessionID = "new-id"
            tab.sessionJSONLPath = transcript.path
            let session = startedSession(in: tab, launch: ClaudeLaunch(sessionID: "new-id"))
            session.debugExit(status: 1, errorLine: "boom")

            AgentLauncher.relaunchHeadless(task: task, tab: tab, preflight: Self.missingCLI)

            let retried = try self.session(of: tab)
            #expect(retried.launch?.resumeSessionID == "new-id")
            #expect(retried.launch?.sessionID == nil)
        }
    }

    @Test func theTitleIsAskedForAgainAfterARetry() throws {
        let earlier = makeSession(), retried = makeSession()
        var asked: [String] = []
        for session in [earlier, retried] {
            session.titleContextProvider = { _ in (.headless, nil) }
            session.debugLineSink = { if $0.contains("generate_session_title") { asked.append($0) } }
        }
        earlier.submit(text: "Hello")
        #expect(asked.count == 1)
        earlier.debugExit(status: 1, errorLine: "boom")

        retried.inherit(from: earlier)
        earlier.queue.forEach { retried.submit($0) }

        #expect(asked.count == 2)
    }

    /// The continue finishes work the parent asked for, so its parent has to
    /// hear about it however many processes it takes.
    @Test func aContinueStillReportsToTheParentAfterAnExitWhileStarting() throws {
        let brief = brief()
        let cutOff = makeSession(), unread = makeSession(), resumed = makeSession()
        cutOff.submit(QueuedMessage(parts: [.host(brief)]))
        try begin(cutOff)
        cutOff.debugExit(status: 1, errorLine: "boom")
        unread.inherit(from: cutOff)
        let prompt: [UserContentBlock] = [.text(TurnRecovery.stoppedEarlyPrompt)]
        unread.submit(QueuedMessage(parts: [.user(prompt)], isRecoveryContinue: true))
        unread.debugExit(status: 1, errorLine: "boom")

        var outcomes: [AgentTurnOutcome] = []
        resumed.onTurnFinished = { outcomes.append($0) }
        resumed.inherit(from: unread)
        unread.queue.forEach { resumed.submit($0) }
        let result = #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#
        resumed.handle(try #require(StreamJSONDecoder.decode(line: result)))

        #expect(outcomes.map(\.isParentDriven) == [true])
    }

    @Test(arguments: [Int32(127), 0])
    func anExitBeforeTheCLIStartsKeepsTheMessage(status: Int32) throws {
        let session = makeSession()
        let message: [UserContentBlock] = [.text("First"), .image(Self.image)]
        session.submit(blocks: message)
        session.submit(text: "Second")

        session.debugExit(status: status, errorLine: status == 0 ? nil : "zsh: command not found: claude")

        #expect(session.queuedMessages == [message, [.text("Second")]])
        #expect(session.unansweredMessages.isEmpty)
        #expect(session.startFailure != nil)
        #expect(session.lastError != nil)
    }

    @Test func anExitAfterTheCLIStartsNeverSendsTheMessageAgain() {
        let session = makeSession()
        session.submit(text: "First")
        session.debugAnswerInitialize()

        session.debugExit(status: 1, errorLine: "boom")

        #expect(session.queuedMessages.isEmpty)
        #expect(session.unansweredMessages == [[.text("First")]])
    }

    @Test func aMessageAnEarlierProcessMayHaveReadIsNotSentAgain() {
        let earlier = makeSession()
        earlier.submit(text: "Read")
        earlier.debugAnswerInitialize()
        earlier.debugExit(status: 1, errorLine: "boom")
        let resumed = makeSession()
        resumed.inherit(from: earlier)
        resumed.submit(text: "Unread")

        resumed.debugExit(status: 1, errorLine: "boom")

        #expect(resumed.queuedMessages.map(\.plainText) == ["Unread"])
        #expect(resumed.unansweredMessages == [[.text("Read")]])
    }

    @Test func aHostMessageAndItsPreambleSurviveAnExitWhileStarting() {
        let session = makeSession()
        let brief = brief()
        session.submit(QueuedMessage(parts: [.host(brief)]))

        session.debugExit(status: 1, errorLine: "boom")

        #expect(session.queue.flatMap(\.parts.hosts) == [brief])
    }

    /// `init` never came, so continuing would run without the brief.
    @Test(arguments: [Int32(1), 0])
    func aBriefTheCLIMayHaveReadWaitsForARetry(status: Int32) throws {
        try withTab { (task, tab) throws in
            tab.agentSessionID = "new-id"
            let session = startedSession(in: tab, launch: ClaudeLaunch(sessionID: "new-id"))
            session.turnRecovery.autoContinuesStoppedReplies = { true }
            let brief = brief()
            session.submit(QueuedMessage(parts: [.host(brief)], opensChat: true))
            session.debugAnswerInitialize()

            session.debugExit(status: status, errorLine: status == 0 ? nil : "boom")

            #expect(session.queue.map(\.parts) == [[.host(brief)]])
            #expect(session.queue.first?.opensChat == true)
            #expect(session.startFailure != nil)
            #expect(session.turnRecovery.reason == nil)
            #expect(session.turnRecovery.autoContinueAt == nil)

            AgentLauncher.retryFailedStart(task: task, tab: tab, preflight: Self.missingCLI)
            let retried = try self.session(of: tab)
            #expect(retried.launch?.sessionID == "new-id")
            #expect(retried.queue.flatMap(\.parts.hosts) == [brief])
        }
    }

    @Test func aBriefMergedWithTheUsersTextIsHeldWithoutIt() throws {
        try withTab { (_, tab) throws in
            let session = startedSession(in: tab)
            let brief = brief()
            session.submit(QueuedMessage(parts: [.host(brief), .user([.text("mine")])]))
            session.debugAnswerInitialize()

            session.debugExit(status: 1, errorLine: "boom")

            #expect(session.queue.map(\.parts) == [[.host(brief)]])
            #expect(DraftStore.shared.draft(forTab: tab.id) == "mine")
        }
    }

    /// `afterToolCall` writes the second message while the first is unread.
    @Test(arguments: [true, false])
    func twoMessagesWrittenBeforeTheConversationBeganStayTogether(hasPrinted: Bool) throws {
        try withTab { (_, tab) throws in
            let session = startedSession(in: tab)
            session.queuedMessageDelivery = { .afterToolCall }
            session.submit(text: "First")
            session.submit(text: "Second")
            #expect(session.deliveringMessages.count == 1)
            if hasPrinted { session.debugAnswerInitialize() }

            session.debugExit(status: 1, errorLine: "boom")

            #expect(session.queuedMessages.map(\.plainText) == (hasPrinted ? [] : ["First", "Second"]))
            #expect(DraftStore.shared.draft(forTab: tab.id) == (hasPrinted ? "First\n\nSecond" : ""))
        }
    }

    @Test func aMessageTheModelAlreadyHasGoesBackToTheComposer() throws {
        try withTab { (_, tab) throws in
            let session = startedSession(in: tab)
            session.queuedMessageDelivery = { .afterToolCall }
            var requests: [String] = []
            session.debugLineSink = { requests.append($0) }
            session.submit(text: "First")
            try begin(session)
            session.submit(blocks: [.text("Second"), .image(Self.image)])
            session.submit(text: "Third")
            session.withdrawDeliveringMessage(id: try #require(session.deliveringMessages.first?.id))
            let request = try JSONDecoder().decode(JSONValue.self, from: Data(try #require(requests.last).utf8))
            let id = try #require(request["request_id"]?.stringValue)
            let refusal = #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":{"cancelled":false}}}"#
            session.handle(try #require(StreamJSONDecoder.decode(line: refusal)))
            #expect(session.deliveringMessages.map(\.state) == [.absorbed, .delivering])

            session.debugExit(status: 1, errorLine: "boom")

            #expect(session.queuedMessages.map(\.plainText) == ["Third"])
            #expect(DraftStore.shared.draft(forTab: tab.id) == "Second")
            #expect(DraftStore.shared.attachments(forTab: tab.id) == [Self.image])
            #expect(session.unansweredMessages == [[.text("First")]])
        }
    }

    @Test func aRelaunchThatStartsSendsEachHeldMessageOnce() throws {
        let failed = makeSession(), relaunched = makeSession()
        var sent: [String] = []
        relaunched.debugLineSink = { sent.append($0) }
        failed.submit(QueuedMessage(parts: [.user([.text("First")])], opensChat: true))
        failed.submit(text: "Second")
        failed.debugExit(status: 1, errorLine: "boom")

        AgentLauncher.hand(failed.queue, to: relaunched)
        let finished = #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#
        for _ in 0..<3 { relaunched.handle(try #require(StreamJSONDecoder.decode(line: finished))) }

        let written = sent.filter { $0.contains(#""type":"user""#) }
        #expect(written.count == 2)
        #expect(written.first?.contains("First") == true)
        #expect(written.last?.contains("Second") == true)
        #expect(relaunched.queuedMessages.isEmpty)
    }

    // MARK: - A failed fork

    private func failedFork(in tab: TaskTab, sending message: QueuedMessage?) -> HeadlessSession {
        let session = startedSession(in: tab)
        session.debugMarkAsFork(cut: nil)
        if let message { session.submit(message) }
        session.debugAnswerInitialize()
        session.debugExit(status: 1, errorLine: "boom")
        return session
    }

    @Test func aFailedForkWithABriefKeepsItsRetry() throws {
        try withTab { (_, tab) throws in
            let fork = failedFork(in: tab, sending: QueuedMessage(parts: [.host(brief())], opensChat: true))
            #expect(fork.startFailure?.replacesInheritedHistory == true)
            #expect(fork.keepsFailedFork)
        }
    }

    @Test func clearingAReturnedMessageKeepsTheFailedFork() throws {
        try withTab { (_, tab) throws in
            let fork = failedFork(in: tab, sending: QueuedMessage(parts: [.user([.text("Hello")])]))
            #expect(DraftStore.shared.draft(forTab: tab.id) == "Hello")
            DraftStore.shared.setDraft("", forTab: tab.id)
            #expect(fork.keepsFailedFork)
        }
    }

    @Test func aFailedForkFollowsTheDraftItFailedOver() throws {
        try withTab { (_, tab) throws in
            #expect(!failedFork(in: tab, sending: nil).keepsFailedFork)
            AgentSessionManager.shared.closeSession(for: tab.id)
            DraftStore.shared.setDraft("typed", forTab: tab.id)
            let fork = failedFork(in: tab, sending: nil)
            DraftStore.shared.setDraft("", forTab: tab.id)
            #expect(fork.keepsFailedFork)
        }
    }

    @Test func aRefusedCutRelaunchesOnlyWhatIsStillQueued() throws {
        try withTab { (task, tab) throws in
            let session = startedSession(in: tab)
            session.debugMarkAsFork(cut: "gone")
            session.submit(QueuedMessage(parts: [.host(brief())], opensChat: true))
            session.debugExit(status: 1, errorLine: "boom")
            session.debugLineSink = nil
            session.removeQueuedMessage(at: 0)
            session.submit(text: "instead")

            AgentLauncher.relaunchForkWithoutCut(
                task: task, tab: tab, resumeSessionID: "parent", newSessionID: "fork"
            )

            #expect(try self.session(of: tab).queuedMessages.map(\.plainText) == ["instead"])
        }
    }

    // MARK: - Settings changed while a message is held

    @Test func aRetryLaunchesWithTheTabsCurrentSettings() throws {
        try withTab { (task, tab) throws in
            AgentLauncher.launch(blocks: [.text("Hello")], task: task, tab: tab, sessionID: "new-id", preflight: Self.missingCLI)
            let settings = ComposerSettings(session: try session(of: tab), tab: tab, defaults: .resolved(task: task))
            settings.setEffort(.high)
            settings.setModel(.opus)
            settings.setPermissionMode(.plan)
            #expect(try session(of: tab).queuedMessages.map(\.plainText) == ["Hello"])

            AgentLauncher.retryFailedStart(task: task, tab: tab, preflight: Self.missingCLI)

            #expect(try session(of: tab).effort == .high)
            #expect(tab.model == .opus)
            #expect(tab.permissionMode == .plan)
            #expect(try session(of: tab).queuedMessages.map(\.plainText) == ["Hello"])
        }
    }

    /// Sent while idle, or behind a message, before the process exits.
    @Test(arguments: [true, false], [true, false])
    func aSettingsCommandIsNeverHeldOrReturned(hasPrinted: Bool, isBehindAMessage: Bool) throws {
        try withTab { (_, tab) throws in
            let session = startedSession(in: tab)
            if isBehindAMessage { session.submit(text: "Hello") }
            session.setEffort(.high)
            if hasPrinted { session.debugAnswerInitialize() }

            session.debugExit(status: 1, errorLine: "boom")

            let isReturned = hasPrinted && isBehindAMessage
            #expect(session.queuedMessages.map(\.plainText) == (isBehindAMessage && !hasPrinted ? ["Hello"] : []))
            #expect(DraftStore.shared.draft(forTab: tab.id) == (isReturned ? "Hello" : ""))
            #expect(session.unansweredMessages.isEmpty)
        }
    }

    @Test func sendNowLeavesASettingsCommandToRunAlone() throws {
        let session = makeSession()
        session.submit(text: "First")
        session.setEffort(.high)
        session.submit(text: "Second")

        session.sendNow(appending: [])

        #expect(session.deliveringMessages.map(\.blocks.plainText) == ["Second"])
        #expect(session.queuedMessages.map(\.plainText) == ["/effort high"])
    }

    // MARK: - Send Now on a held first message

    @Test(arguments: [AgentProviderKind.claudeCode, .codex, .antigravity])
    func sendNowKeepsAHeldFirstMessageTheFirst(provider: AgentProviderKind) throws {
        let (acp, codex) = (ACPClient.debugClientFactory, CodexAppServerClient.debugClientFactory)
        defer {
            ACPClient.debugClientFactory = acp
            CodexAppServerClient.debugClientFactory = codex
        }
        ACPClient.debugClientFactory = { ACPClient { _ in true } }
        CodexAppServerClient.debugClientFactory = { CodexAppServerClient { _ in true } }
        try withTab { (task, tab) throws in
            tab.provider = provider
            let held = AgentSessionManager.shared.session(for: tab.id, taskID: task.id, provider: provider)
            let opening = QueuedMessage(parts: [.user([.text("Hello")])], opensChat: true)
            if let claude = held as? HeadlessSession { claude.failToLaunch(reason: "boom"); claude.requeue([opening]) }
            if let codex = held as? CodexSession { codex.submit(opening) }
            if let antigravity = held as? AntigravitySession { antigravity.requeue([opening]) }
            #expect(held.holdsOpeningMessage)

            AgentLauncher.sendNowAfterExit(held, appending: [], task: task, tab: tab, preflight: Self.missingCLI)

            let relaunched = try #require(AgentSessionManager.shared.existingSession(for: tab.id))
            #expect(relaunched !== held)
            #expect(relaunched.queuedMessages.map(\.plainText) == ["Hello"])
            #expect(relaunched.holdsOpeningMessage)
        }
    }

    // MARK: - Switching to the terminal

    @Test func switchingToTheTerminalSavesHeldMessagesInTheDraft() throws {
        try withTab { (task, tab) throws in
            PendingFirstMessageStore.shared.set(OptimisticFirstMessage(text: "First"), forTab: tab.id)
            AgentLauncher.launch(
                blocks: [.text("First"), .image(Self.image)], task: task, tab: tab, preflight: Self.missingCLI
            )
            try session(of: tab).submit(text: "Second")
            DraftStore.shared.setDraft("typed since", forTab: tab.id)

            AgentLauncher.saveUnsentMessages(of: tab)

            #expect(DraftStore.shared.draft(forTab: tab.id) == "First\n\nSecond\n\ntyped since")
            #expect(DraftStore.shared.attachments(forTab: tab.id) == [Self.image])
            #expect(PendingFirstMessageStore.shared.message(forTab: tab.id) == nil)
        }
    }

    @Test func aConversationLosesOnlyWhatItHasNotReadByClosing() throws {
        let session = makeSession()
        session.queuedMessageDelivery = { .afterToolCall }
        session.submit(text: "Read")
        #expect(session.messagesLostByClosing == [[.text("Read")]])
        try begin(session)
        session.submit(text: "Unread")
        session.queuedMessageDelivery = { .endOfTurn }
        session.submit(text: "Queued")
        session.setEffort(.high)

        #expect(session.messagesLostByClosing == [[.text("Unread")], [.text("Queued")]])
    }

    // MARK: - What the chat shows

    private func shown(_ pending: OptimisticFirstMessage?, by session: HeadlessSession) -> [ChatMessage.Role] {
        OptimisticChatReconciler.messages(transcript: [], pending: pending?.heldBack(by: session)).map(\.role)
    }

    @Test func aHeldFirstMessageShowsOnlyInTheQueueUntilItIsSent() throws {
        try withTab { (task, tab) throws in
            let pending = OptimisticFirstMessage(text: "Hello")
            AgentLauncher.launch(blocks: [.text("Hello")], task: task, tab: tab, preflight: Self.missingCLI)

            let held = try session(of: tab)
            #expect(shown(pending, by: held) == [.notice])
            #expect(shown(pending, by: makeSession()) == [.user])
        }
    }

    /// The row holds the brief as the CLI reads it and the queue what the
    /// parent wrote, so their texts differ.
    @Test func aHeldBriefShowsOnlyInTheQueue() {
        let session = makeSession()
        let brief = brief()
        session.submit(QueuedMessage(parts: [.host(brief)], opensChat: true))
        session.debugExit(status: 1, errorLine: "boom")

        #expect(shown(OptimisticFirstMessage(text: "wire"), by: session) == [.notice])
    }

    @Test func aFailedForkNamesTheForkInTheBanner() {
        #expect(ChatStartFailure.forkRefusal(error: "boom").bannerText(for: "boom")
            == "This conversation couldn't be forked. boom")
        #expect(ChatStartFailure.exitedUnread.bannerText(for: "boom") == "boom")
    }

    @Test func theNoticeCountsWhatTheUserWrote() {
        let mine = QueuedMessage(parts: [.user([.text("mine")])])
        let agents = QueuedMessage(parts: [.host(HostMessage(display: [.text("a")], wire: [.text("a")], origin: nil))])
        let continuing = QueuedMessage(parts: [.user([.text("Continue")])], isRecoveryContinue: true)

        #expect(ChatStartFailure.heldNotice(for: []) == nil)
        #expect(ChatStartFailure.heldNotice(for: [continuing]) == nil)
        #expect(ChatStartFailure.heldNotice(for: [mine, agents, continuing])
            == "Your message hasn't been sent. It sends when this chat starts.")
        #expect(ChatStartFailure.heldNotice(for: [mine, mine, agents])
            == "Your 2 messages haven't been sent. They send when this chat starts.")
        #expect(ChatStartFailure.heldNotice(for: [agents])
            == "A queued message is waiting. It sends when this chat starts.")
        #expect(ChatStartFailure.heldNotice(for: [agents, agents])
            == "2 queued messages are waiting. They send when this chat starts.")
    }

    @Test func theNoticeSaysWhatStartNewChatReturns() {
        let mine = QueuedMessage(parts: [.user([.text("mine")])])
        let agents = QueuedMessage(parts: [.host(HostMessage(display: [.text("a")], wire: [.text("a")], origin: nil))])

        #expect(ChatStartFailure.heldNotice(for: [mine, agents], offersNewChat: true)
            == "Your message hasn't been sent. It sends if this chat reopens. Start New Chat puts it back in the composer.")
        #expect(ChatStartFailure.heldNotice(for: [mine, mine], offersNewChat: true)
            == "Your 2 messages haven't been sent. They send if this chat reopens. Start New Chat puts them back in the composer.")
        #expect(ChatStartFailure.heldNotice(for: [agents], offersNewChat: true)
            == "A queued message is waiting. It sends if this chat reopens.")
        #expect(ChatStartFailure.heldNotice(for: [agents, agents], offersNewChat: true)
            == "2 queued messages are waiting. They send if this chat reopens.")
    }

    @Test func takingAHeldFirstMessageBackLeavesOnlyTheFailure() throws {
        try withTab { (task, tab) throws in
            AgentLauncher.launch(blocks: [.text("Hello")], task: task, tab: tab, preflight: Self.missingCLI)
            let held = try session(of: tab)
            PendingFirstMessageStore.shared.set(
                OptimisticFirstMessage(text: "Hello", failure: held.startFailure), forTab: tab.id
            )

            held.removeQueuedMessage(at: 0)

            #expect(shown(PendingFirstMessageStore.shared.message(forTab: tab.id), by: held) == [.notice])
            #expect(TaskStore.unsentContent(of: tab).text.isEmpty)
        }
    }

    // MARK: - Quitting

    @Test func quittingSavesHeldMessagesAheadOfTheDraft() throws {
        try withTab { (task, tab) throws in
            AgentLauncher.launch(
                blocks: [.text("First"), .image(Self.image)], task: task, tab: tab, preflight: Self.missingCLI
            )
            try session(of: tab).submit(text: "Second")
            DraftStore.shared.setDraft("typed since", forTab: tab.id)

            AgentSessionManager.shared.moveHeldMessagesToDrafts()

            #expect(DraftStore.shared.draft(forTab: tab.id) == "First\n\nSecond\n\ntyped since")
            #expect(DraftStore.shared.attachments(forTab: tab.id) == [Self.image])
        }
    }

    /// Only a start that failed holds its queue for the draft.
    @Test(arguments: [true, false])
    func quittingLeavesTheQueueOfAConversationAlone(exits: Bool) throws {
        try withTab { (_, tab) throws in
            let session = startedSession(in: tab)
            session.submit(text: "First")
            session.submit(text: "Second")
            try begin(session)
            if exits { session.debugExit(status: 1, errorLine: "boom") }

            AgentSessionManager.shared.moveHeldMessagesToDrafts()

            #expect(session.queuedMessages.map(\.plainText) == ["Second"])
            #expect(DraftStore.shared.draft(forTab: tab.id).isEmpty)
        }
    }
}
