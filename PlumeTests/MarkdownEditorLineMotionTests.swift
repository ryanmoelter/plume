import AppKit
import Testing

@testable import Plume

/// Edits that move lines in a markdown tab's editor hosted in a window. The
/// motion itself is covered by `ComposerLineMotionTests`; these cover a long
/// document that is laid out only around what is visible, and a text that is
/// replaced or unmounted while lines slide.
@MainActor
struct MarkdownEditorLineMotionTests {
    @MainActor private struct Harness {
        let window: NSWindow
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let editor: MarkdownEditorView
        let scheduler = ManualTimeoutScheduler()

        var view: MarkdownEditorTextView { editor.textView }
        var motion: ComposerLineMotionController { editor.lineMotion }
        var clip: NSClipView { editor.scrollView.contentView }

        init(_ text: String, caret: Int, reducesMotion: Bool = false, spaceAbove: CGFloat = 0) {
            window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            editor = MarkdownEditorView(frame: container.bounds)
            editor.frame.size.height -= spaceAbove
            container.addSubview(editor)
            window.contentView = container
            motion.reducesMotionOverride = reducesMotion
            motion.durationOverride = 30
            motion.scheduler = scheduler
            editor.setText(text)
            window.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: caret, length: 0))
            view.undoManager?.groupsByEvent = false
            window.layoutIfNeeded()
            layOut(upTo: caret)
            view.scrollRangeToVisible(view.selectedRange())
            window.layoutIfNeeded()
            window.displayIfNeeded()
        }

        /// Leaves estimated heights only below `location`, so a jump to it lands.
        private func layOut(upTo location: Int) {
            guard let layout = view.textLayoutManager,
                  let end = layout.location(layout.documentRange.location, offsetBy: location),
                  let range = NSTextRange(location: layout.documentRange.location, end: end)
            else { return }
            layout.ensureLayout(for: range)
            view.sizeToFit()
        }

        /// One event, in its own undo group, and the layout that follows it.
        func handle(_ event: () -> Void) {
            view.undoManager?.beginUndoGrouping()
            event()
            view.undoManager?.endUndoGrouping()
            window.layoutIfNeeded()
        }

        func undo() {
            view.undoManager?.undo()
            window.layoutIfNeeded()
        }

        var slideHeights: [CGFloat] { motion.slides.values.flatMap { $0.map(\.offset.height) } }

        /// The caret's line, in the text view's coordinates.
        var caretLine: CGRect {
            guard let layout = view.textLayoutManager,
                  let caret = layout.location(layout.documentRange.location, offsetBy: view.selectedRange().location)
            else { return .null }
            var line = CGRect.null
            layout.enumerateTextSegments(in: NSTextRange(location: caret), type: .selection) { _, frame, _, _ in
                line = frame.offsetBy(dx: 0, dy: view.textContainerOrigin.y)
                return false
            }
            return line
        }

        var isCaretInView: Bool {
            let (line, shown) = (caretLine, editor.scrollView.documentVisibleRect)
            return line.minY >= shown.minY - 0.5 && line.maxY <= shown.maxY + 0.5
        }

        /// TextKit's view of each laid-out paragraph, top to bottom.
        var lineViews: [NSView] {
            view.subviews.filter { $0.className.contains("ContentView") }.flatMap(\.subviews).sorted { $0.frame.minY < $1.frame.minY }
        }

        /// Checks that nothing the motion put on the views is left.
        func expectAtRest() {
            #expect(!motion.isRunning)
            #expect(view.subviews.filter { $0 is ComposerMotionView }.isEmpty)
            #expect(clip.clipsToBounds)
            #expect(editor.scrollView.layer?.mask == nil)
            let animated = view.subviews.flatMap { [$0] + $0.subviews }
                .filter { $0.layer?.animationKeys()?.contains { $0.hasPrefix("composer-") } == true }
            #expect(animated.isEmpty)
        }

        func close() {
            motion.finish()
            window.contentView = nil
            window.close()
        }
    }

    private static let list = "- one\n- two\n- three"

    private static let longText = (0..<3000).map { "- item \($0)" }.joined(separator: "\n")
    private static func end(ofItem item: Int) -> Int {
        NSMaxRange((longText as NSString).range(of: "- item \(item)\n")) - 1
    }

    @Test func anIndentSlidesItsItem() throws {
        let harness = Harness(Self.list, caret: 8)
        defer { harness.close() }
        harness.handle { harness.view.insertTab(nil) }

        #expect(harness.view.string == "- one\n  - two\n- three")
        #expect(harness.motion.slides.keys.sorted() == [6])
        let offset = try #require(harness.motion.slides[6]?.first?.offset)
        #expect(offset.width < -10)
        #expect(harness.view.textLayoutManager != nil)
        harness.scheduler.advance(by: .seconds(31))
        harness.expectAtRest()
    }

    @Test func returnDeepInALongDocumentMovesTheLinesBelowByOneLine() throws {
        let caret = Self.end(ofItem: 1500)
        let harness = Harness(Self.longText, caret: caret)
        defer { harness.close() }
        let origin = harness.clip.bounds.minY
        harness.handle { harness.view.insertNewline(nil) }

        #expect(harness.clip.bounds.minY == origin)
        #expect(harness.motion.slides.keys.allSatisfy { $0 > caret })
        let heights = harness.slideHeights
        let height = try #require(heights.first)
        #expect(height < -10 && height > -40)
        #expect(heights.allSatisfy { abs($0 - height) < 0.5 })
        #expect(heights.count < 100, "only lines near the visible ones slide")
    }

    @Test func scrollingWhileLinesSlideKeepsTheirOffsets() async throws {
        let harness = Harness(Self.longText, caret: Self.end(ofItem: 1500))
        defer { harness.close() }
        harness.handle { harness.view.insertNewline(nil) }
        // The scroll an edit causes counts until the next turn.
        try await Task.sleep(for: .milliseconds(20))
        let slides = harness.motion.slides
        harness.clip.scroll(to: NSPoint(x: 0, y: harness.clip.bounds.minY + 100))
        harness.window.layoutIfNeeded()

        #expect(!slides.isEmpty)
        #expect(harness.motion.slides == slides)
    }

    /// The lines between the caret and the visible ones have no old place to
    /// slide from.
    @Test func anEditAboveTheVisibleLinesMovesThemAtOnce() {
        let harness = Harness(Self.longText, caret: Self.end(ofItem: 1500))
        defer { harness.close() }
        harness.clip.scroll(to: NSPoint(x: 0, y: harness.caretLine.minY + 100))
        harness.window.layoutIfNeeded()
        harness.handle { harness.view.insertNewline(nil) }

        #expect(harness.isCaretInView)
        harness.expectAtRest()
    }

    /// They still show at the start of their slides.
    @Test(arguments: [0, 6, 12]) func linesPushedPastTheBottomEdgeStayDrawn(shift: CGFloat) throws {
        let harness = Harness(Self.longText, caret: Self.end(ofItem: 1500))
        defer { harness.close() }
        harness.clip.scroll(to: NSPoint(x: 0, y: harness.caretLine.midY - 200 + shift))
        harness.window.layoutIfNeeded()
        harness.window.displayIfNeeded()
        let bottom = harness.clip.bounds.maxY
        harness.handle { harness.view.insertNewline(nil) }
        harness.window.displayIfNeeded()

        let pushed = -(try #require(harness.slideHeights.first))
        let views = harness.lineViews
        let last = try #require(views.last)
        #expect(last.frame.maxY - pushed >= bottom)
        for line in views where line.frame.maxY > bottom && line.frame.minY < bottom + pushed {
            let image = try #require(line.layer?.sublayers?.first { $0.name == ComposerLineMotionController.pastEdgeLayer })
            #expect(image.frame.minY <= max(0, line.visibleRect.maxY) + 0.5)
            #expect(image.frame.maxY >= min(line.bounds.maxY, bottom + pushed - line.frame.minY) - 0.5)
            #expect(image.contents != nil)
        }
        #expect(views.contains { $0.frame.maxY > bottom })

        harness.motion.finish()
        #expect(harness.lineViews.allSatisfy { $0.layer?.sublayers?.contains { $0.name == ComposerLineMotionController.pastEdgeLayer } != true })
    }

    /// AppKit scrolls half a page when the caret leaves the bottom edge.
    @Test func aLongScrollToTheCaretJumps() {
        let harness = Harness(Self.longText, caret: Self.end(ofItem: 1500))
        defer { harness.close() }
        harness.clip.scroll(to: NSPoint(x: 0, y: harness.caretLine.maxY - harness.clip.bounds.height))
        harness.window.layoutIfNeeded()
        let origin = harness.clip.bounds.minY
        harness.handle { harness.view.insertNewline(nil) }

        #expect(harness.clip.bounds.minY - origin > 60)
        harness.expectAtRest()
    }

    @Test func theCaretStaysInViewWhileLinesSlide() async {
        let harness = Harness(Self.longText, caret: Self.end(ofItem: 1500), spaceAbove: 80)
        defer { harness.close() }
        harness.clip.scroll(to: NSPoint(x: 0, y: harness.caretLine.minY - 40))
        harness.window.layoutIfNeeded()
        harness.handle { harness.view.insertNewline(nil) }
        // Each key press is an event of its own.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        for _ in 0..<8 {
            harness.view.moveUp(nil)
            harness.window.layoutIfNeeded()
            #expect(harness.isCaretInView)
        }
        #expect(harness.motion.isRunning)
        #expect(!harness.clip.clipsToBounds)
    }

    /// The visible lines below it leave the view, and TextKit has no views
    /// left to slide for them.
    @Test(arguments: [5, 10]) func pastingManyLinesMovesTheOthersAtOnce(count: Int) {
        let harness = Harness(Self.longText, caret: Self.end(ofItem: 1500))
        defer { harness.close() }
        harness.clip.scroll(to: NSPoint(x: 0, y: harness.caretLine.midY - 200))
        harness.window.layoutIfNeeded()
        let pasted = String(repeating: "\n- new", count: count)
        harness.handle { harness.view.insertText(pasted, replacementRange: harness.view.selectedRange()) }

        harness.expectAtRest()
    }

    /// The line below the edit moves less than the ones the scroll takes away.
    @Test(arguments: [1, 2], [4, 12]) func pastingAtTheBottomEdgeNearTheEndMovesTheLinesAtOnce(below: Int, count: Int) {
        let text = (0..<100).map { "- item \($0)" }.joined(separator: "\n")
        let caret = (text as NSString).range(of: "- item \(99 - below)\n").upperBound - 1
        let harness = Harness(text, caret: caret)
        defer { harness.close() }
        harness.clip.scroll(to: NSPoint(x: 0, y: harness.caretLine.maxY - harness.clip.bounds.height))
        harness.window.layoutIfNeeded()
        let origin = harness.clip.bounds.minY
        let pasted = String(repeating: "\n- new", count: count)
        harness.handle {
            harness.view.insertText(pasted, replacementRange: harness.view.selectedRange())
            harness.view.scrollRangeToVisible(harness.view.selectedRange())
        }
        RunLoop.main.run(until: Date() + 0.05)

        #expect(harness.clip.bounds.minY - origin > 60)
        harness.expectAtRest()
    }

    @Test func findingTheCheckboxesToClickLeavesTheSlidingLinesInPlace() {
        let text = (0..<3000).map { "\($0) " + String(repeating: "word ", count: $0 % 7 * 12) }.joined(separator: "\n")
        let harness = Harness(text, caret: 0, spaceAbove: 200)
        defer { harness.close() }
        harness.clip.scroll(to: NSPoint(x: 0, y: harness.view.frame.height * 0.5))
        harness.editor.scrollView.reflectScrolledClipView(harness.clip)
        harness.window.layoutIfNeeded()
        let point = NSPoint(x: 100, y: harness.clip.bounds.midY)
        harness.view.setSelectedRange(NSRange(location: harness.view.characterIndexForInsertion(at: point), length: 0))
        harness.handle { harness.view.insertNewline(nil) }
        #expect(harness.motion.isRunning)
        let before = harness.caretLine.minY - harness.clip.bounds.minY
        _ = harness.view.visibleCheckboxes
        harness.window.layoutIfNeeded()

        #expect(abs(harness.caretLine.minY - harness.clip.bounds.minY - before) < 0.5)
    }

    @Test func aScrollLongerThanTheViewJumps() {
        let harness = Harness(Self.longText, caret: Self.end(ofItem: 1500))
        defer { harness.close() }
        harness.clip.scroll(to: NSPoint(x: 0, y: harness.caretLine.minY - 1.7 * harness.clip.bounds.height))
        harness.window.layoutIfNeeded()
        let origin = harness.clip.bounds.minY
        harness.handle { harness.view.insertNewline(nil) }

        #expect(harness.clip.bounds.minY - origin > harness.clip.bounds.height)
        harness.expectAtRest()
    }

    @Test func undoingAnEditOfSeveralRangesMovesTheLinesAtOnce() {
        let harness = Harness(Self.longText, caret: Self.end(ofItem: 1500))
        defer { harness.close() }
        let text = Self.longText as NSString
        harness.view.selectedRanges = [1501, 1505, 1509].map { NSValue(range: text.lineRange(for: text.range(of: "- item \($0)\n"))) }
        harness.handle { harness.view.deleteBackward(nil) }
        harness.motion.finish()
        harness.undo()

        #expect(harness.view.string == Self.longText)
        harness.expectAtRest()
    }

    /// Laying out text above the visible lines corrects its estimated height,
    /// which moves them.
    @Test(arguments: [0.1, 0.3, 0.8]) func anEditInTextNotLaidOutYetScrollsAsWithoutMotion(position: CGFloat) {
        let text = (0..<3000).map { "\($0) " + String(repeating: "word ", count: $0 % 7 * 12) }.joined(separator: "\n")
        func state(reducesMotion: Bool) -> String {
            let harness = Harness(text, caret: 0, reducesMotion: reducesMotion)
            defer { harness.close() }
            harness.clip.scroll(to: NSPoint(x: 0, y: harness.view.frame.height * position))
            harness.editor.scrollView.reflectScrolledClipView(harness.clip)
            harness.window.layoutIfNeeded()
            let point = NSPoint(x: 100, y: harness.clip.bounds.midY)
            harness.view.setSelectedRange(NSRange(location: harness.view.characterIndexForInsertion(at: point), length: 0))
            harness.window.layoutIfNeeded()
            harness.handle { harness.view.insertNewline(nil) }
            #expect(harness.motion.isRunning != reducesMotion)
            RunLoop.main.run(until: Date() + 0.05)
            harness.window.layoutIfNeeded()
            return "\((harness.caretLine.minY - harness.clip.bounds.minY).rounded())"
        }
        #expect(state(reducesMotion: false) == state(reducesMotion: true))
    }

    @Test func deletingTheEndOfALongDocumentLeavesTheTextAboveNotLaidOut() throws {
        let length = (Self.longText as NSString).length
        let harness = Harness(Self.longText, caret: length)
        defer { harness.close() }
        let layout = try #require(harness.view.textLayoutManager)
        let documentStart = layout.documentRange.location
        let above = try #require(layout.location(documentStart, offsetBy: Self.end(ofItem: 2400)))
        layout.invalidateLayout(for: try #require(NSTextRange(location: documentStart, end: above)))
        let start = Self.end(ofItem: 2900)
        harness.view.setSelectedRange(NSRange(location: start, length: length - start))
        harness.handle { harness.view.deleteBackward(nil) }

        var laidOutCount = 0
        layout.enumerateTextLayoutFragments(from: documentStart, options: []) { fragment in
            if fragment.state == .layoutAvailable { laidOutCount += 1 }
            return fragment.rangeInElement.endLocation.compare(above) == .orderedAscending
        }
        #expect(laidOutCount < 10)
        harness.expectAtRest()
    }

    @Test func reloadingTheFileEndsTheSlides() {
        let harness = Harness(Self.list, caret: 8)
        defer { harness.close() }
        harness.handle { harness.view.insertTab(nil) }
        #expect(harness.motion.isRunning)
        harness.editor.replaceTextKeepingPosition("new\n" + Self.list)
        harness.window.layoutIfNeeded()
        harness.expectAtRest()
    }

    @Test func aNewFontSizeEndsTheSlides() {
        let harness = Harness(Self.list, caret: 8)
        defer { harness.close() }
        harness.handle { harness.view.insertTab(nil) }
        harness.editor.update(fontSize: 18, isActive: true, accentTint: nil)
        harness.window.layoutIfNeeded()
        harness.expectAtRest()
    }

    @Test func anEditorUnmountedMidSlideComesBackAtRest() {
        let harness = Harness(Self.list, caret: 8)
        defer { harness.close() }
        harness.handle { harness.view.insertTab(nil) }
        harness.editor.removeFromSuperview()
        harness.scheduler.advance(by: .seconds(31))
        harness.container.addSubview(harness.editor)
        harness.window.layoutIfNeeded()
        harness.expectAtRest()
    }

    @Test func aCheckboxGoesAtOnceWhenItsLineBecomesCode() {
        let harness = Harness("``\n- [ ] one\n```", caret: 2)
        defer { harness.close() }
        harness.handle { harness.view.insertText("`", replacementRange: harness.view.selectedRange()) }

        #expect(harness.motion.isRunning)
        #expect(!harness.view.subviews.contains { $0 is ComposerDecorationView })
    }

    @Test func reduceMotionMovesAtOnce() {
        let harness = Harness(Self.list, caret: 8, reducesMotion: true)
        defer { harness.close() }
        harness.handle { harness.view.insertTab(nil) }
        #expect(harness.view.string == "- one\n  - two\n- three")
        harness.expectAtRest()
    }

    @Test func textSelectionScrollAndUndoMatchAnEditorThatDoesNotAnimate() {
        func states(reducesMotion: Bool) -> [String] {
            let harness = Harness(Self.longText, caret: Self.end(ofItem: 1500), reducesMotion: reducesMotion)
            defer { harness.close() }
            var states: [String] = []
            func record() {
                let line = (harness.view.string as NSString).lineRange(for: harness.view.selectedRange())
                states.append("\((harness.view.string as NSString).substring(with: line))|\(harness.view.selectedRange())|\(harness.view.string.hashValue)|\(harness.clip.bounds.minY.rounded())")
            }
            harness.handle { harness.view.insertNewline(nil) }; record()
            harness.handle { harness.view.insertTab(nil) }; record()
            harness.handle { harness.view.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0)) }; record()
            harness.handle { harness.view.insertBacktab(nil) }; record()
            for _ in 0..<4 { harness.undo(); record() }
            harness.view.undoManager?.redo(); record()
            return states
        }
        #expect(states(reducesMotion: false) == states(reducesMotion: true))
    }
}
