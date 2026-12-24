import AppKit
import SwiftUI
import Testing

@testable import Plume

/// The chip transition in the real `MarkdownComposerTextView`, sized by
/// SwiftUI to its content, with keys delivered through `keyDown`.
@MainActor
struct ComposerChipTransitionSwiftUITests {
    @Observable
    fileprivate final class Draft {
        var markdown = ""
        var referenceResolver: ComposerReferenceResolver?
        var referencePalette: ReferenceChipPalette?
        var activeMention: NSRange?
        var pinnedToBottom = false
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
                if draft.pinnedToBottom { Spacer(minLength: 0) }
                composer.frame(width: 400)
                if !draft.pinnedToBottom { Spacer(minLength: 0) }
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

    private static func makeHarness(text: String, pinnedToBottom: Bool = false) async throws -> Harness {
        let draft = Draft()
        draft.markdown = text
        draft.pinnedToBottom = pinnedToBottom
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
        try await Task.sleep(for: .milliseconds(50))
        let host = try #require(ViewFinder.first(ScrollableComposerTextView.self, in: content))
        window.makeFirstResponder(host.composerTextView)
        host.composerTextView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        host.chipTransition.durationOverride = 1
        try await Task.sleep(for: .milliseconds(50))
        return Harness(window: window, host: host, draft: draft)
    }

    private static func wait(until condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static let wrappingText = String(repeating: "word ", count: 9) + "@PLUME-1"

    /// Closing the mention menu re-applies the text in the next update,
    /// and the chip's title wraps it onto a second line, so the composer
    /// grows mid-transition. Neither may end it early, and the top line
    /// stays in view while the composer catches up.
    @Test func aCrossfadeRunsItsFullDurationThroughAResize() async throws {
        let harness = try await Self.makeHarness(text: Self.wrappingText)
        defer { harness.close() }
        harness.transition.durationOverride = 0.5
        harness.draft.activeMention = (Self.wrappingText as NSString).range(of: "@PLUME-1")
        try await Self.wait { harness.host.frame.height < 40 }
        try #require(harness.host.frame.height < 40)
        let height = harness.host.frame.height
        let before = harness.view.convert(NSPoint.zero, to: nil)

        try harness.press(" ", keyCode: 49)
        let scroll = harness.view.visibleRect.minY
        let shown = try #require(harness.transition.shownOrigin)
        let finishes = harness.transition.finishCallers.count
        harness.draft.activeMention = nil
        guard case .crossfade = harness.transition.lastPlan else {
            Issue.record("expected a crossfade, got \(String(describing: harness.transition.lastPlan))")
            return
        }
        try await Task.sleep(for: .milliseconds(250))
        // The new line scrolls the text until the composer grows, and the
        // pieces stay where the text was before the edit.
        #expect(scroll > 0)
        #expect(abs(shown.y - before.y) < 0.5)

        #expect(harness.host.frame.height > height)
        #expect(harness.transition.isRunning)
        #expect(harness.transition.hidesText)
        #expect(harness.transition.finishCallers.count == finishes, "\(harness.transition.finishCallers.dropFirst(finishes))")
        try await Task.sleep(for: .milliseconds(600))
        #expect(!harness.transition.isRunning)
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

    /// The caret entering a wrapped chip turns it back into its shorter
    /// text, so the composer shrinks below the old second line, which fades
    /// out at the composer's new bottom edge instead of being cut.
    @Test func theOldTextFadesWhereAShrinkCropsIt() async throws {
        let harness = try await Self.makeHarness(text: Self.wrappingText + " ")
        defer { harness.close() }
        try #require(harness.view.referenceChips.count == 1)
        try await Self.wait { harness.host.frame.height > 40 }
        let height = harness.host.frame.height

        harness.view.setSelectedRange(NSRange(location: (Self.wrappingText as NSString).range(of: "PLUME").location + 2, length: 0))
        try await Self.wait { harness.host.frame.height < height }

        #expect(harness.host.frame.height < height)
        #expect(harness.transition.isRunning)
        let masked = (harness.host.subviews.compactMap { $0 as? ComposerChipTransitionOverlay }.first?.content.sublayers ?? []).filter { $0.mask != nil }
        let old = try #require(masked.first)
        old.removeAllAnimations()
        old.opacity = 1
        let size = old.bounds.size
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep)).cgContext
        if old.contentsAreFlipped() {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        old.mask?.render(in: context)
        let top = rep.colorAt(x: 1, y: 1)?.alphaComponent ?? 0
        let bottom = rep.colorAt(x: 1, y: rep.pixelsHigh - 1)?.alphaComponent ?? 1
        #expect(top > 0.9)
        #expect(bottom < 0.2)
    }

    /// A composer pinned to the bottom grows upward, which moves the text
    /// on screen after the plan. The pieces glide from where the text was
    /// to where it now rests, never jumping between two frames, and end on
    /// the live text.
    @Test func aComposerGrowingUpwardMovesThePiecesWithoutAJump() async throws {
        let harness = try await Self.makeHarness(text: Self.wrappingText, pinnedToBottom: true)
        defer { harness.close() }
        harness.transition.durationOverride = 0.5
        harness.draft.activeMention = (Self.wrappingText as NSString).range(of: "@PLUME-1")
        try await Self.wait { harness.host.frame.height < 40 }
        try #require(harness.host.frame.height < 40)
        let height = harness.host.frame.height
        let before = harness.view.convert(NSPoint.zero, to: nil)

        try harness.press(" ", keyCode: 49)
        harness.draft.activeMention = nil
        let start = CACurrentMediaTime()
        let shownAtEdit = try #require(harness.transition.shownOrigin)
        #expect(abs(shownAtEdit.y - before.y) < 0.5)

        var largestStep: CGFloat = 0
        var closeSamples = 0
        var last = shownAtEdit
        var lastTime = start
        var ended: CFTimeInterval?
        while CACurrentMediaTime() - start < 0.8 {
            try await Task.sleep(for: .milliseconds(5))
            let now = CACurrentMediaTime()
            guard let shown = harness.transition.shownOrigin else {
                ended = ended ?? now - start
                continue
            }
            if now - lastTime < 0.03 {
                largestStep = max(largestStep, abs(shown.y - last.y))
                closeSamples += 1
            }
            last = shown
            lastTime = now
        }

        #expect(harness.host.frame.height > height)
        // A jump moves a full line, about 16 pt, at once. The glide starts
        // at four times its average speed, about 130 pt/s here, so it moves
        // at most about 5 pt between samples 30 ms apart.
        #expect(closeSamples > 0)
        #expect(largestStep < 8, "a step of \(largestStep) pt")
        #expect(abs(last.y - harness.view.convert(NSPoint.zero, to: nil).y) < 0.5)
        let end = try #require(ended)
        #expect(end < 0.5 + 0.1, "ran \(end) s of 0.5")
    }
}
