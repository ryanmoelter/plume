import AppKit
import QuartzCore
import SwiftUI
import Testing

@testable import Plume

/// A chip change that rewraps the composer's text, in the real field with its
/// eased height. The old text fades out over the live text, which fades in,
/// and the unchanged last lines keep their place above the field's edge.
@MainActor @Suite(.hangGuard)
struct ComposerChipCrossfadeTests {
    private typealias Harness = ComposerField.Harness
    private typealias T = ComposerChipTransition

    private static let link = "[the plan](https://claude.ai/code/artifact/0a1b2c3d-1111-4222-8333-444455556666)"
    private static let middle = "First line.\nSee \(link) today\nThird line.\nFourth line."

    /// `text` with the caret at its end, so its link shows as a chip on one
    /// line. Moving the caret into the chip wraps it onto more lines.
    private func harness(_ text: String = middle) async throws -> Harness {
        let harness = try await Harness(text, resolver: ComposerReferenceResolver(tabID: UUID(), directory: nil))
        harness.host.chipTransition.durationOverride = 600
        try #require(harness.view.referenceChips.count == 1)
        return harness
    }

    private func enterChip(_ harness: Harness) {
        let link = (harness.view.string as NSString).range(of: Self.link)
        harness.view.setSelectedRange(NSRange(location: link.location + 3, length: 0))
    }

    private func leaveChip(_ harness: Harness) {
        harness.view.setSelectedRange(NSRange(location: (harness.view.string as NSString).length, length: 0))
    }

    private func mask(_ harness: Harness) -> CALayer? { harness.clip.layer?.mask }

    private func overlay(_ harness: Harness) throws -> ComposerChipTransitionOverlay {
        try #require(ViewFinder.first(ComposerChipTransitionOverlay.self, in: harness.host))
    }

    private func edge(_ harness: Harness) throws -> ComposerFieldEdgeView {
        try #require(harness.host.chipTransition.fieldEdge?.view)
    }

    private func fade(_ layer: CALayer) -> CAKeyframeAnimation? {
        layer.animation(forKey: "opacity") as? CAKeyframeAnimation
    }

    private func expectNothingLeft(_ harness: Harness, _ location: SourceLocation = #_sourceLocation) throws {
        #expect(!harness.host.chipTransition.isRunning, sourceLocation: location)
        #expect(mask(harness) == nil, sourceLocation: location)
        #expect(!harness.host.chipTransition.hidesText, sourceLocation: location)
        #expect(try overlay(harness).isEmpty, sourceLocation: location)
        #expect(try edge(harness).pinnedAboveBottom == nil, sourceLocation: location)
        #expect(try edge(harness).layer?.sublayers?.isEmpty ?? true, sourceLocation: location)
    }

    // MARK: The fade

    /// The render server can draw a frame timed before the fades begin, so
    /// both hold their first value until then.
    @Test func bothFadesFollowTheHeightAndHoldTheirStart() async throws {
        let harness = try await harness()
        defer { harness.close() }
        enterChip(harness)

        let out = try #require(try overlay(harness).content.sublayers)
        let fadesOut = out.compactMap(fade)
        let fadesIn = try #require(mask(harness)?.sublayers).compactMap(fade)
        #expect(fadesOut.count == out.count)
        #expect(!fadesOut.isEmpty)
        #expect(!fadesIn.isEmpty)
        #expect(fadesOut.allSatisfy { $0.values as? [Double] == ComposerHeightMotion.crossfadeProgress.map { 1 - $0 } })
        #expect(fadesIn.allSatisfy { $0.values as? [Double] == ComposerHeightMotion.crossfadeProgress })
        let all = fadesOut + fadesIn
        #expect(all.allSatisfy { $0.fillMode == .backwards })
        #expect(Set(all.map(\.beginTime)).count == 1)
        #expect(Set(all.map(\.duration)) == [600])
        #expect(all.allSatisfy { $0.calculationMode == .linear && $0.timingFunction == nil })
    }

    @Test func theFadesProgressIsEvenAboutItsMiddle() {
        let progress = ComposerHeightMotion.crossfadeProgress
        #expect(progress.first == 0)
        #expect(progress.last == 1)
        #expect(zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(zip(progress, progress.reversed()).allSatisfy { abs($0 + $1 - 1) < 0.01 })
    }

    /// The mask covers the live text above the last lines once: a gap would
    /// hide text, and two layers on one spot would show it before its fade.
    /// The last lines draw elsewhere, so the mask leaves them out.
    @Test(arguments: [true, false])
    func theMaskShowsEachPlaceOnce(growing: Bool) async throws {
        let harness = try await harness()
        defer { harness.close() }
        try await start(harness, growing: growing)

        let mask = try #require(mask(harness))
        let layers = try #require(mask.sublayers).map(\.frame)
        let tail = try #require(harness.host.chipTransition.lastReflow?.tail)
        let shown = CGRect(x: 0, y: 0, width: harness.clip.bounds.width, height: tail.newTop)
        var covered: CGFloat = 0
        for (index, layer) in layers.enumerated() {
            let part = layer.intersection(shown)
            if !part.isNull { covered += part.width * part.height }
            #expect(!layers.dropFirst(index + 1).contains { !$0.intersection(layer).isEmpty })
        }
        #expect(layers.allSatisfy { $0.maxY <= tail.newTop + 0.5 })
        #expect(abs(covered - shown.width * shown.height) < shown.width)
    }

    /// Starts a crossfade that makes the text taller or shorter, from rest.
    private func start(_ harness: Harness, growing: Bool) async throws {
        if growing {
            enterChip(harness)
        } else {
            harness.host.chipTransition.durationOverride = 0
            enterChip(harness)
            _ = try await harness.settle()
            harness.host.chipTransition.finish()
            harness.host.chipTransition.durationOverride = 600
            leaveChip(harness)
        }
        try #require(harness.host.chipTransition.isRunning)
        try #require(harness.host.chipTransition.lastReflow != nil)
    }

    /// The composer takes its new height, eases and redraws while the fade
    /// runs, and none of that ends it.
    @Test(arguments: [true, false])
    func theFadeOutlivesTheResizeItCauses(growing: Bool) async throws {
        let harness = try await harness()
        defer { harness.close() }
        let height = harness.host.bounds.height
        try await start(harness, growing: growing)

        let samples = try await harness.settle()
        harness.host.viewDidChangeBackingProperties()
        try await harness.layOut()

        #expect((harness.host.bounds.height > height) == growing)
        #expect(samples.count > 1)
        #expect(harness.host.chipTransition.isRunning)
        #expect(mask(harness) != nil)
        #expect(try !overlay(harness).isEmpty)
    }

    // MARK: The last lines

    @Test(arguments: [true, false])
    func theLastLinesStayAboveTheEdgeAndEndWhereTheTextIs(growing: Bool) async throws {
        let harness = try await harness()
        defer { harness.close() }
        try await start(harness, growing: growing)
        let edge = try edge(harness)
        let distance = try #require(edge.pinnedAboveBottom)
        let tail = try #require(harness.host.chipTransition.lastReflow?.tail)

        _ = try await harness.settle()

        #expect(edge.pinnedAboveBottom == distance)
        let pinned = try #require(edge.layer?.sublayers?.first)
        let live = harness.view.convert(NSPoint(x: 0, y: tail.newTop), to: edge).y
        #expect(abs(pinned.frame.minY - live) <= 0.5)
    }

    /// The changing text would otherwise show through the lines pinned over it.
    @Test(arguments: [true, false])
    func theChangingTextStopsAtTheLastLines(growing: Bool) async throws {
        let harness = try await harness()
        defer { harness.close() }
        try await start(harness, growing: growing)
        let edge = try edge(harness)
        for _ in 0..<10 {
            harness.content.layoutSubtreeIfNeeded()
            let top = try #require(edge.layer?.sublayers?.first).frame.minY
            let mask = try #require(mask(harness))
            let maskBottom = harness.view.convert(NSPoint(x: 0, y: mask.bounds.maxY), to: edge).y
            let overlay = try overlay(harness)
            let overlayBottom = overlay.convert(NSPoint(x: 0, y: overlay.bounds.maxY), to: edge).y
            #expect(abs(maskBottom - top) < 0.01)
            #expect(abs(overlayBottom - top) < 0.01)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func turningBackMidEaseKeepsTheLastLinesInPlace() async throws {
        let harness = try await harness()
        defer { harness.close() }
        harness.draft.crossfadeAnimation = .linear(duration: 600)
        try await harness.layOut()
        enterChip(harness)
        try await harness.layOut()
        let edge = try edge(harness)
        let before = try #require(edge.layer?.sublayers?.first).frame.minY

        leaveChip(harness)

        #expect(harness.host.chipTransition.isRunning)
        let after = try #require(edge.layer?.sublayers?.first).frame.minY
        #expect(abs(after - before) <= 0.5)
    }

    /// The height eases between pixels. Lines that followed it off the pixel
    /// grid would shimmer.
    @Test func theLastLinesStayOnOnePixelOfTheWindow() async throws {
        let harness = try await harness()
        defer { harness.close() }
        harness.draft.crossfadeAnimation = .linear(duration: 10)
        try await start(harness, growing: true)
        let edge = try edge(harness)
        var tops: Set<CGFloat> = []
        var heights: Set<CGFloat> = []
        while heights.count < 5 {
            try await harness.layOut(turns: 1)
            let pinned = try #require(edge.layer?.sublayers?.first)
            let y = edge.convert(NSPoint(x: 0, y: pinned.frame.minY), to: nil).y * harness.window.backingScaleFactor
            tops.insert(y.rounded())
            heights.insert(edge.bounds.height)
            #expect(abs(y - y.rounded()) < 0.001)
        }
        #expect(tops.count == 1)
    }

    /// Selecting everything collapses the link and covers the last line's
    /// chip in one step, so the fade starts as the chip becomes selected.
    @Test func aChipSelectedAsTheFadeStartsShowsInTheLastLines() async throws {
        let harness = try await Harness(Self.middle + "\nhttps://github.com/o/r/pull/7 ", resolver: ComposerReferenceResolver(tabID: UUID(), directory: nil))
        defer { harness.close() }
        enterChip(harness)
        _ = try await harness.settle()
        harness.host.chipTransition.finish()
        harness.host.chipTransition.durationOverride = 600

        harness.view.selectAll(nil)

        let tail = try #require(harness.host.chipTransition.lastReflow?.tail)
        let icon = try #require(harness.view.visibleReferenceChips.last).iconRect
        try #require(icon.minY > tail.newTop)
        let contents = try #require(try edge(harness).layer?.sublayers?.first?.contents)
        let image = NSBitmapImageRep(cgImage: contents as! CGImage)
        let scale = harness.window.backingScaleFactor
        var brightness: [CGFloat] = []
        for x in Int(icon.minX * scale)..<Int(icon.maxX * scale) {
            for y in Int((icon.minY - tail.newTop) * scale)..<Int((icon.maxY - tail.newTop) * scale) {
                brightness.append(try #require(image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)).brightnessComponent)
            }
        }
        #expect(try #require(brightness.max()) - #require(brightness.min()) > 0.15)
    }

    // MARK: The caret

    /// A draft with a chip whose change moves the last lines, fading with the
    /// caret in them.
    private func fadeWithCaret(_ text: String = Self.middle, caretAt location: Int? = nil, affinity: NSSelectionAffinity = .downstream) async throws -> Harness {
        let harness = try await Harness(text, resolver: ComposerReferenceResolver(tabID: UUID(), directory: nil), windowKind: .key)
        enterChip(harness)
        _ = try await harness.settle()
        harness.host.chipTransition.finish()
        harness.host.chipTransition.durationOverride = 600
        let caret = NSRange(location: location ?? (harness.view.string as NSString).length, length: 0)
        harness.view.setSelectedRanges([NSValue(range: caret)], affinity: affinity, stillSelecting: false)
        try #require(harness.host.chipTransition.isRunning)
        return harness
    }

    private func setKey(_ harness: Harness, _ isKey: Bool) throws {
        try #require(harness.window as? ComposerField.KeyWindow).isKey = isKey
        harness.view.updateInsertionPointStateAndRestartTimer(true)
    }

    private func caretCopies(_ harness: Harness) throws -> [NSTextInsertionIndicator] {
        try edge(harness).subviews.compactMap { $0 as? NSTextInsertionIndicator }
    }

    private func liveCaret(_ harness: Harness) throws -> NSTextInsertionIndicator {
        try #require(harness.view.subviews.compactMap { $0 as? NSTextInsertionIndicator }.first)
    }

    /// The mask hides the text view's own caret with the live last lines.
    @Test func aCaretInTheLastLinesShowsWithThem() async throws {
        let harness = try await fadeWithCaret()
        defer { harness.close() }
        _ = try await harness.settle()

        let caret = try #require(try caretCopies(harness).first)
        #expect(caret.displayMode == .visible)
        let live = try liveCaret(harness)
        let expected = live.convert(live.bounds, to: try edge(harness))
        #expect(abs(caret.frame.minX - expected.minX) < 0.01)
        #expect(abs(caret.frame.minY - expected.minY) <= 0.5)
        #expect(live.alphaValue == 0)
        harness.host.chipTransition.finish()
        #expect(try edge(harness).subviews.isEmpty)
        #expect(live.alphaValue == 1)
    }

    /// The place where a line wraps is both its end and the next line's start.
    @Test func aCaretAtASoftWrapShowsOnItsOwnLine() async throws {
        let words = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen"
        let text = Self.middle + "\n" + words
        let probe = try await harness(text)
        probe.view.setSelectedRange(NSRange(location: (text as NSString).length - (words as NSString).length, length: 0))
        probe.view.moveToEndOfLine(nil)
        let wrap = probe.view.selectedRange().location
        probe.close()
        try #require(wrap < (text as NSString).length)

        let harness = try await fadeWithCaret(text, caretAt: wrap, affinity: .upstream)
        defer { harness.close() }
        _ = try await harness.settle()

        let copies = try caretCopies(harness)
        #expect(copies.count == 1)
        let caret = try #require(copies.first)
        let live = try liveCaret(harness)
        try #require(live.frame.minX > 200)
        #expect(caret.frame.minX > 200)
        #expect(abs(caret.frame.minY - live.convert(live.bounds, to: try edge(harness)).minY) <= 0.5)
    }

    enum FocusLoss: CaseIterable { case firstResponder, keyWindow }

    @Test(arguments: FocusLoss.allCases)
    func theCaretGoesWithTheComposersFocus(_ loss: FocusLoss) async throws {
        let harness = try await fadeWithCaret()
        defer { harness.close() }
        try #require(try caretCopies(harness).count == 1)
        switch loss {
        case .firstResponder:
            harness.window.makeFirstResponder(nil)
        case .keyWindow:
            try setKey(harness, false)
        }
        #expect(harness.host.chipTransition.isRunning)
        #expect(try caretCopies(harness).isEmpty)
        #expect(harness.view.subviews.compactMap { $0 as? NSTextInsertionIndicator }.allSatisfy { $0.alphaValue == 1 })
    }

    /// The selection doesn't change, so AppKit has no reason to touch the
    /// caret during the fade.
    @Test(arguments: [true, false])
    func aTitleLandingShowsACaretOnlyInAFocusedComposer(isFocused: Bool) async throws {
        let (landing, land) = AsyncStream<Void>.makeStream()
        let store = ReferenceChipStore(dependencies: .init(
            linearIssue: { _ in nil },
            wantLinear: { _, _ in },
            pullRequests: { keys in
                for await _ in landing { break }
                return Dictionary(uniqueKeysWithValues: keys.map {
                    ($0, .found(.init(number: $0.number, title: "Fix it", state: .open, isDraft: false)))
                })
            },
            fileKinds: { _ in [:] },
            sleep: { _ in },
            now: { Date() }
        ))
        let harness = try await Harness("", resolver: ComposerReferenceResolver(tabID: UUID(), directory: nil), store: store, windowKind: .key)
        defer { harness.close() }
        let coordinator = try #require(harness.view.composerCoordinator)
        coordinator.referenceLookupDelay = .zero
        harness.type("Please read all of the notes [some very long link text that wraps](https://github.com/o/r/pull/7) before the end.\nLast line.")
        _ = try await harness.settle()
        harness.host.chipTransition.finish()
        harness.host.chipTransition.durationOverride = 600
        try setKey(harness, isFocused)

        land.finish()
        await coordinator.linkSource.settled()
        for _ in 0..<20 where !harness.host.chipTransition.isRunning { try await harness.layOut(turns: 1) }

        #expect(try edge(harness).pinnedAboveBottom != nil)
        #expect(try liveCaret(harness).isHidden == !isFocused)
        #expect(try caretCopies(harness).count == (isFocused ? 1 : 0))
    }

    /// A shrunk composer is shorter than the text fading out.
    @Test func textFadingOutShowsPastAComposerThatShrank() async throws {
        let harness = try await harness("First line.\nSee \(Self.link) ")
        defer { harness.close() }
        try await start(harness, growing: false)
        try await harness.layOut()

        let overlay = try overlay(harness)
        #expect(overlay.frame.height > harness.host.bounds.height)
        let top = overlay.convert(NSPoint.zero, to: harness.content).y
        let clipTop = harness.clip.convert(NSPoint(x: 0, y: harness.clip.bounds.minY), to: harness.content).y
        #expect(abs(top - clipTop) < 0.5)
    }

    enum LongDraftChange: CaseIterable { case growingToTheMaximum, opening, closing }

    /// Lines the composer can't show get no layers, and every line it can
    /// still fades, one that a change brings into view included.
    @Test(arguments: LongDraftChange.allCases)
    func aDraftPastTheMaximumHeightFadesOnlyWhatShows(_ change: LongDraftChange) async throws {
        func fade(lines: Int) async throws -> Int {
            let below = (3...lines).map { "Line \($0)" }.joined(separator: "\n")
            let harness = try await harness("Line 1\nSee \(Self.link) today and tomorrow and then again next week\n" + below)
            defer { harness.close() }
            harness.host.chipTransition.durationOverride = 0
            harness.view.setSelectedRange(NSRange(location: 0, length: 0))
            harness.view.scrollRangeToVisible(NSRange(location: 0, length: 0))
            if change == .closing { enterChip(harness) }
            _ = try await harness.settle()
            harness.host.chipTransition.finish()
            harness.host.chipTransition.durationOverride = 600
            let height = harness.host.bounds.height

            if change == .closing { harness.view.setSelectedRange(NSRange(location: 0, length: 0)) } else { enterChip(harness) }

            let reflow = try #require(harness.host.chipTransition.lastReflow)
            let layers = try #require(mask(harness)?.sublayers).count + (try #require(try overlay(harness).content.sublayers).count)
            _ = try await harness.settle()
            let growth = harness.host.bounds.height - height
            #expect(change == .growingToTheMaximum ? growth > 5 : abs(growth) < 1)
            try #require(harness.view.frame.height > harness.clip.bounds.height + 1)
            let fadeEnd = try #require(reflow.fadingIn.map(\.maxY).max())
            #expect(fadeEnd >= harness.clip.bounds.maxY - 0.5)
            return layers
        }

        if change == .growingToTheMaximum {
            _ = try await fade(lines: 9)
        } else {
            #expect(try await fade(lines: 300) == fade(lines: 40))
        }
    }

    /// Only lines out of view move, and the chip's own line still changes.
    @Test(arguments: [true, false])
    func aChipOnTheLastShownLineFadesWhenOnlyLinesBelowRewrap(opening: Bool) async throws {
        func lines(_ range: ClosedRange<Int>) -> String { range.map { "Line \($0)" }.joined(separator: "\n") }
        let harness = try await harness("\(lines(1...20))\nSee \(Self.link) today\n\(lines(22...40))")
        defer { harness.close() }
        let view = harness.view
        harness.host.chipTransition.durationOverride = 0
        view.setSelectedRange(NSRange(location: 0, length: 0))
        if !opening { enterChip(harness) }
        _ = try await harness.settle()
        let layout = try #require(view.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        let start = (view.string as NSString).range(of: "See ").location
        let location = try #require(layout.location(layout.documentRange.location, offsetBy: start))
        let fragment = try #require(layout.textLayoutFragment(for: location))
        let line = try #require(fragment.textLineFragments.first).typographicBounds
            .offsetBy(dx: 0, dy: fragment.layoutFragmentFrame.minY + view.textContainerOrigin.y)
        harness.clip.scroll(to: NSPoint(x: 0, y: line.maxY - 2 - harness.clip.bounds.height))
        harness.host.chipTransition.finish()
        harness.host.chipTransition.durationOverride = 600
        try #require(abs(harness.clip.bounds.maxY - (line.maxY - 2)) < 1)

        if opening { enterChip(harness) } else { view.setSelectedRange(NSRange(location: 0, length: 0)) }

        let reflow = try #require(harness.host.chipTransition.lastReflow)
        #expect(harness.host.chipTransition.isRunning)
        for regions in [reflow.fadingOut, reflow.fadingIn] {
            #expect(regions.count == 1)
            #expect(regions.contains { $0.minY <= line.midY && $0.maxY >= line.midY })
        }
    }

    // MARK: What ends it

    enum Interruption: CaseIterable {
        case typing, sending, scrolling, resizing, switchingTabs
    }

    @Test(arguments: Interruption.allCases)
    func anythingElseEndsItAtOnce(_ interruption: Interruption) async throws {
        let harness = try await harness()
        defer { harness.close() }
        enterChip(harness)
        try await harness.layOut(turns: 2)
        try #require(harness.host.chipTransition.isRunning)

        switch interruption {
        case .typing:
            harness.type("x")
        case .sending:
            harness.draft.markdown = ""
            try await harness.layOut()
            #expect(harness.view.string.isEmpty)
        case .scrolling:
            harness.clip.setBoundsOrigin(NSPoint(x: 0, y: harness.clip.bounds.minY + 5))
            harness.host.needsLayout = true
            harness.host.layoutSubtreeIfNeeded()
        case .resizing:
            harness.draft.width = 360
            try await harness.layOut()
            try #require(harness.host.bounds.width == 370)
        case .switchingTabs:
            let transition = harness.host.chipTransition
            harness.window.contentView = nil
            #expect(!transition.isRunning)
        }

        try expectNothingLeft(harness)
    }

    @Test(arguments: [true, false])
    func itEndsWithNothingLeftOver(growing: Bool) async throws {
        let harness = try await harness()
        defer { harness.close() }
        try await start(harness, growing: growing)
        _ = try await harness.settle()
        harness.host.chipTransition.finish()
        try await harness.layOut()

        try expectNothingLeft(harness)
        let clip = harness.host.convert(harness.clip.frame, from: harness.clip.superview)
        #expect(try overlay(harness).frame == clip)
    }

    // MARK: Its own end

    enum End: CaseIterable {
        /// The fades end first, so the field's edge arriving ends it.
        case edgeArrivesLast
        case fadesEndLast
        case fallback
    }

    @Test(arguments: End.allCases, [true, false])
    func itEndsOnItsOwnWhereTheTextIs(_ end: End, growing: Bool) async throws {
        let harness = try await harness()
        defer { harness.close() }
        let transition = harness.host.chipTransition
        let fallback = ManualTimeoutScheduler()
        transition.fallbackScheduler = fallback
        var fadesDidEnd: (() -> Void)?
        transition.onAnimationsEnd = { fadesDidEnd = $0 }
        try await start(harness, growing: growing)
        let edge = try edge(harness)
        let tail = try #require(transition.lastReflow?.tail)
        var lastTop = try #require(edge.layer?.sublayers?.first).frame.minY
        let move = edge.onMove
        edge.onMove = {
            lastTop = $0
            move?($0)
        }
        let endFades = try #require(fadesDidEnd)

        if end == .edgeArrivesLast {
            endFades()
            #expect(transition.isRunning)
            while transition.isRunning {
                harness.content.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(1))
            }
        } else {
            _ = try await harness.settle()
            #expect(transition.isRunning)
            if end == .fadesEndLast { endFades() } else { fallback.advance(by: .seconds(600) + ComposerChipTransitionController.fallbackDelay) }
        }

        try expectNothingLeft(harness)
        _ = try await harness.settle()
        let live = harness.view.convert(NSPoint(x: 0, y: tail.newTop), to: edge).y
        #expect(abs(lastTop - live) <= 0.5)
    }

    // MARK: When it doesn't run

    /// The composer shows only some of a draft past its maximum height.
    @Test func deletingAChipInALongDraftThatRewrapsNothingDoesNotFade() async throws {
        let below = (4...20).map { "Line \($0)" }.joined(separator: "\n")
        let harness = try await harness("Line 1\nLine 2\nSee \(Self.link) \n" + below)
        defer { harness.close() }
        harness.host.chipTransition.durationOverride = 0
        harness.view.scrollRangeToVisible(NSRange(location: 0, length: 0))
        harness.view.setSelectedRange((harness.view.string as NSString).range(of: Self.link))
        _ = try await harness.settle()
        harness.host.chipTransition.finish()
        harness.host.chipTransition.durationOverride = 600
        try #require(harness.view.referenceChips.count == 1)
        try #require(harness.clip.bounds.maxY < harness.view.frame.height)

        harness.view.deleteBackward(nil)

        #expect(harness.view.referenceChips.isEmpty)
        #expect(harness.host.chipTransition.lastReflow == nil)
        try expectNothingLeft(harness)
    }

    @Test func aHeightThatDoesNotEaseChangesTheTextAtOnce() async throws {
        let harness = try await harness()
        defer { harness.close() }
        harness.draft.animation = nil
        harness.draft.crossfadeAnimation = nil
        try await harness.layOut()
        let height = harness.host.bounds.height

        enterChip(harness)
        try expectNothingLeft(harness)
        try await harness.layOut()

        #expect(harness.host.bounds.height > height)
        try expectNothingLeft(harness)
    }

    @Test func aChangeThatKeepsItsLinesStillSlides() async throws {
        let harness = try await harness("See https://github.com/acme/widgets/pull/12 ")
        defer { harness.close() }
        harness.view.setSelectedRange(NSRange(location: 10, length: 0))

        #expect(harness.host.chipTransition.isRunning)
        #expect(harness.host.chipTransition.lastSlides != nil)
        #expect(harness.host.chipTransition.lastReflow == nil)
        #expect(mask(harness) == nil)
        #expect(harness.host.chipTransition.hidesText)
    }

    @Test func theFadeTakesAsLongAsTheHeight() {
        #expect(ComposerHeightMotion.crossfadeAnimation(reducesMotion: false, animatesChatMotion: true, slowFactor: 1)
            == .easeInOut(duration: ComposerHeightMotion.crossfadeDuration))
        #expect(ComposerHeightMotion.crossfadeAnimation(reducesMotion: true, animatesChatMotion: true) == nil)
        #expect(ComposerHeightMotion.crossfadeAnimation(reducesMotion: false, animatesChatMotion: false) == nil)
    }

    // MARK: Which ease a height change takes

    @Test(arguments: [true, false])
    func aChipChangeEasesTheHeightWithItsFadeAndAnEditDoesNot(isChipChange: Bool) async throws {
        let harness = try await harness()
        defer { harness.close() }
        let start = harness.sample().fieldTop
        let (quick, still) = (Animation.linear(duration: 0.02), Animation.linear(duration: 6000))
        harness.draft.animation = isChipChange ? still : quick
        harness.draft.crossfadeAnimation = isChipChange ? quick : still
        try await harness.layOut()

        if isChipChange { enterChip(harness) } else { harness.type("\nfour") }

        _ = try await harness.settle()
        #expect(abs(harness.sample().fieldTop - start) > 5)
    }

    @Test func typingDuringAChipsEaseMovesTheHeightOnFromWhereItIs() async throws {
        let harness = try await harness()
        defer { harness.close() }
        harness.draft.crossfadeAnimation = .easeInOut(duration: 2)
        try await harness.layOut()
        try await start(harness, growing: true)
        let end = harness.sample().fieldTop
        while abs(harness.sample().fieldTop - end) < 4 { try await harness.layOut(turns: 1) }
        let before = harness.sample().fieldTop

        harness.view.setSelectedRange(NSRange(location: (harness.view.string as NSString).length, length: 0))
        harness.type("\nfour")
        harness.content.layoutSubtreeIfNeeded()
        #expect(abs(harness.sample().fieldTop - before) < 2)
        try expectNothingLeft(harness)

        _ = try await harness.settle()
    }
}
