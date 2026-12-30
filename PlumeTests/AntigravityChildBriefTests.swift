import Foundation
import Testing
@testable import Plume

@MainActor
struct AntigravityChildBriefTests {
    private static let brief = ChildSessionFormats.firstMessage(
        prompt: "Implement the fix",
        background: "Parent session context that must not linger below replies.",
        notesFolder: "/tmp/notes"
    )

    @Test func openingPreviewMatchesProviderTranscriptShape() {
        #expect(
            ChildSessionCoordinator.openingPreview(for: .antigravity, prompt: "Implement the fix", brief: Self.brief)
                == "Implement the fix"
        )
        #expect(
            ChildSessionCoordinator.openingPreview(for: .claudeCode, prompt: "Implement the fix", brief: Self.brief)
                == Self.brief
        )
        #expect(
            ChildSessionCoordinator.openingPreview(for: .codex, prompt: "Implement the fix", brief: Self.brief)
                == Self.brief
        )
    }

    @Test func antigravityOpeningTurnRetiresPendingFirstMessage() async throws {
        let store = AntigravityItemStore()
        let catalogStore = AntigravityCatalogStore()
        let session = AntigravitySession(
            tabID: UUID(),
            taskID: UUID(),
            client: FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .default)),
            itemStore: store,
            catalogStore: catalogStore
        )
        defer {
            session.stop()
            PendingFirstMessageStore.shared.forget(tabID: session.tabID)
            store.forget(tabID: session.tabID)
            catalogStore.forget(tabID: session.tabID)
            StatusEngine.shared.forget(tabID: session.tabID, taskID: session.taskID)
            TabDirectoryStore.shared.forget(tabID: session.tabID)
            TitleStore.shared.beginNewConversation(forTab: session.tabID)
        }

        let prompt = "Implement the fix"
        PendingFirstMessageStore.shared.set(
            OptimisticFirstMessage(text: ChildSessionCoordinator.openingPreview(for: .antigravity, prompt: prompt, brief: Self.brief)),
            forTab: session.tabID
        )
        let opening = HostMessage(
            display: [UserContentBlock.text(prompt)].normalized,
            wire: [UserContentBlock.text(Self.brief)].normalized,
            origin: .fromParent(text: prompt)
        )
        session.start(workingDirectory: "/tmp/ag-child-brief")
        HostMessageDelivery.submit([opening], to: session, opensChat: true)

        await waitForObservedCondition { session.isReady && !session.isWorking && store.holdsMessages(forTab: session.tabID) }
        let transcript = try #require(store.transcript(forTab: session.tabID)?.messages)
        let pending = PendingFirstMessageStore.shared.message(forTab: session.tabID)

        #expect(pending == nil)
        let rendered = OptimisticChatReconciler.messages(transcript: transcript, pending: pending)
        let userMessages = rendered.filter { $0.role == .user }
        #expect(userMessages.map(\.prose) == [prompt])
        #expect(!rendered.contains { $0.id == OptimisticFirstMessage.messageID })
        #expect(rendered.last?.role == .assistant)
    }

    @Test func headlessCompletedTurnRetiresUnmatchedPendingFirstMessage() async throws {
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine)
        defer { PendingFirstMessageStore.shared.forget(tabID: session.tabID) }
        session.sentSettleGrace = .zero
        session.debugLineSink = { _ in }
        engine.register(tabID: session.tabID, taskID: session.taskID)

        PendingFirstMessageStore.shared.set(
            OptimisticFirstMessage(
                text: Self.brief,
                failure: ChatStartFailure(title: "stale failure", detail: nil, remedy: .installCLI)
            ),
            forTab: session.tabID
        )
        session.submit(QueuedMessage(
            parts: [.host(HostMessage(display: [.text("p")], wire: [.text(Self.brief)], origin: .fromParent(text: "p")))],
            opensChat: true
        ))

        let success = #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: success)))
        await session.sentRetirement?.value

        #expect(PendingFirstMessageStore.shared.message(forTab: session.tabID) == nil)
    }

    @Test func headlessErrorTurnKeepsPendingFirstMessageForRecovery() async throws {
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine)
        defer { PendingFirstMessageStore.shared.forget(tabID: session.tabID) }
        session.sentSettleGrace = .zero
        session.debugLineSink = { _ in }
        engine.register(tabID: session.tabID, taskID: session.taskID)

        PendingFirstMessageStore.shared.set(OptimisticFirstMessage(text: "look"), forTab: session.tabID)
        session.submit(blocks: [.text("look")])

        let missing = #"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: 1111"]}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: missing)))
        await session.sentRetirement?.value

        #expect(PendingFirstMessageStore.shared.message(forTab: session.tabID)?.text == "look")
    }
}
