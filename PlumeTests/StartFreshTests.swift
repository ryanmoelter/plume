import Testing
import Foundation
import SwiftData
@testable import Plume

/// `TaskStore.startFresh` is what both Start Fresh confirmation dialogs call.
/// It does not touch the live process — a headless session already running
/// keeps talking to the old conversation regardless — so this only covers
/// the bookkeeping: the resume link, the watches, and the title.
@MainActor
struct StartFreshTests {
    private func context() throws -> ModelContext {
        ModelContext(try ModelContainer(
        for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
        configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
    }

    /// The shared stores outlive any one test, and Swift Testing runs suites
    /// in parallel in one process, so cleanup is scoped to this test's tab.
    private func forgetSharedState(of tab: TaskTab) {
        TitleStore.shared.forget(tabID: tab.id)
        AgentTitleMonitor.shared.stopWatching(tabID: tab.id)
        TranscriptStore.shared.stopWatching(tabID: tab.id)
    }

    @Test func startingFreshDropsTheResumeLinkAndTheTitle() throws {
        let context = try context()
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        defer { forgetSharedState(of: tab) }
        tab.agentSessionID = "session-abc"
        tab.sessionJSONLPath = "/tmp/session-abc.jsonl"
        tab.title = "Old conversation"
        tab.titleSource = .reply
        TitleStore.shared.setTitle("Old conversation", forTab: tab.id, source: .reply)

        TaskStore.startFresh(tab)

        #expect(tab.agentSessionID == nil)
        #expect(tab.sessionJSONLPath == nil)
        #expect(TitleStore.shared.title(forTab: tab.id) == nil)
        #expect(TitleStore.shared.source(forTab: tab.id) == nil)
    }

    /// Only Antigravity's history has no copy outside Plume.
    @Test func theDialogSaysWhatHappensToTheOldConversation() {
        let name = AppIdentity.displayName
        for provider in [AgentProviderKind.claudeCode, .codex] {
            #expect(StartFreshDialogModifier.message(for: provider)
                == "This discards \(name)'s link to the previous conversation. The transcript stays on disk, but \(name) won't be able to resume it.")
        }
        #expect(StartFreshDialogModifier.message(for: .antigravity)
            == "This deletes \(name)'s saved copy of the previous conversation. It can't be recovered, so copy anything you need first. Antigravity may still have its own copy.")
    }

    /// A fresh conversation follows the new-session setting again, whatever
    /// the old one's Remote Control was.
    @Test(arguments: [false, true])
    func startingFreshClearsTheRemoteControlIntent(withLiveSession: Bool) throws {
        let context = try context()
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        defer { forgetSharedState(of: tab) }
        tab.agentSessionID = "session-abc"
        tab.remoteControlIntent = .off
        tab.remoteControlName = "laptop"
        if withLiveSession { _ = AgentSessionManager.shared.session(for: tab.id, taskID: task.id) }
        defer { if withLiveSession { AgentSessionManager.shared.closeSession(for: tab.id) } }

        TaskStore.startFresh(tab)

        #expect(tab.remoteControlIntent == nil)
        #expect(tab.remoteControlName == nil)
    }

    /// Unlike `startFresh`, this closes the registered session first, so the
    /// tab really starts over.
    @Test func startingANewChatDropsTheDeadSessionAndKeepsWhatWasTyped() throws {
        let context = try context()
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        defer { forgetSharedState(of: tab) }
        tab.agentSessionID = "session-abc"
        tab.sessionJSONLPath = "/tmp/session-abc.jsonl"
        let session = try #require(
            AgentSessionManager.shared.session(for: tab.id, taskID: task.id) as? HeadlessSession
        )
        defer { AgentSessionManager.shared.closeSession(for: tab.id) }
        let image = ChatImage(mediaType: "image/png", base64: "abc")
        session.submit(blocks: [.text("still here"), .image(image)])
        let drafts = DraftStore(file: nil)

        TaskStore.startNewChat(tab, drafts: drafts)

        #expect(AgentSessionManager.shared.existingSession(for: tab.id) == nil)
        #expect(tab.agentSessionID == nil)
        #expect(tab.sessionJSONLPath == nil)
        #expect(drafts.draft(forTab: tab.id) == "still here")
        #expect(drafts.attachments(forTab: tab.id) == [image])
    }

    /// A tab whose registered session takes lines and has no process.
    private func missingChat() throws -> (ModelContext, TaskTab, HeadlessSession) {
        let context = try context()
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        let session = try #require(
            AgentSessionManager.shared.session(for: tab.id, taskID: task.id) as? HeadlessSession
        )
        session.debugLineSink = { _ in }
        return (context, tab, session)
    }

    private func close(_ tab: TaskTab) {
        AgentSessionManager.shared.closeSession(for: tab.id)
        PendingFirstMessageStore.shared.forget(tabID: tab.id)
        forgetSharedState(of: tab)
    }

    private func failResume(_ session: HeadlessSession) throws {
        let line = #"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: 1111"]}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: line)))
        session.debugExit(status: 1, errorLine: nil)
    }

    @Test func aNewChatRestoresSentMessagesBeforeTheDraft() throws {
        let (context, tab, session) = try missingChat()
        defer { close(tab); _ = context }
        session.submit(blocks: [.text("first")])
        try failResume(session)
        let drafts = DraftStore(file: nil)
        drafts.setDraft("half typed", forTab: tab.id)

        TaskStore.startNewChat(tab, drafts: drafts)

        #expect(drafts.draft(forTab: tab.id) == "first\n\nhalf typed")
    }

    /// The first message's row is the pending message, which holds no images.
    @Test func aNewChatRestoresTheFirstMessageOnceWithItsImage() throws {
        let (context, tab, session) = try missingChat()
        defer { close(tab); _ = context }
        let image = ChatImage(mediaType: "image/png", base64: "abc")
        PendingFirstMessageStore.shared.set(OptimisticFirstMessage(text: "look"), forTab: tab.id)
        session.submit(blocks: [.text("look"), .image(image)])
        try failResume(session)
        let drafts = DraftStore(file: nil)

        TaskStore.startNewChat(tab, drafts: drafts)

        #expect(drafts.draft(forTab: tab.id) == "look")
        #expect(drafts.attachments(forTab: tab.id) == [image])
    }

    @Test func aNewChatNeverLeavesProseInCommandMode() throws {
        let (context, tab, session) = try missingChat()
        defer { close(tab); _ = context }
        session.submit(blocks: [.text("!important: read this")])
        try failResume(session)
        let drafts = DraftStore(file: nil)
        drafts.setCommandMode(true, forTab: tab.id)
        drafts.setDraft("rm -rf build", forTab: tab.id)

        TaskStore.startNewChat(tab, drafts: drafts)

        #expect(!drafts.isCommandMode(forTab: tab.id))
        #expect(drafts.draft(forTab: tab.id) == "\\!important: read this\n\n!rm -rf build")
    }

    @Test func aNewChatLeavesACommandOnItsOwnAsOne() throws {
        let (context, tab, _) = try missingChat()
        defer { close(tab); _ = context }
        let drafts = DraftStore(file: nil)
        drafts.setCommandMode(true, forTab: tab.id)
        drafts.setDraft("ls", forTab: tab.id)

        TaskStore.startNewChat(tab, drafts: drafts)

        #expect(drafts.isCommandMode(forTab: tab.id))
        #expect(drafts.draft(forTab: tab.id) == "ls")
    }

    @Test func aNewChatLeavesOutOtherAgentsMessagesAndReportsTheClose() throws {
        let (context, tab, session) = try missingChat()
        defer { close(tab); _ = context }
        session.submit(blocks: [.text("mine")])
        let note = ChildSessionWakePolicy.Note(childID: nil, text: "from another agent", kind: .fromOutside)
        session.submit(.init(parts: [.host(HostMessage(notes: [note]))]))
        let drafts = DraftStore(file: nil)
        var hadSessionWhenReported = false

        TaskStore.startNewChat(tab, drafts: drafts) { closing in
            hadSessionWhenReported = AgentSessionManager.shared.existingSession(for: closing.id) != nil
        }

        #expect(drafts.draft(forTab: tab.id) == "mine")
        #expect(hadSessionWhenReported)
    }

    @Test func aNewChatRestoresACommandSentToAMissingChatAsOne() throws {
        let (context, tab, session) = try missingChat()
        defer { close(tab); _ = context }
        let result = CommandModeResult(command: "ls -l", stdout: "a\nb", stderr: "", exitCode: 0)
        session.submit(blocks: [.text(result.transcriptText)])
        try failResume(session)
        let drafts = DraftStore(file: nil)

        TaskStore.startNewChat(tab, drafts: drafts)

        #expect(drafts.isCommandMode(forTab: tab.id))
        #expect(drafts.draft(forTab: tab.id) == "ls -l")
    }

    @Test func aNewChatKeepsProseStartingWithAnExclamationMarkOutOfCommandMode() throws {
        let (context, tab, session) = try missingChat()
        defer { close(tab); _ = context }
        session.submit(blocks: [.text("!important")])
        try failResume(session)
        let drafts = DraftStore(file: nil)

        TaskStore.startNewChat(tab, drafts: drafts)

        #expect(!drafts.isCommandMode(forTab: tab.id))
        #expect(drafts.draft(forTab: tab.id) == "\\!important")
    }

    @Test func aReplacedSessionNoLongerWritesTheIntent() throws {
        let context = try context()
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        defer { forgetSharedState(of: tab) }
        let session = try #require(
            AgentSessionManager.shared.session(for: tab.id, taskID: task.id) as? HeadlessSession
        )
        defer { AgentSessionManager.shared.closeSession(for: tab.id) }
        session.onRemoteControlIntentChanged = { [weak tab] intent, _ in tab?.remoteControlIntent = intent }

        TaskStore.startFresh(tab)
        session.setRemoteControl(enabled: true)

        #expect(tab.remoteControlIntent == nil)
    }

    /// Without nilling `sessionJSONLPath`, a resume picker choosing the same
    /// session Start Fresh discarded would assign the identical path it
    /// already had, which SwiftUI's `.onChange` reads as no change at all —
    /// the watch it exists to re-register would never fire.
    @Test func nillingTheTranscriptPathMakesAResumeOfTheSameSessionARealChange() throws {
        let context = try context()
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        defer { forgetSharedState(of: tab) }
        let path = "/tmp/session-abc.jsonl"
        tab.agentSessionID = "session-abc"
        tab.sessionJSONLPath = path

        TaskStore.startFresh(tab)
        let pathBeforeResume = tab.sessionJSONLPath
        tab.sessionJSONLPath = path

        #expect(pathBeforeResume == nil)
        #expect(pathBeforeResume != tab.sessionJSONLPath)
    }

    /// `HeadlessSession` spawns no process until `start(...)` runs, so
    /// `AgentSessionManager.session(for:)` alone is enough to stand in for
    /// a live session here without a real `claude` process.
    @Test func startingFreshWithALiveSessionOnlyDropsTheResumeLink() throws {
        let context = try context()
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        defer { forgetSharedState(of: tab) }
        tab.agentSessionID = "session-abc"
        tab.sessionJSONLPath = "/tmp/session-abc.jsonl"
        tab.title = "Old conversation"
        tab.titleSource = .reply
        TitleStore.shared.setTitle("Old conversation", forTab: tab.id, source: .reply)
        _ = AgentSessionManager.shared.session(for: tab.id, taskID: task.id)
        defer { AgentSessionManager.shared.closeSession(for: tab.id) }

        TaskStore.startFresh(tab)

        #expect(tab.agentSessionID == nil)
        #expect(tab.sessionJSONLPath == "/tmp/session-abc.jsonl")
        #expect(TitleStore.shared.title(forTab: tab.id) == "Old conversation")
        #expect(TitleStore.shared.source(forTab: tab.id) == .reply)
    }

    /// The live-session path leaves the old title in place, so what stops it
    /// outranking the next conversation after a relaunch is the seed.
    @Test func aTabStartedFreshRestoresNoTitleSource() throws {
        let context = try context()
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        tab.agentSessionID = "session-abc"
        tab.titleSource = .reply
        _ = AgentSessionManager.shared.session(for: tab.id, taskID: task.id)
        defer { AgentSessionManager.shared.closeSession(for: tab.id) }

        TaskStore.startFresh(tab)

        #expect(tab.titleSource == .reply)
        #expect(tab.restorableTitleSource == nil)
    }
}
