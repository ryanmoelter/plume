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
            let session = AgentSessionManager.shared.session(for: tab.id, taskID: task.id) as! HeadlessSession
            session.debugLineSink = { _ in }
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

    // MARK: - Send Now on a held first message

    @Test(arguments: [AgentProviderKind.claudeCode, .codex, .antigravity])
    func sendNowKeepsAHeldFirstMessageTheFirst(provider: AgentProviderKind) throws {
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
}
