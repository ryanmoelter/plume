import AppKit
import SwiftUI
import Testing

@testable import Plume

/// The composer's height change in `ComposerFieldStack`, pinned by its bottom
/// edge as in a chat: the text stays put while the height eases, the caret
/// always ends up visible, and motion settings turn the ease off.
@MainActor @Suite(.hangGuard)
struct ComposerHeightTests {
    @MainActor @Observable
    fileprivate final class Draft {
        var markdown = ""
        var animation: Animation? = .snappy(duration: 0.2)
        var referenceResolver: ComposerReferenceResolver?
        let palette = ReferenceChipPalette(
            colors: Palette(colorScheme: .dark, definitions: nil), colorScheme: .dark, linearStrategy: .themePalette
        )
    }

    /// The row above the field, whose bottom edge is where the field shows from.
    private struct FieldTopMarker: NSViewRepresentable {
        final class MarkerView: NSView {
            override var isFlipped: Bool { true }
        }

        func makeNSView(context: Context) -> MarkerView { MarkerView() }
        func updateNSView(_ view: MarkerView, context: Context) {}
    }

    private struct Host: View {
        static let height: CGFloat = 500
        static let controlsHeight: CGFloat = 30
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
            composer.referencePalette = draft.palette
            return VStack(spacing: 0) {
                Spacer(minLength: 0)
                ComposerFieldStack(animation: draft.animation, growsUp: true) {
                    FieldTopMarker().frame(height: 1)
                } field: {
                    composer
                } controls: {
                    Color.clear.frame(height: Self.controlsHeight)
                }
            }
            .frame(width: 400, height: Self.height)
        }
    }

    /// Where everything was after one layout, measured down from the top of
    /// the window's content.
    private struct Sample {
        var fieldTop: CGFloat
        var fieldHeight: CGFloat
        var clipOrigin: CGFloat
        var firstLineTop: CGFloat
    }

    @MainActor private final class Harness {
        let window: NSWindow
        let content: NSView
        let host: ScrollableComposerTextView
        private let marker: NSView
        let draft: Draft
        let checks = ManualTimeoutScheduler()

        init(_ text: String, resolver: ComposerReferenceResolver? = nil, store: ReferenceChipStore? = nil) async throws {
            draft = Draft()
            draft.referenceResolver = resolver
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            content = NSHostingView(rootView: Host(draft: draft))
            window.contentView = content
            content.layoutSubtreeIfNeeded()
            host = try #require(ViewFinder.first(ScrollableComposerTextView.self, in: content))
            marker = try #require(ViewFinder.first(FieldTopMarker.MarkerView.self, in: content))
            host.resizeCheckScheduler = checks
            host.chipTransition.durationOverride = 0
            if let store { view.composerCoordinator?.linkSource.store = store }
            window.makeFirstResponder(view)
            view.insertText(text, replacementRange: NSRange(location: 0, length: 0))
            _ = try await settle()
        }

        var view: ComposerNSTextView { host.composerTextView }
        var clip: NSClipView { view.enclosingScrollView!.contentView }
        var settledHeight: CGFloat { host.contentHeight(forWidth: host.bounds.width) }

        var isCaretVisible: Bool { ComposerHeightTests.isCaretVisible(in: view) }

        private func top(_ view: NSView, _ y: CGFloat) -> CGFloat {
            let y = content.convert(NSPoint(x: 0, y: y), from: view).y
            return content.isFlipped ? y : content.bounds.height - y
        }

        func sample() -> Sample {
            Sample(
                fieldTop: top(marker, marker.bounds.height),
                fieldHeight: host.bounds.height,
                clipOrigin: clip.bounds.minY,
                firstLineTop: top(view, view.textContainerOrigin.y)
            )
        }

        /// Lays out turn by turn until the ease has brought the field to its
        /// text's height, and returns where everything was each turn. The
        /// text view takes its new height before the ease starts, so only the
        /// field's top tells when it is over.
        func settle() async throws -> [Sample] {
            var samples = [sample()]
            var settledTurns = 0
            while settledTurns < 5 {
                content.layoutSubtreeIfNeeded()
                samples.append(sample())
                let settledTop = Host.height - Host.controlsHeight - settledHeight
                settledTurns = abs(samples[samples.count - 1].fieldTop - settledTop) < 0.5 ? settledTurns + 1 : 0
                try await Task.sleep(for: .milliseconds(5))
            }
            return samples
        }

        func layOut(turns: Int = 5) async throws {
            for _ in 0..<turns {
                content.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func type(_ text: String) {
            view.insertText(text, replacementRange: view.selectedRange())
        }

        func close() {
            host.chipTransition.finish()
            window.contentView = nil
            window.close()
        }
    }

    private static func isCaretVisible(in view: NSTextView) -> Bool {
        guard let clip = view.enclosingScrollView?.contentView, let layout = view.textLayoutManager,
              let caret = layout.location(layout.documentRange.location, offsetBy: view.selectedRange().location)
        else { return false }
        layout.ensureLayout(for: layout.documentRange)
        var line: CGRect?
        layout.enumerateTextSegments(in: NSTextRange(location: caret), type: .selection) { _, frame, _, _ in
            line = frame.offsetBy(dx: 0, dy: view.textContainerOrigin.y)
            return false
        }
        guard let line else { return false }
        return line.minY >= clip.bounds.minY - 0.5 && line.maxY <= clip.bounds.maxY + 0.5
    }

    private static let line = "The greeter prints a name "

    /// `text` typed on until the next letter wraps it onto a second line.
    private static func textAboutToWrap() async throws -> String {
        let harness = try await Harness(line)
        defer { harness.close() }
        var text = line
        let height = harness.settledHeight
        while true {
            harness.type("m")
            guard harness.settledHeight == height else { return text }
            text += "m"
        }
    }

    private func expectSteady(_ samples: [Sample], growing: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        let inset = samples[0].firstLineTop - samples[0].fieldTop
        for sample in samples {
            #expect(abs(sample.clipOrigin) <= 0.5, sourceLocation: sourceLocation)
            #expect(abs(sample.firstLineTop - sample.fieldTop - inset) <= 0.5, sourceLocation: sourceLocation)
        }
        for (previous, next) in zip(samples, samples.dropFirst()) {
            let step = next.firstLineTop - previous.firstLineTop
            #expect(growing ? step <= 0.5 : step >= -0.5, "\(samples.map(\.firstLineTop))", sourceLocation: sourceLocation)
        }
    }

    // MARK: - One line to two

    @Test func typingOntoASecondLineKeepsTheFirstLineInPlace() async throws {
        let harness = try await Harness(try await Self.textAboutToWrap())
        defer { harness.close() }
        let height = harness.host.bounds.height

        harness.type("m")
        let growing = try await harness.settle()
        #expect(harness.host.bounds.height > height)
        #expect(harness.isCaretVisible)
        expectSteady(growing, growing: true)

        harness.view.deleteBackward(nil)
        let shrinking = try await harness.settle()
        #expect(harness.host.bounds.height == height)
        #expect(harness.isCaretVisible)
        expectSteady(shrinking, growing: false)
    }

    /// Moving the caret off the link turns its long URL into a short chip.
    @Test func aChipChangingTheLineCountKeepsTheFirstLineInPlace() async throws {
        let url = "https://claude.ai/code/artifact/0a1b2c3d-1111-4222-8333-444455556666"
        let harness = try await Harness(
            "See [the plan](\(url))",
            resolver: ComposerReferenceResolver(tabID: UUID(), directory: nil)
        )
        defer { harness.close() }
        try #require(harness.view.referenceChips.isEmpty)
        let height = harness.host.bounds.height

        harness.view.moveToBeginningOfDocument(nil)
        let shrinking = try await harness.settle()
        #expect(harness.view.referenceChips.count == 1)
        #expect(harness.host.bounds.height < height)
        expectSteady(shrinking, growing: false)

        harness.view.moveToEndOfDocument(nil)
        let growing = try await harness.settle()
        #expect(harness.host.bounds.height == height)
        #expect(harness.isCaretVisible)
        expectSteady(growing, growing: true)
    }

    @Test func aTitleLandingWithNoKeyPressResizesTheField() async throws {
        let store = ReferenceChipStore(dependencies: .init(
            linearIssue: { _ in nil },
            wantLinear: { _, _ in },
            pullRequests: { keys in
                Dictionary(uniqueKeysWithValues: keys.map {
                    ($0, .found(.init(number: $0.number, title: String(repeating: "Fix the layout ", count: 5), state: .open, isDraft: false)))
                })
            },
            fileKinds: { _ in [:] },
            sleep: { _ in },
            now: { Date() }
        ))
        let harness = try await Harness(
            "",
            resolver: ComposerReferenceResolver(tabID: UUID(), directory: nil),
            store: store
        )
        defer { harness.close() }
        let coordinator = try #require(harness.view.composerCoordinator)
        coordinator.referenceLookupDelay = .zero
        let height = harness.host.bounds.height

        harness.type("Read the whole of [the fix](https://github.com/o/r/pull/7) now")
        #expect(abs(harness.settledHeight - height) < 0.5)
        await coordinator.linkSource.settled()
        let samples = try await harness.settle()

        #expect(harness.host.bounds.height > height)
        #expect(harness.isCaretVisible)
        expectSteady(samples, growing: true)
    }

    // MARK: - The maximum height

    @Test func theCaretStaysVisibleAtTheMaximumHeightAndPastIt() async throws {
        let harness = try await Harness("1")
        defer { harness.close() }
        var heights = [harness.host.bounds.height]

        for number in 2...20 {
            harness.type("\n\(number)")
            _ = try await harness.settle()
            heights.append(harness.host.bounds.height)
            #expect(harness.isCaretVisible, "line \(number)")
        }

        #expect(heights.last == heights.dropLast().last)
        #expect(harness.clip.bounds.minY > 0)
    }

    // MARK: - A height that never arrives

    /// Hosted without SwiftUI, so nothing answers the taller text.
    @Test func theTextScrollsToTheCaretWhenTheHeightNeverArrives() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let checks = ManualTimeoutScheduler()
        let host = ScrollableComposerTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
        host.resizeCheckScheduler = checks
        window.contentView?.addSubview(host)
        host.layoutSubtreeIfNeeded()
        let view = host.composerTextView
        window.makeFirstResponder(view)
        func type(_ text: String) {
            view.insertText(text, replacementRange: view.selectedRange())
            view.scrollRangeToVisible(view.selectedRange())
        }
        func isCaretVisible() -> Bool { Self.isCaretVisible(in: view) }

        type("one")
        host.frame.size.height = host.contentHeight(forWidth: 400)
        host.layoutSubtreeIfNeeded()
        #expect(isCaretVisible())
        #expect(checks.pendingCount == 0)

        type("\ntwo\nthree")
        #expect(checks.pendingCount == 1)
        for _ in 0..<ScrollableComposerTextView.resizeChecksBeforeGivingUp {
            #expect(!isCaretVisible())
            checks.advance(by: ScrollableComposerTextView.resizeCheckInterval)
        }
        #expect(isCaretVisible())
        #expect(checks.pendingCount == 0)

        type("\nfour")
        #expect(isCaretVisible())

        // Fitting the text again brings the hold back.
        host.frame.size.height = host.contentHeight(forWidth: 400)
        host.layoutSubtreeIfNeeded()
        #expect(isCaretVisible())
        type("\nfive\nsix")
        #expect(!isCaretVisible())
        #expect(checks.pendingCount == 1)
    }

    @Test func anEditThatKeepsTheHeightSchedulesNoCheck() async throws {
        let harness = try await Harness(Self.line)
        defer { harness.close() }

        harness.type("again")
        try await harness.layOut()

        #expect(harness.checks.pendingCount == 0)
    }

    // MARK: - Motion settings

    @Test func motionSettingsTurnTheEaseOff() {
        #expect(ComposerHeightMotion.animation(reducesMotion: false, animatesChatMotion: true) != nil)
        #expect(ComposerHeightMotion.animation(reducesMotion: true, animatesChatMotion: true) == nil)
        #expect(ComposerHeightMotion.animation(reducesMotion: false, animatesChatMotion: false) == nil)
        #expect(ComposerHeightMotion.animation(reducesMotion: false, animatesChatMotion: true, slowFactor: 4) == .snappy(duration: 0.8))
    }

    @Test func withoutAnAnimationTheHeightChangesOnce() async throws {
        let harness = try await Harness(try await Self.textAboutToWrap())
        defer { harness.close() }
        harness.draft.animation = nil
        try await harness.layOut()
        #expect(ViewFinder.first(ScrollableComposerTextView.self, in: harness.content) === harness.host)

        harness.type("m")
        let samples = try await harness.settle()

        #expect(Set(samples.map(\.fieldHeight)).count == 2)
        #expect(Set(samples.map(\.fieldTop)).count == 2)
    }
}
