import AppKit
import SwiftUI
import Testing

@testable import Plume

/// The composer's height change in `ComposerFieldStack`, pinned by its bottom
/// edge as in a chat: the text stays put while the height eases, the caret
/// always ends up visible, and motion settings turn the ease off.
@MainActor @Suite(.hangGuard)
struct ComposerHeightTests {
    private typealias Harness = ComposerField.Harness
    private typealias Sample = ComposerField.Sample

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

    @Test func theAnimatedFieldExtendsPastBothTextEdges() async throws {
        let harness = try await Harness("Draft")
        defer { harness.close() }
        let overlay = try #require(ViewFinder.first(ComposerFieldEdgeView.self, in: harness.content))
        let clipFrame = harness.content.convert(harness.clip.bounds, from: harness.clip)
        let overlayFrame = harness.content.convert(overlay.bounds, from: overlay)
        let padding = try #require(harness.view.textContainer?.lineFragmentPadding)

        #expect(abs(clipFrame.minX - overlayFrame.minX) < 0.5)
        #expect(abs(clipFrame.maxX - overlayFrame.maxX) < 0.5)
        #expect(abs(clipFrame.minX + padding) < 0.5)
        #expect(abs(clipFrame.maxX - padding - harness.content.bounds.width) < 0.5)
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
        func isCaretVisible() -> Bool { ComposerField.isCaretVisible(in: view) }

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

    /// A taller window raises the maximum height, which holds the scroll of a
    /// composer that hasn't grown yet.
    @Test(arguments: [false, true])
    func aTallerWindowNeverScrollsBackToASelectionScrolledAwayFrom(selectsAll: Bool) throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let checks = ManualTimeoutScheduler()
        let host = ScrollableComposerTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
        host.resizeCheckScheduler = checks
        window.contentView?.addSubview(host)
        let view = host.composerTextView
        window.makeFirstResponder(view)
        view.insertText((1...60).map { "Line \($0)" }.joined(separator: "\n"), replacementRange: view.selectedRange())
        func resizeToFit() {
            host.frame.size.height = host.contentHeight(forWidth: 400)
            host.layoutSubtreeIfNeeded()
        }
        func finishChecks() {
            for _ in 0..<ScrollableComposerTextView.resizeChecksBeforeGivingUp { checks.advance(by: ScrollableComposerTextView.resizeCheckInterval) }
        }
        resizeToFit()
        finishChecks()
        view.setSelectedRange(NSRange(location: 0, length: selectsAll ? (view.string as NSString).length : 0))
        let clip = try #require(view.enclosingScrollView?.contentView)
        let bottom = view.frame.height - clip.bounds.height
        clip.scroll(to: NSPoint(x: 0, y: bottom))
        try #require(clip.bounds.minY > 0 && checks.pendingCount == 0)

        window.setContentSize(NSSize(width: 400, height: 1000))
        view.scroll(NSPoint(x: 0, y: bottom - 20))
        try #require(checks.pendingCount == 1)
        resizeToFit()
        finishChecks()

        #expect(checks.pendingCount == 0)
        #expect(!ComposerField.isCaretVisible(in: view))
        #expect(abs(clip.bounds.maxY - view.frame.height) < 1)
    }

    /// The live text can lay out taller than the composer measured it, as with
    /// a fallback font.
    @Test func textTallerThanAComposerAtItsHeightStillScrolls() async throws {
        let harness = try await Harness("one two three four five six seven eight nine ten eleven twelve")
        defer { harness.close() }
        let view = harness.view
        #expect(abs(harness.clip.bounds.height - harness.settledHeight) < 0.5)
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.size.width = 100
        harness.host.needsLayout = true
        try await harness.layOut()
        view.scrollRangeToVisible(view.selectedRange())

        #expect(abs(harness.clip.bounds.height - harness.settledHeight) < 0.5)
        #expect(harness.isCaretVisible)
        #expect(view.enclosingScrollView?.hasVerticalScroller == true)
    }

    /// With "Show scroll bars: Always" a scroller takes up width.
    @Test func aScrollerNeverNarrowsTextTheComposerIsResizingToFit() async throws {
        let harness = try await Harness("one\ntwo")
        defer { harness.close() }
        let scrollView = try #require(harness.view.enclosingScrollView)
        scrollView.scrollerStyle = .legacy
        try await harness.layOut()
        let width = harness.clip.bounds.width

        harness.type("\nthree")
        #expect(harness.clip.bounds.width == width)
        _ = try await harness.settle()
        #expect(harness.clip.bounds.width == width)

        var widths: Set<CGFloat> = []
        let observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: harness.clip, queue: nil) { _ in
            MainActor.assumeIsolated { _ = widths.insert(harness.clip.bounds.width) }
        }
        harness.clip.postsFrameChangedNotifications = true
        // AppKit can go back to the system's style between turns.
        scrollView.scrollerStyle = .legacy
        harness.view.insertText("", replacementRange: NSRange(location: 3, length: 4))
        _ = try await harness.settle()
        NotificationCenter.default.removeObserver(observer)
        #expect(widths == [width])

        for number in 4...20 { harness.type("\n\(number)") }
        _ = try await harness.settle()
        #expect(scrollView.hasVerticalScroller)
        #expect(harness.isCaretVisible)
    }

    /// The scroller narrows the text, so the text can need it only because
    /// it shows.
    @Test func aScrollerThatTakesUpWidthGoesOnceTheTextFits() async throws {
        let harness = try await Harness("start")
        defer { harness.close() }
        let scrollView = try #require(harness.view.enclosingScrollView)
        while harness.host.contentHeight(forWidth: harness.host.bounds.width - 10) == harness.settledHeight { harness.type(" m") }
        let line = "\n" + harness.view.string
        harness.type(String(repeating: line, count: 14))
        // The second round comes back to a text the scroller already left.
        for _ in 0..<2 {
            _ = try await harness.settle()
            // AppKit can go back to the system's style between turns.
            scrollView.scrollerStyle = .legacy
            try #require(harness.clip.bounds.width < harness.host.bounds.width)

            let removed = String(repeating: line, count: 7)
            let length = (removed as NSString).length
            harness.view.insertText("", replacementRange: NSRange(location: (harness.view.string as NSString).length - length, length: length))
            _ = try await harness.settle()

            #expect(!scrollView.hasVerticalScroller)
            #expect(harness.clip.bounds.width == harness.host.bounds.width)
            harness.type(removed)
        }
    }

    @Test func anEditThatKeepsTheHeightSchedulesNoCheck() async throws {
        let harness = try await Harness(Self.line)
        defer { harness.close() }

        harness.type("again")
        try await harness.layOut()

        #expect(harness.checks.pendingCount == 0)
    }

    // MARK: - Motion settings

    /// AppKit rounds the text view's height up while the field is between
    /// pixels, as it is through an ease. A text view taller than its text
    /// scrolls by the difference and shows a scroller.
    @Test(arguments: [0.1, 0.25, 0.6, 0.9], [false, true])
    func layingOutBetweenPixelsNeverMakesTheTextScroll(offset: CGFloat, isNonRetina: Bool) async throws {
        let harness = try await Harness("one\ntwo\nthree", windowKind: isNonRetina ? .nonRetina : .standard)
        defer { harness.close() }
        let origin = harness.host.frame.origin
        harness.host.setFrameOrigin(NSPoint(x: origin.x, y: origin.y + offset))

        harness.type(" more")
        #expect(harness.view.frame.height == harness.clip.bounds.height)
        #expect(harness.view.enclosingScrollView?.verticalScroller?.isHidden != false)

        // The text grows before the field does.
        harness.type("\nfour")
        #expect(harness.view.frame.height == harness.settledHeight)
    }

    @Test func motionSettingsTurnTheEaseOff() {
        #expect(ComposerHeightMotion.editAnimation(reducesMotion: false, animatesTypedText: true) != nil)
        #expect(ComposerHeightMotion.editAnimation(reducesMotion: true, animatesTypedText: true) == nil)
        #expect(ComposerHeightMotion.editAnimation(reducesMotion: false, animatesTypedText: false) == nil)
        #expect(ComposerHeightMotion.editAnimation(reducesMotion: false, animatesTypedText: true, slowFactor: 4) == .snappy(duration: 0.8))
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
