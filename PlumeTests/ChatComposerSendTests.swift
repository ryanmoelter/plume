import AppKit
import SwiftUI
import Testing

@testable import Plume

/// What the send button does with the draft: a message nothing took comes
/// back whole, and a shell command goes out as typed.
@MainActor
struct ChatComposerSendTests {
    @MainActor private struct Harness {
        let home = HomeComposerTab(id: UUID())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 200), styleMask: [.titled], backing: .buffered, defer: false
        )
        var tabID: UUID { home.tab.id }
        var draft: String { DraftStore.shared.draft(forTab: tabID) }

        init(draft: String, images: [ChatImage] = [], isCommandMode: Bool = false, handOff: ComposerHandOff? = nil) {
            home.tab.providerID = AgentProviderKind.claudeCode.rawValue
            home.tab.transport = .headless
            DraftStore.shared.setDraft(draft, forTab: tabID)
            DraftStore.shared.attach(images, toTab: tabID)
            DraftStore.shared.setCommandMode(isCommandMode, forTab: tabID)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ChatComposer(task: home.task, tab: home.tab, handOff: handOff))
        }

        func rememberIssue() {
            MentionResolver.shared.remember(
                ResolvedMention(
                    target: "https://linear.app/p/issue/PLUME-1", title: "Add chips",
                    state: .linear(.started, progress: .half, colorHex: "#f2c94c")
                ),
                for: .linear(identifier: "PLUME-1"),
                tabID: tabID,
                directory: TabDirectoryStore.shared.directory(for: home.tab)
            )
        }

        /// The button registers enabled once the composer has read its draft.
        func send() async throws {
            func button() -> ControlEntry? {
                window.contentView?.layoutSubtreeIfNeeded()
                return ControlRegistry.shared.entries(id: AccessibilityID.composerSendButton, windowNumber: window.windowNumber)
                    .map(\.entry).first
            }
            for _ in 0..<500 where button()?.isEnabled != true { try await Task.sleep(for: .milliseconds(10)) }
            let entry = try #require(button())
            try #require(entry.isEnabled)
            let press = try #require(entry.invoke)
            press()
        }

        func close() {
            window.contentView = nil
            window.close()
            CommandModeRuns.shared.forget(tabID: tabID)
            MentionResolver.shared.forgetTab(tabID)
            DraftStore.shared.forget(tabID: tabID)
        }
    }

    @MainActor private final class HandOffs {
        var messages: [ComposerHandOff.Message] = []

        func handOff(taking takes: Bool) -> ComposerHandOff {
            ComposerHandOff(placeholder: "", isReady: true, recallCaret: { _ in nil }, rememberCaret: { _, _ in }) { message in
                self.messages.append(message)
                return takes
            }
        }
    }

    @Test(.hangGuard, arguments: [true, false])
    func aHandOffThatFailsPutsTheTextAndImagesBack(isTaken: Bool) async throws {
        let image = ChatImage(mediaType: "image/png", base64: "pixel")
        let handOffs = HandOffs()
        let harness = Harness(draft: "Fix the build", images: [image], handOff: handOffs.handOff(taking: isTaken))
        defer { harness.close() }

        try await harness.send()
        #expect(harness.draft.isEmpty)
        #expect(DraftStore.shared.attachments(forTab: harness.tabID).isEmpty)

        if isTaken {
            while handOffs.messages.isEmpty { await Task.yield() }
            for _ in 0..<20 { await Task.yield() }
        } else {
            await waitForObservedCondition { !harness.draft.isEmpty }
        }
        #expect(handOffs.messages.map(\.blocks) == [[.text("Fix the build"), .image(image)]])
        #expect(harness.draft == (isTaken ? "" : "Fix the build"))
        #expect(DraftStore.shared.attachments(forTab: harness.tabID) == (isTaken ? [] : [image]))
    }

    @Test(.hangGuard) func aSideQuestionBeforeAnyConversationStaysInTheDraft() async throws {
        let harness = Harness(draft: "/btw what is this?")
        defer { harness.close() }

        try await harness.send()

        #expect(harness.draft == "/btw what is this?")
        #expect(AgentSessionManager.shared.existingSession(for: harness.tabID) == nil)
    }

    @Test(.hangGuard) func aMentionIsExpandedInAMessage() async throws {
        let handOffs = HandOffs()
        let harness = Harness(draft: "echo @PLUME-1", handOff: handOffs.handOff(taking: true))
        defer { harness.close() }
        harness.rememberIssue()

        try await harness.send()
        while handOffs.messages.isEmpty { await Task.yield() }

        let sent = try #require(handOffs.messages.first)
        #expect(sent.typedText == "echo @PLUME-1")
        #expect(sent.blocks.plainText.contains("https://linear.app/p/issue/PLUME-1"))
    }

    @Test(.hangGuard) func aShellCommandKeepsItsMentionsAsTyped() async throws {
        let harness = Harness(draft: "echo @PLUME-1", isCommandMode: true)
        defer { harness.close() }
        harness.rememberIssue()

        try await harness.send()

        // `close` cancels the run, whose output would otherwise launch an agent.
        #expect(CommandModeRuns.shared.runs(forTab: harness.tabID).map(\.command) == ["echo @PLUME-1"])
        #expect(harness.draft.isEmpty)
        #expect(!DraftStore.shared.isCommandMode(forTab: harness.tabID))
    }
}
