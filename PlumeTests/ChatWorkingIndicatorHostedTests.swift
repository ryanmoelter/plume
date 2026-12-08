import AppKit
import SwiftUI
import Testing

@testable import Plume

/// The chat's working indicator follows the tab's status in a real hosted
/// `ChatMessageList`: a streamed delta landing just before the turn ends
/// must not rebuild the list with the status it saw when the delta arrived.
@MainActor
struct ChatWorkingIndicatorHostedTests {
    private struct Host: View {
        let tabID: UUID
        let messages: [ChatMessage]
        let commands: ChatListCommands

        var body: some View {
            ChatMessageList(
                messages: messages,
                status: StatusEngine.shared.agentStatus(forTab: tabID),
                bottomPadding: 0,
                tabID: tabID,
                sidePane: EmptyView(),
                commands: commands
            )
            .frame(width: 500, height: 400)
        }
    }

    private func textDelta(_ text: String) throws -> StreamJSONMessage {
        try #require(StreamJSONDecoder.decode(
            line: #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"\#(text)"}}}"#
        ))
    }

    private func showsWorking(_ tabID: UUID) -> Bool {
        ChatPieceCache.forTab(tabID).lastBuiltPieces.contains { $0.id == ChatPieceSplitter.workingID }
    }

    @Test(arguments: [true, false])
    func theTurnEndingClearsTheWorkingIndicator(deltaJustBefore: Bool) async throws {
        let tabID = UUID()
        let taskID = UUID()
        StatusEngine.shared.register(tabID: tabID, taskID: taskID)
        StatusEngine.shared.setStatus(.working, taskID: taskID, tabID: tabID, notifiable: false)
        let session = try #require(
            AgentSessionManager.shared.session(for: tabID, taskID: taskID) as? HeadlessSession
        )
        defer {
            AgentSessionManager.shared.closeSession(for: tabID)
            StatusEngine.shared.forget(tabID: tabID, taskID: taskID)
            ChatPieceCache.forget(tabID: tabID)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
        }
        let prompt = ChatMessage(id: "u1", role: .user, blocks: [.markdown("Go.")], timestamp: nil)
        let content = NSHostingView(rootView: Host(tabID: tabID, messages: [prompt], commands: ChatListCommands()))
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(showsWorking(tabID))

        // Shows each reply whole, so no reveal holds the indicator on purpose.
        ChatRevealModel.shared(for: tabID).screensDidSleep()
        if deltaJustBefore { session.handle(try textDelta("Done")) }
        // Its own update pass, so the delta schedules a rebuild before the
        // status changes, the way the stream's last delta precedes `result`.
        try await Task.sleep(for: .milliseconds(20))
        StatusEngine.shared.setStatus(.awaitingReply, taskID: taskID, tabID: tabID, notifiable: false)
        try await Task.sleep(for: .milliseconds(300))

        #expect(ChatRevealModel.shared(for: tabID).unsettledTargets.isEmpty)
        let stillWorking = showsWorking(tabID)
        #expect(stillWorking == false)
    }
}
