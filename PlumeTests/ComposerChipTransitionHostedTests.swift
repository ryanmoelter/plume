import AppKit
import SwiftUI
import Testing

@testable import Plume

/// The chip transition in a composer hosted in a window: what it captures,
/// that the overlay at rest draws what the text view draws, and that any key
/// ends it at once with the live text view showing.
@MainActor
struct ComposerChipTransitionHostedTests {
    private final class Box {
        var text = ""
    }

    @MainActor private struct Harness {
        let window: NSWindow
        let host: ScrollableComposerTextView
        let coordinator: MarkdownComposerTextView.Coordinator
        let box: Box

        var view: ComposerNSTextView { host.composerTextView }
        var transition: ComposerChipTransitionController { host.chipTransition }
        var overlay: ComposerChipTransitionOverlay { try! #require(ViewFinder.first(ComposerChipTransitionOverlay.self, in: host)) }

        func setText(_ text: String, caret: Int) {
            box.text = text
            coordinator.apply(text: text, fontSize: 13, to: view, caret: caret)
        }

        func type(_ text: String) {
            for character in text {
                view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }

        func close() {
            transition.finish()
            window.contentView = nil
            window.close()
        }
    }

    private static func makeHarness() async throws -> Harness {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = ScrollableComposerTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        window.contentView = host
        let box = Box()
        let coordinator = MarkdownComposerTextView.Coordinator(
            text: Binding(get: { box.text }, set: { box.text = $0 }),
            isFocused: .constant(true),
            onSend: {},
            placeholder: "",
            onTextChange: { _ in }
        )
        let view = host.composerTextView
        view.delegate = coordinator
        view.composerCoordinator = coordinator
        coordinator.textView = view
        coordinator.host = host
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
        coordinator.referenceResolver = ComposerReferenceResolver(tabID: tabID, directory: nil, resolver: resolver)
        coordinator.referencePalette = ReferenceChipPalette(colors: Palette(colorScheme: .dark, definitions: nil), colorScheme: .dark, linearStrategy: .themePalette)
        host.layoutSubtreeIfNeeded()
        window.makeFirstResponder(view)
        host.chipTransition.durationOverride = 30
        try await Task.sleep(for: .milliseconds(50))
        return Harness(window: window, host: host, coordinator: coordinator, box: box)
    }

    private static let text = "Tracked in @PLUME-1 for now, then more."

    /// Starts a transition by moving the caret into the chip.
    private func enterChip(_ harness: Harness) throws {
        harness.setText(Self.text, caret: (Self.text as NSString).length)
        try #require(harness.view.referenceChips.first?.title != nil)
        harness.host.layoutSubtreeIfNeeded()
        harness.view.setSelectedRange(NSRange(location: (Self.text as NSString).range(of: "PLUME").location + 2, length: 0))
    }

    private static func alphas(_ rep: NSBitmapImageRep) -> [[CGFloat]] {
        (0..<rep.pixelsHigh).map { y in (0..<rep.pixelsWide).map { x in rep.colorAt(x: x, y: y)?.alphaComponent ?? 0 } }
    }

    @Test func aCaretEnteringAChipCapturesGlyphsAndHidesTheTextView() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        try enterChip(harness)

        #expect(harness.view.referenceChips.isEmpty)
        #expect(harness.transition.captureCount == 2)
        #expect(harness.transition.lastPlan != nil)
        #expect(harness.transition.isRunning)
        #expect(harness.view.alphaValue == 0)
        #expect(!harness.overlay.isEmpty)
        #expect(harness.view.textLayoutManager != nil)
    }

    /// At their final values the pieces draw what the live text view draws,
    /// which proves the crops land where they came from.
    @Test func theOverlayAtRestDrawsTheTextView() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        try enterChip(harness)
        try #require(harness.transition.isRunning)

        let view = harness.view
        let rect = view.visibleRect
        let expected = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
        // A capture honors the view's alpha, which the transition holds at 0.
        view.alphaValue = 1
        view.cacheDisplay(in: rect, to: expected)
        view.alphaValue = 0

        let overlay = harness.overlay
        let rendered = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: expected.pixelsWide, pixelsHigh: expected.pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rendered))
        let scale = CGFloat(expected.pixelsWide) / rect.width
        context.cgContext.scaleBy(x: scale, y: scale)
        // A layer renders in its own geometry; flip the context to match a
        // flipped layer's top-left origin.
        if overlay.layer?.contentsAreFlipped() == true {
            context.cgContext.translateBy(x: 0, y: rect.height)
            context.cgContext.scaleBy(x: 1, y: -1)
        }
        try #require(overlay.layer).render(in: context.cgContext)
        context.flushGraphics()

        let want = Self.alphas(expected)
        let got = Self.alphas(rendered)
        let inked = want.joined().filter { $0 > 0.3 }.count
        var mismatched = 0
        for y in want.indices { for x in want[y].indices where abs(want[y][x] - got[y][x]) > 0.5 { mismatched += 1 } }
        #expect(inked > 50)
        #expect(Double(mismatched) < Double(inked) * 0.1, "mismatched \(mismatched) of \(inked) inked pixels")
    }

    @Test func aKeyMidTransitionShowsTheLiveTextAtOnce() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        try enterChip(harness)
        try #require(harness.transition.isRunning)
        let caret = harness.view.selectedRange().location

        harness.type("x")

        #expect(!harness.transition.isRunning)
        #expect(harness.view.alphaValue == 1)
        #expect(harness.overlay.isEmpty)
        let expected = (Self.text as NSString).replacingCharacters(in: NSRange(location: caret, length: 0), with: "x")
        #expect(harness.view.string == expected)
        #expect(harness.view.selectedRange() == NSRange(location: caret + 1, length: 0))
    }

    @Test func aSpaceAfterAReferenceSlidesTheChipIn() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        harness.setText("Tracked in @PLUME-1", caret: 19)
        harness.host.layoutSubtreeIfNeeded()
        try #require(harness.view.referenceChips.isEmpty)

        harness.type(" ")

        #expect(harness.view.referenceChips.count == 1)
        #expect(harness.transition.isRunning)
        guard case .slide = harness.transition.lastPlan else {
            Issue.record("expected a slide, got \(String(describing: harness.transition.lastPlan))")
            return
        }
    }

    @Test func typingProseCapturesNothing() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        harness.setText("", caret: 0)

        harness.type("Some plain prose, typed a key at a time.")

        #expect(harness.transition.captureCount == 0)
        #expect(harness.view.alphaValue == 1)
    }

    @Test func theMarkdownTabHasNoTransition() {
        #expect(MarkdownEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)).textView.chipTransition == nil)
    }
}
