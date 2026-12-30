import AppKit
import simd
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
        host.chipTransition.reducesMotionOverride = false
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
        values(rep, columns: 0..<rep.pixelsWide, rows: 0..<rep.pixelsHigh, \.alphaComponent)
    }

    private static func values<Value>(_ rep: NSBitmapImageRep, columns: Range<Int>, rows: Range<Int>, _ value: (NSColor) -> Value) -> [[Value]] {
        rows.map { y in columns.map { x in value(rep.colorAt(x: x, y: y) ?? .clear) } }
    }

    @Test func aCaretEnteringAChipCapturesGlyphsAndHidesTheTextView() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        try enterChip(harness)

        #expect(harness.view.referenceChips.isEmpty)
        #expect(harness.transition.captureCount == 2)
        #expect(harness.transition.lastSlides != nil)
        #expect(harness.transition.isRunning)
        #expect(harness.transition.hidesText)
        #expect(!harness.overlay.isEmpty)
        #expect(harness.view.textLayoutManager != nil)
    }

    /// The overlay's layers at their model values beside the live text
    /// view, as alpha per pixel, for the rows above `maxY`.
    private func compareOverlay(_ harness: Harness, above maxY: CGFloat? = nil, tolerance: CGFloat = 0.5, _ value: (NSColor) -> CGFloat = \.alphaComponent) throws -> (inked: Int, mismatched: Int) {
        let (live, got, rect) = try renders(harness, value)
        let scale = CGFloat(live[0].count) / rect.width
        let rows = maxY.map { Int((($0 - rect.minY) * scale).rounded(.down)) } ?? live.count
        var inked = 0
        var mismatched = 0
        for (y, row) in live.prefix(max(0, rows)).enumerated() {
            for x in row.indices {
                if row[x] > 0.3 { inked += 1 }
                if abs(row[x] - got[y][x]) > tolerance { mismatched += 1 }
            }
        }
        return (inked, mismatched)
    }

    /// `region`, in the text view's coordinates, limits what is read back.
    private func renders<Value>(_ harness: Harness, in region: CGRect? = nil, _ value: (NSColor) -> Value) throws -> (live: [[Value]], overlay: [[Value]], rect: CGRect) {
        let view = harness.view
        // On whole points, which are also whole pixels of the text view.
        let rect = view.visibleRect.integral
        let expected = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: expected)

        let overlay = harness.overlay
        // In the capture's color space, or every color comes out shifted.
        let rendered = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: expected.pixelsWide, pixelsHigh: expected.pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )?.retagging(with: expected.colorSpace))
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

        let read = rect.intersection(region?.integral ?? rect)
        let columns = Int((read.minX - rect.minX) * scale)..<Int((read.maxX - rect.minX) * scale)
        let rows = Int((read.minY - rect.minY) * scale)..<Int((read.maxY - rect.minY) * scale)
        return (
            Self.values(expected, columns: columns, rows: rows, value),
            Self.values(rendered, columns: columns, rows: rows, value),
            read
        )
    }

    /// At their final values the pieces draw what the live text view draws,
    /// which proves the crops land where they came from.
    @Test func theOverlayAtRestDrawsTheTextView() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        try enterChip(harness)
        try #require(harness.transition.isRunning)

        let (inked, mismatched) = try compareOverlay(harness)
        #expect(inked > 50)
        #expect(Double(mismatched) < Double(inked) * 0.1, "mismatched \(mismatched) of \(inked) inked pixels")
    }

    @Test func theOverlayAtRestDrawsASelectedChip() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        harness.setText(Self.text, caret: (Self.text as NSString).length)
        harness.host.layoutSubtreeIfNeeded()
        harness.view.setSelectedRange(NSRange(location: 0, length: (Self.text as NSString).length))
        let resolver = try #require(harness.coordinator.referenceResolver)
        resolver.resolver.remember(
            ResolvedMention(target: "https://linear.app/p/issue/PLUME-1", title: "Add chips", state: .linear(.started, progress: .half, colorHex: "#f2c94c")),
            for: .linear(identifier: "PLUME-1"),
            tabID: resolver.tabID
        )
        harness.coordinator.restyle()
        try #require(harness.view.referenceChips.first?.title == "Add chips")
        try #require(harness.transition.lastSlides != nil)
        try #require(harness.view.selectedRange().length > 0)

        // The wash is the accent color, which differs between Macs, so the
        // pixels it covers are those that change when the text view leaves it out.
        let color: (NSColor) -> SIMD4<Double> = {
            guard let color = $0.usingColorSpace(.deviceRGB) else { return .zero }
            return SIMD4(color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent)
        }
        let metrics = try #require(harness.view.markdownMetrics)
        let chip = try #require(ComposerDecorations.rects(in: harness.view, metrics: metrics).referenceChips.first)
        let chipRect = chip.rects.reduce(CGRect.null) { $0.union($1) }
        let (live, got, rect) = try renders(harness, in: chipRect, color)
        harness.view.drawsChipWashes = false
        let unwashed = try renders(harness, in: chipRect, color).live
        harness.view.drawsChipWashes = true
        var washed = 0
        var dropped = 0
        for y in live.indices {
            for x in live[y].indices where simd_distance(live[y][x], unwashed[y][x]) > 0.02 {
                washed += 1
                // Nearest, because the capture shifts colors a little.
                if simd_distance(got[y][x], unwashed[y][x]) <= simd_distance(got[y][x], live[y][x]) { dropped += 1 }
            }
        }
        let chipArea = chip.rects.reduce(0) { $0 + $1.width * $1.height }
        let scale = CGFloat(live[0].count) / rect.width
        // Less than the whole chip, whose icon and title cover some of it.
        #expect(CGFloat(washed) > chipArea * scale * scale * 0.5, "\(washed) washed pixels at scale \(scale)")
        #expect(Double(dropped) < Double(washed) * 0.1, "dropped \(dropped) of \(washed) washed pixels at scale \(scale)")
    }

    /// The lines above a change are never animated, so the overlay draws
    /// them from the start exactly as the text view does.
    @Test func linesAboveTheChangeStayDrawn() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        let text = "First line of the draft.\nSecond line of it.\nThird line, still prose.\nTracked in @PLUME-1 for now."
        harness.setText(text, caret: (text as NSString).length)
        harness.host.layoutSubtreeIfNeeded()
        try #require(harness.view.referenceChips.first?.title != nil)
        harness.view.setSelectedRange(NSRange(location: (text as NSString).range(of: "PLUME").location + 2, length: 0))
        try #require(harness.transition.isRunning)

        let changedTop = try #require(harness.transition.lastSlides?.map(\.hole.minY).min())
        let (inked, mismatched) = try compareOverlay(harness, above: changedTop)
        #expect(inked > 300)
        #expect(Double(mismatched) < Double(inked) * 0.02, "mismatched \(mismatched) of \(inked) inked pixels")
    }

    /// The lowest row with ink in the live text view, right of `minX`, as a
    /// depth below `y` in points.
    private func inkDepth(_ harness: Harness, below y: CGFloat, rightOf minX: CGFloat) throws -> CGFloat {
        let rect = harness.view.visibleRect
        let rep = try #require(harness.view.bitmapImageRepForCachingDisplay(in: rect))
        harness.view.cacheDisplay(in: rect, to: rep)
        let scale = CGFloat(rep.pixelsWide) / rect.width
        let rows = Self.alphas(rep)
        let last = rows.lastIndex { $0.dropFirst(Int((minX - rect.minX) * scale)).contains { $0 > 0.02 } } ?? 0
        return CGFloat(last + 1) / scale - (y - rect.minY)
    }

    @Test(arguments: [11, 12, 13, 14, 15, 16, 18, 20] as [CGFloat])
    func aSlidingLineTakesItsDescendersAlong(fontSize: CGFloat) async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        let text = "See @PLUME-1 gypq"
        harness.box.text = text
        harness.coordinator.apply(text: text, fontSize: fontSize, to: harness.view, caret: (text as NSString).length)
        harness.host.layoutSubtreeIfNeeded()
        harness.view.setSelectedRange(NSRange(location: 7, length: 0))
        let hole = try #require(harness.transition.lastSlides?.first?.hole)
        let depth = try inkDepth(harness, below: hole.maxY, rightOf: hole.minX)
        #expect(depth <= 0, "ink reaches \(depth) pt below the hole")
    }

    /// Moving the caret from one line's chip to the next line's turns the
    /// first to a chip and the second to text at once.
    @Test func twoChangedLinesInARowDrawTheTextViewAtRest() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        let text = "Try @PLUME-1 gypq\nAnd @PLUME-1 gypq"
        harness.setText(text, caret: 7)
        harness.host.layoutSubtreeIfNeeded()
        harness.view.setSelectedRange(NSRange(location: 25, length: 0))
        try #require(harness.transition.isRunning)
        try #require(harness.transition.lastSlides?.count == 2)

        let (inked, mismatched) = try compareOverlay(harness, tolerance: 0.02)
        #expect(inked > 300)
        #expect(Double(mismatched) < Double(inked) * 0.02, "mismatched \(mismatched) of \(inked) inked pixels")
    }

    private func titleArrives(_ harness: Harness) throws {
        let resolver = try #require(harness.coordinator.referenceResolver)
        resolver.resolver.remember(
            ResolvedMention(target: "x", title: "A title that arrives", state: .linear(.started, progress: .half, colorHex: "#f2c94c")),
            for: .linear(identifier: "PLUME-2"),
            tabID: resolver.tabID
        )
        harness.coordinator.restyle()
        try #require(harness.transition.isRunning)
    }

    /// A chip that stays a chip keeps one wash, which resizes with rounded
    /// ends, and only what is drawn over it crossfades.
    @Test func aTitleArrivingResizesOneWash() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        harness.coordinator.referenceLookupDelay = .seconds(600)
        let text = "See @PLUME-2 gypq"
        harness.setText(text, caret: 0)
        harness.host.layoutSubtreeIfNeeded()
        func washRect() throws -> CGRect { try #require(harness.view.visibleReferenceChips.first?.rects.first) }
        try #require(harness.view.referenceChips.first?.title == nil)
        let old = try washRect()
        try titleArrives(harness)
        let new = try washRect()

        let washes = (harness.overlay.content.sublayers ?? []).filter { $0.cornerRadius > 0 }
        #expect(washes.count == 1)
        let wash = try #require(washes.first)
        #expect(wash.animation(forKey: "opacity") == nil)
        #expect(abs(wash.frame.minX - new.minX) < 0.1 && abs(wash.frame.width - new.width) < 0.1, "\(wash.frame) \(new)")
        #expect(wash.frame.minY == new.minY && wash.frame.height == new.height)
        let width = try #require(wash.animation(forKey: "bounds.size.width") as? CABasicAnimation)
        #expect(abs(try #require(width.fromValue as? CGFloat) - old.width) < 0.1)

        let (inked, mismatched) = try compareOverlay(harness, tolerance: 0.02)
        #expect(inked > 50)
        #expect(mismatched < 40, "mismatched \(mismatched) of \(inked) inked pixels")
    }

    /// Each pixel row of a wash is drawn once, also where a line meets a
    /// wash on the next one, and with the composer between two pixels.
    @Test(arguments: [
        "See @PLUME-2 gypq",
        "@PLUME-2 gypq\nSee what comes after @PLUME-2 gypq",
        "See what comes after @PLUME-2 gypq\n@PLUME-2 gypq",
        "See @PLUME-2 gypq\nSee it, @PLUME-1 gypq",
    ], [0, 0.25] as [CGFloat])
    func aSlidingWashHasNoDarkerRow(text: String, offset: CGFloat) async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        harness.window.contentView = container
        container.addSubview(harness.host)
        harness.host.frame = NSRect(x: offset, y: offset, width: 380, height: 100)
        harness.coordinator.referenceLookupDelay = .seconds(600)
        harness.setText(text, caret: 0)
        harness.host.layoutSubtreeIfNeeded()
        try titleArrives(harness)

        let (live, overlay, _) = try renders(harness, \.alphaComponent)
        let rows = zip(live, overlay).enumerated().filter { _, row in
            // Ink fringes shift by a fraction of a pixel, a wash's row doesn't.
            zip(row.0, row.1).filter { abs($0 - $1) > 0.02 }.count > 40
        }
        #expect(rows.isEmpty, "rows \(rows.map(\.offset))")
    }

    @Test func resizingTheComposerEndsTheSlide() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        try enterChip(harness)
        try #require(harness.transition.isRunning)

        harness.host.setFrameSize(NSSize(width: 400, height: 120))
        harness.host.layoutSubtreeIfNeeded()

        #expect(!harness.transition.isRunning)
        #expect(!harness.transition.hidesText)
        #expect(harness.overlay.isEmpty)
    }

    @Test func aColorOnlyRestyleKeepsTheSlide() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        let text = "See @PLUME-1 here.\nAnd @PLUME-1 there."
        harness.setText(text, caret: (text as NSString).length)
        harness.host.layoutSubtreeIfNeeded()
        harness.view.setSelectedRange(NSRange(location: (text as NSString).range(of: "PLUME").location + 2, length: 0))
        try #require(harness.transition.isRunning)
        let chips = harness.view.referenceChips
        try #require(chips.count == 1)

        harness.coordinator.referencePalette = ReferenceChipPalette(colors: Palette(colorScheme: .light, definitions: nil), colorScheme: .light, linearStrategy: .themePalette)
        harness.coordinator.apply(text: text, fontSize: 13, to: harness.view)

        #expect(harness.view.referenceChips != chips)
        #expect(harness.transition.isRunning)
        #expect(harness.transition.hidesText)
    }

    /// The render server can draw the pieces' first frame at a time before
    /// the animations begin, and that frame must show the old chip.
    @Test func aFrameFromBeforeTheSlideBeginsShowsTheOldChip() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        try enterChip(harness)
        let chip = try #require(harness.transition.lastSlides?.first?.chips.first)
        let content = harness.overlay.content
        let clips = (content.sublayers ?? []).filter(\.masksToBounds)
        let begin = try #require(clips.first?.animation(forKey: "opacity")).beginTime
        content.speed = 0
        content.timeOffset = begin - 0.005
        CATransaction.flush()

        let shown = clips.compactMap { $0.presentation() }
        try #require(shown.count == 2)
        #expect(shown.map(\.opacity) == [1, 0])
        #expect(shown.map(\.bounds.width) == [chip.old.width, chip.old.width])
    }

    /// Each chip crop sits in a clip whose width goes from the chip's old
    /// width to its new one, so the outgoing crop of a narrowing chip never
    /// reaches over the text sliding in after it.
    @Test func bothChipCropsAreClippedToTheChangingWidth() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        try enterChip(harness)
        let chip = try #require(harness.transition.lastSlides?.first?.chips.first)
        try #require(chip.new.width < chip.old.width)

        let clips = (harness.overlay.content.sublayers ?? []).filter(\.masksToBounds)
        #expect(clips.count == 2)
        for clip in clips {
            let width = try #require(clip.animation(forKey: "bounds.size.width") as? CABasicAnimation)
            #expect((width.fromValue as? CGFloat) == chip.old.width)
            #expect(clip.bounds.width == chip.new.width)
        }
    }

    /// An edit `prepare` never saw, like an input method's commit, leaves
    /// only the new layout to capture, which can't serve as the before.
    @Test func anUnpreparedEditDoesNotAnimate() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        harness.setText("Tracked in @PLUME-1", caret: 19)
        harness.host.layoutSubtreeIfNeeded()
        try #require(harness.view.referenceChips.isEmpty)

        harness.view.textStorage?.replaceCharacters(in: NSRange(location: 19, length: 0), with: " ")
        harness.view.setSelectedRange(NSRange(location: 20, length: 0))
        harness.coordinator.restyle()

        #expect(harness.view.referenceChips.count == 1)
        #expect(harness.transition.captureCount == 0)
        #expect(!harness.transition.isRunning)
    }

    @Test func aKeyMidTransitionShowsTheLiveTextAtOnce() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        try enterChip(harness)
        try #require(harness.transition.isRunning)
        let caret = harness.view.selectedRange().location

        harness.type("x")

        #expect(!harness.transition.isRunning)
        #expect(!harness.transition.hidesText)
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
        #expect(harness.transition.lastSlides != nil)
    }

    @Test func typingProseCapturesNothing() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        harness.setText("", caret: 0)

        harness.type("Some plain prose, typed a key at a time.")

        #expect(harness.transition.captureCount == 0)
        #expect(!harness.transition.hidesText)
    }

    /// SwiftUI can move the composer to another container in the same
    /// window, which also reports a backing-properties change at the same
    /// scale.
    @Test func aMoveWithinTheWindowKeepsTheTransition() async throws {
        let harness = try await Self.makeHarness()
        defer { harness.close() }
        let root = NSView(frame: harness.host.frame)
        harness.window.contentView = root
        root.addSubview(harness.host)
        harness.host.layoutSubtreeIfNeeded()
        try enterChip(harness)
        try #require(harness.transition.isRunning)

        let container = NSView(frame: root.bounds)
        root.addSubview(container)
        container.addSubview(harness.host)
        harness.host.viewDidChangeBackingProperties()

        #expect(harness.transition.isRunning)
        #expect(harness.transition.hidesText)
    }

    @Test func theMarkdownTabHasNoTransition() {
        #expect(MarkdownEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)).textView.chipTransition == nil)
    }
}
