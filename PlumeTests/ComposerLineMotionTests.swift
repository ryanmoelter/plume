import AppKit
import SwiftUI
import Testing

@testable import Plume

/// Edits that move lines in a composer hosted in a window: which lines slide
/// and from where, which decorations fade or stretch, that an edit during a
/// slide lands in the sliding line, and that text, selection and undo match a
/// composer that doesn't animate.
@MainActor
struct ComposerLineMotionTests {
    private final class Box {
        var text = ""
    }

    @MainActor private struct Harness {
        let window: NSWindow
        let host: ScrollableComposerTextView
        let coordinator: MarkdownComposerTextView.Coordinator
        let scheduler = ManualTimeoutScheduler()
        let box = Box()

        var view: ComposerNSTextView { host.composerTextView }
        var motion: ComposerLineMotionController { host.lineMotion }
        var backdrops: [ComposerLineBackdrop] { view.subviews.compactMap { $0 as? ComposerLineBackdrop } }

        var decorationViews: [ComposerDecorationView] { view.subviews.compactMap { $0 as? ComposerDecorationView } }
        var blockViews: [ComposerBlockView] { view.subviews.compactMap { $0 as? ComposerBlockView } }

        init(_ text: String, caret: Int, height: CGFloat = 200, reducesMotion: Bool = false) {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: height), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            host = ScrollableComposerTextView(frame: NSRect(x: 0, y: 0, width: 400, height: height))
            window.contentView = host
            let box = box
            coordinator = MarkdownComposerTextView.Coordinator(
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
            host.lineMotion.reducesMotionOverride = reducesMotion
            host.lineMotion.durationOverride = 30
            host.lineMotion.scheduler = scheduler
            window.makeFirstResponder(view)
            coordinator.apply(text: text, fontSize: 13, to: view, caret: caret)
            view.undoManager?.groupsByEvent = false
            window.layoutIfNeeded()
            // The views get their layers when the window first displays.
            window.displayIfNeeded()
        }

        /// One event, in its own undo group, and the layout that follows it.
        func handle(_ event: () -> Void) {
            view.undoManager?.beginUndoGrouping()
            event()
            view.undoManager?.endUndoGrouping()
            window.layoutIfNeeded()
        }

        func tab() { handle { view.insertTab(nil) } }
        func shiftTab() { handle { view.insertBacktab(nil) } }
        func type(_ text: String) {
            for character in text {
                handle { view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
            }
        }

        func undo() {
            view.undoManager?.undo()
            window.layoutIfNeeded()
        }

        /// Where the slides on each paragraph's own view start, top to bottom.
        func offsets() -> [[CGFloat]] {
            view.subviews
                .filter { !($0 is ComposerMotionView) && $0.className.contains("ContentView") }
                .flatMap(\.subviews)
                .sorted { $0.frame.minY < $1.frame.minY }
                .map { Self.offsets(of: $0) }
        }

        static func offsets(of view: NSView) -> [CGFloat] {
            (view.layer?.animationKeys() ?? []).filter { $0.hasPrefix("composer-slide-") }.sorted().compactMap {
                ((view.layer?.animation(forKey: $0) as? CABasicAnimation)?.fromValue as? NSValue)?.pointValue.x
            }
        }

        func close() {
            motion.finish()
            window.contentView = nil
            window.close()
        }
    }

    private static let list = "- one\n- two\n- three"
    /// The start of the text of "two".
    private static let secondItem = 8
    private static let step = ComposerMarkdownMetrics(fontSize: 13).listStep

    private static func isClose(_ offsets: [CGFloat], _ expected: [CGFloat]) -> Bool {
        offsets.count == expected.count && zip(offsets, expected).allSatisfy { abs($0 - $1) < 1 }
    }

    // MARK: Plan

    /// Lays `text` out in 16 pt lines of 7 pt characters, list text at 18 pt.
    private static func layout(_ text: String) -> ComposerLineMotion.Layout {
        let lines = MarkdownLineStructure.lines(in: text)
        return .init(lineCount: lines.count, paragraphs: lines.enumerated().map { index, line in
            let marker = line.contentStart - line.range.location
            let x = line.isListItem ? 18 * CGFloat(line.depth + 1) : 0
            return .init(
                line: index, start: line.range.location, markerLength: marker, length: line.range.length, contentX: x,
                leadingXs: (0..<line.range.length).map { x + 7 * CGFloat($0 - marker) }, top: 16 * CGFloat(index),
                style: .init(kind: line.isListItem ? .listItem : .text, depth: line.depth)
            )
        })
    }

    private static func shifts(_ old: String, _ new: String, editStart: Int) -> [Int: CGSize] {
        let (old, new) = (layout(old), layout(new))
        let oldLine = ComposerLineMotion.oldLines(from: old, to: new, editStart: editStart)
        let shifts = ComposerLineMotion.shifts(from: old, to: new, oldLine: oldLine)
        return Dictionary(uniqueKeysWithValues: shifts.map { ($0.start, $0.offset) })
    }

    @Test func anIndentedItemComesFromTheLeft() {
        #expect(Self.shifts("- a\n- b\n- c", "- a\n  - b\n- c", editStart: 4) == [4: CGSize(width: -18, height: 0)])
    }

    @Test func returnAtTheEndOfALineMakesRoomBelowIt() {
        #expect(Self.shifts("- a\n- b", "- a\n- \n- b", editStart: 3) == [7: CGSize(width: 0, height: -16)])
    }

    @Test func returnAtTheStartOfAnItemPushesItsTextDown() {
        #expect(Self.shifts("- a\n- b", "- a\n- \n- b", editStart: 6) == [7: CGSize(width: 0, height: -16)])
    }

    @Test func joiningLinesClosesTheGap() {
        #expect(Self.shifts("a\nb\nc", "ab\nc", editStart: 1) == [3: CGSize(width: 0, height: 16)])
    }

    @Test func deletingAnEmptyLineAboveTextMovesTheTextUp() {
        #expect(Self.shifts("a\n\nb", "a\nb", editStart: 2) == [2: CGSize(width: 0, height: 16)])
    }

    @Test(arguments: [("- a\n\nfoo", "- a\n- \n\nfoo"), ("- a\n\nfoo", "- a\n\n\nfoo")])
    func returnAboveABlankLineOnlyPushesLinesDown(old: String, new: String) {
        let down = Self.shifts(old, new, editStart: 4)
        #expect(!down.isEmpty)
        #expect(down.values.allSatisfy { $0 == CGSize(width: 0, height: -16) })
        let up = Self.shifts(new, old, editStart: 4)
        #expect(!up.isEmpty)
        #expect(up.values.allSatisfy { $0 == CGSize(width: 0, height: 16) })
    }

    /// The `f` of "-foo" is one character in; in the list it is at 18.
    @Test func textThatBecomesAnItemSlidesFromWhereItWas() {
        #expect(Self.shifts("-foo", "- foo", editStart: 1) == [0: CGSize(width: 7 - 18, height: 0)])
    }

    @Test func typingInALineMovesNothing() {
        #expect(Self.shifts("1foo", "foo", editStart: 0).isEmpty)
    }

    @Test(arguments: [
        ("- ", 1, " ", true), ("hello", 5, " ", false), ("hello", 5, "\n", true), ("a\n``", 4, "`", true),
        ("hello", 2, "x", false), ("- foo", 5, "1", false), ("---", 3, "a", true), ("- foo", 0, "a", true),
        ("__", 2, "_", true), ("hello", 2, "a\r\nb", true),
    ])
    func onlyAnEditToALinesMarkerOrBreakMayMoveLines(text: String, location: Int, typed: String, expected: Bool) {
        #expect(ComposerLineMotion.mayChangeStyle(at: location, replacing: 0, with: typed, in: text as NSString) == expected)
    }

    @Test func marksFadeOnlyWhenTheyChange() {
        #expect(ComposerLineMotion.change(from: .bullet("•"), to: .bullet("•")) == nil)
        #expect(ComposerLineMotion.change(from: .bullet("•"), to: .bullet("◦")) == .replaces(.bullet("•")))
        #expect(ComposerLineMotion.change(from: .checkbox(isChecked: false), to: .checkbox(isChecked: true)) == .replaces(.checkbox(isChecked: false)))
        #expect(ComposerLineMotion.change(from: .bullet("•"), to: .checkbox(isChecked: false)) == .appears)
        #expect(ComposerLineMotion.change(from: nil, to: .rule) == .appears)
    }

    // MARK: Slides

    @Test func anIndentSlidesOnlyItsItem() throws {
        let harness = Harness(Self.list, caret: Self.secondItem)
        defer { harness.close() }
        harness.tab()

        #expect(harness.view.string == "- one\n  - two\n- three")
        let offsets = harness.offsets()
        try #require(offsets.count == 3)
        #expect(offsets[0].isEmpty)
        #expect(Self.isClose(offsets[1], [-Self.step]))
        #expect(offsets[2].isEmpty)
        #expect(harness.backdrops.count == 1)
        let backdrop = try #require(harness.backdrops.first)
        #expect(Self.isClose(Harness.offsets(of: backdrop), [-Self.step]))
        #expect(harness.view.textLayoutManager != nil)
    }

    @Test func anOutdentSlidesBackWithItsNestedLines() throws {
        let harness = Harness("- one\n  - two\n    - three", caret: 10)
        defer { harness.close() }
        harness.shiftTab()

        #expect(harness.view.string == "- one\n- two\n  - three")
        let offsets = harness.offsets()
        try #require(offsets.count == 3)
        #expect(Self.isClose(offsets[1], [Self.step]))
        #expect(Self.isClose(offsets[2], [Self.step]))
        #expect(harness.backdrops.count == 1, "one backdrop holds the whole moving run")
    }

    @Test func undoingAnIndentSlidesBack() throws {
        let harness = Harness(Self.list, caret: Self.secondItem)
        defer { harness.close() }
        harness.tab()
        harness.motion.finish()
        harness.undo()

        #expect(harness.view.string == Self.list)
        #expect(harness.box.text == Self.list)
        let offsets = try #require(harness.offsets().dropFirst().first)
        #expect(Self.isClose(offsets, [Self.step]))
    }

    @Test func typingDuringASlideKeepsItGoing() throws {
        let harness = Harness(Self.list, caret: Self.secondItem)
        defer { harness.close() }
        harness.tab()
        let start = harness.motion.slides.values.first?.first?.startTime
        harness.type("so ")

        #expect(harness.view.string == "- one\n  - so two\n- three")
        #expect(harness.view.selectedRange() == NSRange(location: 13, length: 0))
        let offsets = try #require(harness.offsets().dropFirst().first)
        #expect(Self.isClose(offsets, [-Self.step]))
        #expect(harness.motion.slides.values.first?.first?.startTime == start)
    }

    @Test func typingAboveASlideKeepsItOnItsLine() throws {
        let harness = Harness(Self.list, caret: Self.secondItem)
        defer { harness.close() }
        harness.tab()
        harness.view.setSelectedRange(NSRange(location: 5, length: 0))
        harness.type("!")

        #expect(harness.view.string == "- one!\n  - two\n- three")
        let offsets = harness.offsets()
        #expect(offsets.map(\.count) == [0, 1, 0])
    }

    @Test func aSecondIndentAddsToTheFirst() throws {
        let harness = Harness("- one\n  - deep\n- two", caret: 17)
        defer { harness.close() }
        harness.tab()
        harness.tab()

        #expect(harness.view.string == "- one\n  - deep\n    - two")
        let offsets = try #require(harness.offsets().last)
        #expect(Self.isClose(offsets, [-Self.step, -Self.step]))
    }

    @Test func aSlideEndsWithNothingLeftOver() throws {
        let harness = Harness(Self.list, caret: Self.secondItem)
        defer { harness.close() }
        harness.tab()
        #expect(harness.motion.bands.count == 1)
        harness.scheduler.advance(by: .seconds(31))

        #expect(!harness.motion.isRunning)
        #expect(harness.motion.bands.isEmpty)
        #expect(harness.backdrops.isEmpty)
        #expect(harness.offsets().filter { !$0.isEmpty }.isEmpty)
    }

    @Test func plainTypingNeverSlides() {
        let harness = Harness(Self.list, caret: (Self.list as NSString).length)
        defer { harness.close() }
        harness.type(" more")
        #expect(!harness.motion.isRunning)
    }

    @Test func reduceMotionMovesAtOnce() {
        let harness = Harness(Self.list, caret: Self.secondItem, reducesMotion: true)
        defer { harness.close() }
        harness.tab()
        #expect(harness.view.string == "- one\n  - two\n- three")
        #expect(!harness.motion.isRunning)
        #expect(harness.backdrops.isEmpty)
    }

    @Test func textSelectionAndUndoMatchAComposerThatDoesNotAnimate() {
        func states(reducesMotion: Bool) -> [String] {
            let harness = Harness("1. one\n2. two\n3. three", caret: 10, reducesMotion: reducesMotion)
            defer { harness.close() }
            var states: [String] = []
            func record() { states.append("\(harness.view.string)|\(harness.view.selectedRange())") }
            harness.tab(); record()
            harness.type("a"); record()
            harness.shiftTab(); record()
            harness.type("b"); record()
            for _ in 0..<4 { harness.undo(); record() }
            harness.view.undoManager?.redo(); record()
            return states
        }
        #expect(states(reducesMotion: false) == states(reducesMotion: true))
    }

    @Test func undoingTheEndOfAListSelectsTheSameWithoutMotion() {
        func selections(reducesMotion: Bool) -> [NSRange] {
            let harness = Harness("- alpha\n- ", caret: 10, reducesMotion: reducesMotion)
            defer { harness.close() }
            harness.handle { harness.view.insertNewline(nil) }
            let ended = harness.view.selectedRange()
            harness.undo()
            return [ended, harness.view.selectedRange()]
        }
        #expect(selections(reducesMotion: false) == selections(reducesMotion: true))
    }

    // MARK: Other actions

    @Test func returnInTheMiddleOfAListMakesRoom() throws {
        let harness = Harness(Self.list, caret: 5)
        defer { harness.close() }
        harness.handle { harness.view.insertNewline(nil) }

        #expect(harness.view.string == "- one\n- \n- two\n- three")
        #expect(harness.motion.slides.keys.sorted() == [9, 15])
        let offset = try #require(harness.motion.slides[9]?.first?.offset)
        #expect(offset.width == 0)
        #expect(offset.height < -10)
        #expect(harness.decorationViews.count == 1, "the new bullet fades in")
    }

    @Test func startingAListSlidesItsTextAndFadesTheBulletIn() throws {
        let harness = Harness("-foo", caret: 1)
        defer { harness.close() }
        harness.type(" ")

        #expect(harness.view.string == "- foo")
        #expect(harness.motion.slides[0]?.isEmpty == false)
        #expect(harness.decorationViews.count == 1)
    }

    @Test func togglingACheckboxCrossfadesIt() {
        let harness = Harness("- [ ] a\n- [ ] b", caret: 15)
        defer { harness.close() }
        harness.handle {
            if let result = ComposerMarkdownEditing.toggleCheckbox(NSRange(location: 2, length: 3), in: harness.view.string, selection: harness.view.selectedRange()) {
                harness.view.apply(result)
            }
        }
        #expect(harness.view.string == "- [x] a\n- [ ] b")
        #expect(harness.motion.slides.isEmpty)
        #expect(harness.decorationViews.count == 2, "the old box and the new one")
        #expect(harness.motion.still(harness.view.decorations(in: harness.view.visibleRect)).checkboxes.count == 1)
    }

    @Test func aQuoteBarStretchesOverANewLine() throws {
        let harness = Harness("> a\nb", caret: 3)
        defer { harness.close() }
        harness.handle { harness.view.insertNewline(nil) }

        #expect(harness.view.string == "> a\n> \nb")
        let bar = try #require(harness.blockViews.first)
        let stretch = try #require(bar.layer?.animationKeys()?.first { $0.hasPrefix("composer-stretch-size") })
        let from = (bar.layer?.animation(forKey: stretch) as? CABasicAnimation)?.fromValue as? NSValue
        #expect(try #require(from).sizeValue.height < -10)
        #expect(harness.motion.still(harness.view.decorations(in: harness.view.visibleRect)).quoteBars.isEmpty)
    }

    @Test func aCodeBoxFadesInAndOut() {
        let harness = Harness("``", caret: 2)
        defer { harness.close() }
        harness.type("`")
        #expect(harness.blockViews.count == 1)
        harness.scheduler.advance(by: .seconds(31))
        #expect(harness.blockViews.isEmpty)
        #expect(!harness.motion.isRunning)

        harness.undo()
        #expect(harness.motion.isRunning, "the box it leaves fades out")
        harness.motion.finish()
        #expect(harness.view.subviews.filter { $0 is ComposerMotionView }.isEmpty)
    }

    @Test(arguments: [("- one two\n- three", 6, 1), ("- one\n- three", 5, 0)])
    func onlyTextTheEditPutOnANewLineFadesIn(text: String, caret: Int, fading: Int) {
        let harness = Harness(text, caret: caret)
        defer { harness.close() }
        harness.handle { harness.view.insertNewline(nil) }
        func fades() -> Int {
            harness.view.subviews.filter { $0.className.contains("ContentView") }.flatMap(\.subviews)
                .filter { $0.layer?.animationKeys()?.contains { $0.hasPrefix("composer-fade-") } == true }.count
        }
        #expect(fades() == fading)
        harness.scheduler.advance(by: .seconds(31))
        #expect(fades() == 0)
    }

    /// One key adds the opening fence, then the closing one. Between the
    /// two, everything below is code.
    @Test func openingAFenceAboveAListLeavesTheListAlone() throws {
        let harness = Harness("``\n- x\n- y", caret: 2)
        defer { harness.close() }
        harness.type("`")

        #expect(harness.view.string.hasSuffix("```\n- x\n- y"))
        #expect(harness.decorationViews.isEmpty, "no bullet fades")
        #expect(harness.blockViews.count == 1)
        #expect(harness.motion.slides.values.allSatisfy { $0.count == 1 })
    }

    /// The plan feedback field has nothing around it to cut its lines off.
    @Test func aFieldWithNoEasedEdgeMasksItsLines() throws {
        let harness = Harness("one\n\ntwo", caret: 4)
        defer { harness.close() }
        harness.handle { harness.view.deleteBackward(nil) }
        let scrollView = try #require(harness.view.enclosingScrollView)
        #expect(harness.motion.isRunning)
        #expect(scrollView.layer?.mask?.frame == scrollView.bounds)
        harness.motion.finish()
        #expect(scrollView.layer?.mask == nil)
        #expect(scrollView.contentView.clipsToBounds)
    }

    /// Tibetan reaches further below its line than half the next one.
    @Test func tallGlyphsSlideWithTheirLine() throws {
        let harness = Harness("- one\n- \u{0F56}\u{0F66}\u{0F92}\u{0FB2}\u{0F74}\u{0F56}\u{0F66}\n- three", caret: 8)
        defer { harness.close() }
        harness.tab()
        let offsets = harness.offsets()
        try #require(offsets.count == 3)
        #expect(Self.isClose(offsets[1], [-Self.step]))
    }

    @Test func endingAListOnTheLastLineFadesItsBullet() {
        let harness = Harness("- a\n- ", caret: 6)
        defer { harness.close() }
        harness.handle { harness.view.insertNewline(nil) }
        #expect(harness.view.string == "- a\n")
        #expect(harness.decorationViews.map(\.alphaValue) == [0], "the old bullet fades out")

        harness.motion.finish()
        harness.undo()
        #expect(harness.view.string == "- a\n- ")
        #expect(harness.decorationViews.map(\.alphaValue) == [1], "the bullet fades back in")
    }

    // MARK: Edits during a slide

    @Test func replacingAllTextMidSlideLeavesNothingBehind() {
        let text = (1...40).map { "line \($0) `code`" }.joined(separator: "\n")
        let harness = Harness(text, caret: 13, height: 60)
        defer { harness.close() }
        harness.handle { harness.view.insertNewline(nil) }
        #expect(!harness.backdrops.isEmpty)
        harness.view.selectAll(nil)
        harness.type("z")

        #expect(harness.view.string == "z")
        #expect(!harness.motion.isRunning)
        #expect(harness.view.subviews.filter { $0 is ComposerMotionView }.isEmpty)
        #expect(harness.motion.bands.isEmpty)
    }

    @Test func indentingLinesStillFadingInKeepsTheirFades() {
        let harness = Harness("- a\n", caret: 4)
        defer { harness.close() }
        harness.handle { harness.view.insertText("- b\n  - c\n  - d", replacementRange: NSRange(location: 4, length: 0)) }
        func fading() -> Int {
            harness.view.subviews.filter { $0.className.contains("ContentView") }.flatMap(\.subviews)
                .filter { $0.layer?.animationKeys()?.contains { $0.hasPrefix("composer-fade-") } == true }.count
        }
        let before = fading()
        #expect(before >= 2)
        harness.view.setSelectedRange(NSRange(location: 6, length: 0))
        harness.tab()

        #expect(harness.view.string == "- a\n  - b\n    - c\n    - d")
        #expect(fading() == before)
    }

    @Test func indentingANewItemCrossfadesTheBulletStillAppearing() {
        let harness = Harness("- one", caret: 5)
        defer { harness.close() }
        harness.handle { harness.view.insertNewline(nil) }
        #expect(harness.decorationViews.count == 1)
        harness.tab()

        #expect(harness.view.string == "- one\n  - ")
        #expect(harness.decorationViews.count == 2, "the old bullet and the new one")
    }

    /// Outdenting an item that then needs one line fewer moves it sideways
    /// and the lines below it up, in one edit.
    @Test func aBackdropTakesTheOffsetOfTheLinesItMovesTo() throws {
        var found: Harness?
        for length in 40...80 where found == nil {
            let harness = Harness("- one\n  - \(String(repeating: "a ", count: length / 2))b\n- three", caret: 10)
            harness.shiftTab()
            if harness.backdrops.count == 2 { found = harness } else { harness.close() }
        }
        let harness = try #require(found)
        defer { harness.close() }
        let last = (harness.view.string as NSString).range(of: "- three").location
        harness.handle { harness.view.insertText("", replacementRange: NSRange(location: 6, length: last - 6)) }

        #expect(harness.view.string == "- one\n- three")
        let backdrop = try #require(harness.backdrops.first)
        let offsets = Harness.offsets(of: backdrop)
        #expect(!offsets.isEmpty)
        #expect(offsets.allSatisfy { abs($0) < 1 }, "it moves only up")
    }

    @Test func aSelectedChipSlidesWithItsLine() throws {
        let harness = Harness("- one\n- two #12\n- three", caret: 8)
        defer { harness.close() }
        harness.tab()
        harness.view.setSelectedRange(NSRange(location: 10, length: 7))
        harness.view.referenceChips = [
            ComposerReferenceChip(range: NSRange(location: 14, length: 3), glyph: .symbol("doc"), tint: .linkColor, wash: .clear, title: nil),
        ]
        harness.view.needsLayout = true
        harness.window.layoutIfNeeded()

        let selected = try #require(harness.view.subviews.first { $0.className.contains("SelectedChipsView") })
        let sliding = try #require(selected.subviews.first)
        #expect(sliding.frame == harness.motion.bands.first)
        #expect(Self.isClose(Harness.offsets(of: sliding), [-Self.step]))

        harness.motion.finish()
        #expect(selected.subviews.isEmpty)
    }

    // MARK: Around the visible lines

    @Test func aBulletPushedOutOfViewLeavesNoGhost() {
        let harness = Harness(Self.list, caret: 0, height: 60)
        defer { harness.close() }
        let pasted = (1...12).map { "- new \($0)\n" }.joined()
        harness.handle { harness.view.apply(.init(text: pasted + Self.list, selection: NSRange(location: 0, length: 0))) }

        let view = harness.view
        #expect(harness.motion.isRunning)
        let old = harness.decorationViews.filter { $0.alphaValue == 0 }
        #expect(view.string.hasPrefix(pasted))
        #expect(old.isEmpty, "no bullet left the text")
    }

    @Test func aCodeBoxTallerThanTheComposerStretchesAsItScrolls() throws {
        let code = "```\n" + (1...60).map { "line \($0)" }.joined(separator: "\n")
        let harness = Harness(code, caret: (code as NSString).length, height: 400)
        defer { harness.close() }
        harness.view.sizeToFit()
        harness.view.scrollRangeToVisible(harness.view.selectedRange())
        harness.window.layoutIfNeeded()
        harness.handle {
            harness.view.insertNewline(nil)
            harness.view.scrollRangeToVisible(harness.view.selectedRange())
        }

        let box = try #require(harness.blockViews.first)
        let sizes = (box.layer?.animationKeys() ?? []).filter { $0.hasPrefix("composer-stretch-size") }.compactMap {
            ((box.layer?.animation(forKey: $0) as? CABasicAnimation)?.fromValue as? NSValue)?.sizeValue.height
        }
        #expect(sizes.contains { $0 < -10 })
    }

    /// SwiftUI eases the field's frame, so an edit that adds a line puts the
    /// last one past the frame's edge while its slide still shows it.
    @Test func aLineSlidingInFromAboveTheEasedEdgeIsDrawnWhole() async throws {
        let harness = try await ComposerField.Harness(Self.list)
        defer { harness.close() }
        harness.draft.animation = .linear(duration: 30)
        harness.host.lineMotion.reducesMotionOverride = false
        harness.host.lineMotion.durationOverride = 30
        let height = harness.host.bounds.height
        harness.view.setSelectedRange(NSRange(location: 5, length: 0))
        harness.view.insertNewline(nil)
        for _ in 0..<10 where harness.host.bounds.height == height {
            harness.window.layoutIfNeeded()
            await Task.yield()
        }
        harness.window.displayIfNeeded()

        #expect(harness.host.bounds.height > height + 10)
        let lines = harness.view.subviews.filter { !($0 is ComposerMotionView) && $0.className.contains("ContentView") }.flatMap(\.subviews)
        #expect(lines.count == 4)
        for line in lines { #expect(line.visibleRect.height == line.bounds.height) }
    }

    @Test func aLineSlidingUpIsNotCutByTheShorterTextView() async throws {
        let harness = try await ComposerField.Harness("one\n\ntwo")
        defer { harness.close() }
        harness.draft.animation = .linear(duration: 30)
        harness.host.lineMotion.reducesMotionOverride = false
        harness.host.lineMotion.durationOverride = 30
        let height = harness.host.bounds.height
        harness.view.setSelectedRange(NSRange(location: 4, length: 0))
        harness.view.deleteBackward(nil)
        try await harness.layOut(turns: 10)

        #expect(harness.host.bounds.height < height - 10)
        #expect(!harness.clip.clipsToBounds)
        harness.host.lineMotion.finish()
        #expect(harness.clip.clipsToBounds)
    }

    /// Return in a full composer pushes its last line past the bottom edge.
    @Test func aLineLeavingAFullComposerIsDrawnWhole() async throws {
        let harness = try await ComposerField.Harness((1...30).map { "- item \($0)" }.joined(separator: "\n"))
        defer { harness.close() }
        harness.host.lineMotion.reducesMotionOverride = false
        harness.host.lineMotion.durationOverride = 30
        harness.view.setSelectedRange(NSRange(location: 8, length: 0))
        harness.view.scrollRangeToVisible(NSRange(location: 0, length: 0))
        try await harness.layOut()
        harness.view.insertNewline(nil)
        try await harness.layOut()
        harness.window.displayIfNeeded()

        let scrollView = try #require(harness.view.enclosingScrollView)
        let shown = scrollView.documentVisibleRect
        let lines = harness.view.subviews.filter { $0.className.contains("ContentView") && !($0 is ComposerMotionView) }.flatMap(\.subviews)
        let atEdge = lines.filter { $0.frame.minY < shown.maxY && $0.frame.maxY > shown.maxY }
        #expect(!atEdge.isEmpty)
        for line in atEdge { #expect(line.visibleRect.height == line.bounds.height) }
        #expect(scrollView.layer?.mask?.frame == scrollView.bounds)
    }

    @Test func linesThatPushTheHeightShareItsSpring() async throws {
        #expect(ComposerHeightMotion.slideAnimation(reducesMotion: false, animatesTypedText: true, slowFactor: 1)
            == .spring(duration: ComposerHeightMotion.slideDuration, bounce: ComposerHeightMotion.slideBounce))
        #expect(ComposerHeightMotion.slideAnimation(reducesMotion: true, animatesTypedText: true) == nil)
        #expect(ComposerHeightMotion.slideAnimation(reducesMotion: false, animatesTypedText: false) == nil)

        let harness = try await ComposerField.Harness(Self.list)
        defer { harness.close() }
        harness.draft.animation = .linear(duration: 0.01)
        harness.draft.slideAnimation = .linear(duration: 600)
        harness.host.lineMotion.reducesMotionOverride = false
        harness.host.lineMotion.durationOverride = 600
        try await harness.layOut()
        let top = harness.sample().fieldTop
        harness.view.setSelectedRange(NSRange(location: 5, length: 0))
        harness.view.insertNewline(nil)
        #expect(harness.host.lineMotion.slides.values.flatMap(\.self).allSatisfy { $0.startTime > CACurrentMediaTime() + 1 }, "the slides wait")
        try await harness.layOut(turns: 10)
        #expect(abs(harness.sample().fieldTop - top) < 2, "the height follows the slide")
        let starts = harness.host.lineMotion.slides.values.flatMap(\.self).map(\.startTime)
        #expect(!starts.isEmpty)
        #expect(starts.allSatisfy { $0 < CACurrentMediaTime() + 1 }, "the slides started with the height")
    }

    @Test func deletingAnOpeningFenceStartsADifferentBlock() {
        func block(_ lines: ClosedRange<Int>) -> ComposerLineMotion.Block {
            .init(kind: .codeBox, rect: .zero, lines: lines, start: 0)
        }
        #expect(ComposerLineMotion.oldBlocks(from: [block(1...3)], to: [block(3...6)], oldLine: { $0 }) == [nil])
        #expect(ComposerLineMotion.oldBlocks(from: [block(1...3)], to: [block(1...4)], oldLine: { $0 }) == [0])
    }

    /// Nothing guarantees a layout between an edit's scroll and the next
    /// turn of the main queue.
    @Test func aScrollStillCountsWhenLayoutComesLate() async throws {
        let text = (1...60).map { "- item \($0)" }.joined(separator: "\n")
        let harness = Harness(text, caret: (text as NSString).length, height: 400)
        defer { harness.close() }
        harness.view.sizeToFit()
        harness.view.scrollRangeToVisible(harness.view.selectedRange())
        harness.window.layoutIfNeeded()
        let top = harness.view.visibleRect.minY
        harness.view.undoManager?.beginUndoGrouping()
        harness.view.insertNewline(nil)
        harness.view.scrollRangeToVisible(harness.view.selectedRange())
        harness.view.undoManager?.endUndoGrouping()
        let scrolled = harness.view.visibleRect.minY - top
        try #require(top > 0)
        try #require(scrolled > 5)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        harness.window.layoutIfNeeded()

        let lastItem = (text as NSString).range(of: "- item 60").location
        let offset = try #require(harness.motion.slides[lastItem]?.first?.offset)
        #expect((10...20).contains(offset.height), "it moves up by the new line")
    }

    // MARK: Decorations

    @Test func aBulletDrawsInItsBandOrInTheTextViewButNotBoth() {
        var decorations = ComposerDecorations.Decorations()
        decorations.bullets = [
            .init(glyph: "•", baselineOrigin: NSPoint(x: 0, y: 12)),
            .init(glyph: "◦", baselineOrigin: NSPoint(x: 18, y: 28)),
        ]
        decorations.quoteBars = [NSRect(x: 0, y: 0, width: 3, height: 32)]
        let band = CGRect(x: 0, y: 16, width: 100, height: 16)
        #expect(decorations.moving(in: band).bullets == [decorations.bullets[1]])
        #expect(decorations.moving(in: band).quoteBars.isEmpty)
        #expect(decorations.still(outside: [band]).bullets == [decorations.bullets[0]])
        #expect(decorations.still(outside: [band]).quoteBars == decorations.quoteBars)
    }
}
