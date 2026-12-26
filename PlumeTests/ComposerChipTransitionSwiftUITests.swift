import AppKit
import SwiftUI
import Testing

@testable import Plume

/// The chip transition in the real `MarkdownComposerTextView`, sized by
/// SwiftUI to its content outside a `ComposerFieldStack`, with keys delivered through `keyDown`.
@MainActor
struct ComposerChipTransitionSwiftUITests {
    @Observable
    fileprivate final class Draft {
        var markdown = ""
        var referenceResolver: ComposerReferenceResolver?
        var referencePalette: ReferenceChipPalette?
        var activeMention: NSRange?
    }

    private struct Host: View {
        let draft: Draft
        @State private var isFocused = true

        var body: some View {
            var composer = MarkdownComposerTextView(
                text: Binding(get: { draft.markdown }, set: { draft.markdown = $0 }),
                placeholder: "",
                fontSize: 13,
                isFocused: $isFocused,
                sendKey: .commandReturn,
                onSend: {}
            )
            composer.referenceResolver = draft.referenceResolver
            composer.referencePalette = draft.referencePalette
            composer.activeMention = draft.activeMention
            return VStack(spacing: 0) {
                composer.frame(width: 400)
                Spacer(minLength: 0)
            }
            .frame(width: 400, height: 200)
        }
    }

    @MainActor private struct Harness {
        let window: NSWindow
        let host: ScrollableComposerTextView
        let draft: Draft

        var view: ComposerNSTextView { host.composerTextView }
        var transition: ComposerChipTransitionController { host.chipTransition }

        func press(_ characters: String, keyCode: UInt16 = 0) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: keyCode
            ))
            view.keyDown(with: event)
        }

        func close() {
            transition.finish()
            window.contentView = nil
            window.close()
        }
    }

    private static func makeHarness(text: String) async throws -> Harness {
        let draft = Draft()
        draft.markdown = text
        let resolver = MentionResolver(dependencies: .init(
            linearIssue: { _ in nil },
            lookUpLinear: { _ in },
            pullRequest: { _, _ in nil },
            fileIsDirectory: { _ in nil },
            homeDirectory: "/home"
        ))
        let tabID = UUID()
        resolver.remember(
            ResolvedMention(target: "https://linear.app/p/issue/PLUME-1", title: "Add chips to the composer", state: .linear(.started, progress: .half, colorHex: "#f2c94c")),
            for: .linear(identifier: "PLUME-1"),
            tabID: tabID
        )
        draft.referenceResolver = ComposerReferenceResolver(tabID: tabID, directory: nil, resolver: resolver)
        draft.referencePalette = ReferenceChipPalette(colors: Palette(colorScheme: .dark, definitions: nil), colorScheme: .dark, linearStrategy: .themePalette)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: Host(draft: draft))
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        try await wait { ViewFinder.first(ScrollableComposerTextView.self, in: content) != nil }
        let host = try #require(ViewFinder.first(ScrollableComposerTextView.self, in: content))
        window.makeFirstResponder(host.composerTextView)
        host.composerTextView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        host.chipTransition.reducesMotionOverride = false
        host.chipTransition.durationOverride = 600
        try await Task.sleep(for: .milliseconds(50))
        return Harness(window: window, host: host, draft: draft)
    }

    private static func wait(until condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static let wrappingText = String(repeating: "word ", count: 9) + "@PLUME-1"

    /// Closing the mention menu re-applies the text in the next update, and
    /// the chip's title wraps it onto a second line, so the composer grows.
    /// This host's height doesn't ease, so nothing could fade along with it.
    @Test func aChangeThatMovesLineBreaksAppliesAtOnceWithoutAnEasedHeight() async throws {
        let harness = try await Self.makeHarness(text: Self.wrappingText)
        defer { harness.close() }
        harness.draft.activeMention = (Self.wrappingText as NSString).range(of: "@PLUME-1")
        try await Self.wait { harness.host.frame.height < 40 }
        let height = harness.host.frame.height
        try #require(height < 40)
        let captures = harness.transition.captureCount

        try harness.press(" ", keyCode: 49)
        harness.draft.activeMention = nil
        var hidden = false
        try await Self.wait {
            hidden = hidden || harness.transition.hidesText || harness.transition.isRunning
            return harness.host.frame.height > height
        }

        #expect(harness.host.frame.height > height)
        #expect(harness.view.referenceChips.count == 1)
        #expect(!hidden)
        // The before image, taken before the new layout showed the change.
        #expect(harness.transition.captureCount == captures + 1)
        #expect(harness.transition.lastSlides == nil)
        #expect(harness.transition.lastReflow == nil)
    }

    /// SwiftUI updates and lays out the composer after the edit, and none of
    /// that may end the slide.
    @Test func aSlideOutlivesTheUpdatesItsEditCauses() async throws {
        let harness = try await Self.makeHarness(text: "See https://github.com/acme/widgets/pull/12")
        defer { harness.close() }
        harness.transition.durationOverride = 600
        // Placing the caret at the end turned the link back into text.
        harness.transition.finish()
        let height = harness.host.frame.height

        try harness.press(" ", keyCode: 49)
        try #require(harness.transition.lastSlides != nil)
        try await Self.wait { harness.draft.markdown.hasSuffix(" ") }
        for _ in 0..<10 {
            harness.window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(harness.host.frame.height == height)
        #expect(harness.transition.isRunning)
        #expect(harness.transition.hidesText)
    }

    /// Load can only make the slide end later, so only its earliest end is
    /// checked.
    @Test func aSlideRunsItsFullDurationThenShowsTheText() async throws {
        let harness = try await Self.makeHarness(text: "See https://github.com/acme/widgets/pull/12")
        defer { harness.close() }
        harness.transition.durationOverride = 0.2
        harness.transition.finish()

        let start = CACurrentMediaTime()
        try harness.press(" ", keyCode: 49)
        try #require(harness.transition.isRunning)
        try await Self.wait { !harness.transition.isRunning }

        #expect(!harness.transition.isRunning)
        #expect(CACurrentMediaTime() - start >= 0.2)
        #expect(!harness.transition.hidesText)
    }

    /// The text view shows the new chip before the after capture, and a
    /// capture can commit a frame, so the before image must already hide it.
    @Test func theTextStaysHiddenFromTheEditUntilThePiecesGoUp() async throws {
        let harness = try await Self.makeHarness(text: "See https://github.com/acme/widgets/pull/12")
        defer { harness.close() }
        let covered = harness.transition.coveredAtCapture.count

        try harness.press(" ", keyCode: 49)

        #expect(harness.transition.isRunning)
        #expect(harness.transition.hidesText)
        let captures = harness.transition.coveredAtCapture.dropFirst(covered)
        #expect(!captures.isEmpty)
        #expect(captures.allSatisfy { $0 })
    }
}
