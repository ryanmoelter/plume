import CoreGraphics
import Foundation
import Testing

@testable import Plume

/// Which chip changes animate, and how: a change that keeps every line break
/// slides the rest of its line, and one that moves a line break crossfades
/// the text that changed.
struct ComposerChipTransitionTests {
    typealias T = ComposerChipTransition

    private func chip(_ location: Int, _ length: Int, title: String? = nil) -> T.Chip {
        T.Chip(range: NSRange(location: location, length: length), title: title)
    }

    // MARK: changedSpans

    @Test func typingBeforeAChipOnlyMovesIt() {
        let spans = T.changedSpans(
            old: [chip(5, 8, title: "Title")],
            new: [chip(6, 8, title: "Title")],
            edit: .init(range: NSRange(location: 0, length: 0), replacementLength: 1)
        )
        #expect(spans.isEmpty)
    }

    @Test func aTitleArrivingIsOneSpan() {
        let spans = T.changedSpans(old: [chip(4, 8)], new: [chip(4, 8, title: "Add chips")], edit: nil)
        #expect(spans == [T.ChangedSpan(old: NSRange(location: 4, length: 8), new: NSRange(location: 4, length: 8), touchesEdit: false, keepsChip: true)])
    }

    @Test func theCaretEnteringAChipTurnsItToText() {
        let spans = T.changedSpans(old: [chip(4, 8, title: "Add chips")], new: [], edit: nil)
        #expect(spans == [T.ChangedSpan(old: NSRange(location: 4, length: 8), new: NSRange(location: 4, length: 8), touchesEdit: false)])
    }

    @Test func aSpaceAfterAReferenceChipsItWithoutTouchingIt() {
        let spans = T.changedSpans(old: [], new: [chip(4, 8)], edit: .init(range: NSRange(location: 12, length: 0), replacementLength: 1))
        #expect(spans == [T.ChangedSpan(old: NSRange(location: 4, length: 8), new: NSRange(location: 4, length: 8), touchesEdit: false)])
    }

    @Test func twoChipsChangingAreTwoSpans() {
        let spans = T.changedSpans(old: [chip(0, 4), chip(10, 4)], new: [], edit: nil)
        #expect(spans.map(\.new) == [NSRange(location: 0, length: 4), NSRange(location: 10, length: 4)])
    }

    @Test func anEditInsideAChipTouchesIt() {
        let spans = T.changedSpans(old: [chip(4, 8)], new: [], edit: .init(range: NSRange(location: 8, length: 1), replacementLength: 0))
        #expect(spans.count == 1)
        #expect(spans.first?.touchesEdit == true)
    }

    // MARK: mayChangeChips

    private func mayChange(_ text: String, at location: Int, deleting length: Int = 0, typing replacement: String, chips: [NSRange] = []) -> Bool {
        T.mayChangeChips(
            text: text as NSString,
            edit: .init(range: NSRange(location: location, length: length), replacementLength: (replacement as NSString).length),
            replacement: replacement,
            chips: chips
        )
    }

    @Test func plainProseCannotChangeChips() {
        #expect(!mayChange("hello world", at: 11, typing: "x"))
        #expect(!mayChange("hello world", at: 11, typing: " "))
    }

    @Test(arguments: ["see @X-1", "see PLUME-123"])
    func aSpaceAfterAReferenceMayChangeChips(_ text: String) {
        #expect(mayChange(text, at: (text as NSString).length, typing: " "))
    }

    @Test func aDeleteNextToAChipMayChangeChips() {
        #expect(mayChange("a @X-1 b", at: 6, deleting: 1, typing: "", chips: [NSRange(location: 2, length: 4)]))
    }

    // MARK: slides

    private let visible = CGRect(x: 0, y: 0, width: 300, height: 100)
    private let columnEnd: CGFloat = 290

    private func line(_ index: Int, start: Int, length: Int = 20, paragraph: Int = 0) -> T.LineGeometry {
        T.LineGeometry(range: NSRange(location: start, length: length), rect: CGRect(x: 0, y: CGFloat(index) * 16, width: 280, height: 16), paragraph: paragraph)
    }

    private var threeLines: [T.LineGeometry] {
        [line(0, start: 0), line(1, start: 20), line(2, start: 40, paragraph: 40)]
    }

    private func span(_ left: CGFloat, _ end: CGFloat, line: Int = 0, endLine: Int? = nil) -> T.SpanGeometry {
        T.SpanGeometry(startLine: line, endLine: endLine ?? line, left: left, end: end)
    }

    private func changed(_ count: Int = 1) -> [T.ChangedSpan] {
        (0..<count).map { T.ChangedSpan(old: NSRange(location: $0 * 10, length: 4), new: NSRange(location: $0 * 10, length: 4), touchesEdit: false) }
    }

    private func slides(old: [T.SpanGeometry], new: [T.SpanGeometry], newLines: [T.LineGeometry]? = nil, touches: Bool = false) -> [T.LineSlide]? {
        var spans = changed(old.count)
        if touches { spans[0].touchesEdit = true }
        return T.slides(
            old: T.Geometry(lines: threeLines, spans: old),
            new: T.Geometry(lines: newLines ?? threeLines, spans: new),
            spans: spans,
            edit: nil,
            visibleRect: visible,
            columnEnd: columnEnd
        )
    }

    @Test(arguments: [(oldEnd: 80.0, newEnd: 120.0), (oldEnd: 120.0, newEnd: 80.0)])
    func aChipGrowingOrShrinkingSlidesTheRestOfItsLine(oldEnd: CGFloat, newEnd: CGFloat) throws {
        let lines = try #require(slides(old: [span(50, oldEnd)], new: [span(50, newEnd)]))
        #expect(lines.count == 1)
        #expect(lines[0].hole == CGRect(x: 50, y: 0, width: 250, height: 16))
        #expect(lines[0].chips == [T.ChipSlide(old: CGRect(x: 50, y: 0, width: oldEnd - 50, height: 16), new: CGRect(x: 50, y: 0, width: newEnd - 50, height: 16))])
        #expect(lines[0].runs.map(\.dx) == [newEnd - oldEnd])
        #expect(lines[0].runs.first?.source.maxX == columnEnd)
    }

    @Test func twoChipsOnALineSlideTheTextBetweenThem() throws {
        let lines = try #require(slides(old: [span(20, 40), span(100, 120)], new: [span(20, 60), span(120, 150)]))
        #expect(lines[0].runs.map(\.dx) == [20, 30])
        #expect(lines[0].runs.first?.source == CGRect(x: 60, y: 0, width: 60, height: 16))
    }

    @Test func newLineBreaksDoNotSlide() {
        let rewrapped = [line(0, start: 0, length: 18), line(1, start: 18, length: 22), line(2, start: 40, paragraph: 40)]
        #expect(slides(old: [span(50, 80)], new: [span(50, 120)], newLines: rewrapped) == nil)
    }

    @Test func aChipAcrossLinesDoesNotSlide() {
        #expect(slides(old: [span(50, 80)], new: [span(200, 40, endLine: 1)]) == nil)
    }

    @Test func anEditInsideASpanDoesNotSlide() {
        #expect(slides(old: [span(50, 80)], new: [span(50, 120)], touches: true) == nil)
    }

    @Test func aChipOnBothSidesKeepsOneWash() throws {
        var spans = changed(1)
        spans[0].keepsChip = true
        let lines = try #require(T.slides(
            old: T.Geometry(lines: threeLines, spans: [span(50, 80)]),
            new: T.Geometry(lines: threeLines, spans: [span(50, 320)]),
            spans: spans,
            edit: nil,
            visibleRect: visible,
            columnEnd: columnEnd
        ))
        #expect(lines[0].chips.first?.wash == T.WashSlide(
            old: CGRect(x: 51, y: 0, width: 29, height: 16),
            new: CGRect(x: 51, y: 0, width: columnEnd - 51, height: 16)
        ))
    }

    /// The first line's descenders reach into the second, whose top row
    /// belongs to its own wash, so the first line's pieces stop above it.
    @Test func twoChangedLinesInARowShareNoRow() throws {
        let lines = try #require(T.slides(
            old: T.Geometry(lines: threeLines, spans: [span(50, 80), span(20, 40, line: 1)]),
            new: T.Geometry(lines: threeLines, spans: [span(50, 120), span(20, 90, line: 1)]),
            spans: changed(2),
            edit: nil,
            visibleRect: visible,
            columnEnd: columnEnd,
            overhang: 0.5
        ))
        #expect(lines.map(\.hole.minY) == [0, 16])
        #expect(lines.map(\.hole.maxY) == [16, 32.5])
        for line in lines {
            for rect in line.chips.flatMap({ [$0.old, $0.new] }) + line.runs.map(\.source) {
                #expect(rect.minY == line.hole.minY)
                #expect(rect.maxY == line.hole.maxY)
            }
        }
        let base = T.baseRects(in: visible, excluding: lines.map(\.hole))
        let pieces = base + lines.map(\.hole)
        for (index, piece) in pieces.enumerated() {
            #expect(!pieces.dropFirst(index + 1).contains { !$0.intersection(piece).isEmpty })
        }
    }

    @Test func aLineAboveAnUnchangedChipLeavesItsWashAlone() throws {
        var lines = threeLines
        lines[1].hasChip = true
        func hole(on line: Int) throws -> CGRect? {
            try #require(T.slides(
                old: T.Geometry(lines: lines, spans: [span(50, 80, line: line)]),
                new: T.Geometry(lines: lines, spans: [span(50, 120, line: line)]),
                spans: changed(),
                edit: nil,
                visibleRect: visible,
                columnEnd: columnEnd,
                overhang: 0.5
            )).first?.hole
        }
        #expect(try hole(on: 0)?.maxY == 16)
        #expect(try hole(on: 1)?.maxY == 32.5)
    }

    // MARK: reflow

    private func reflow(_ old: T.Geometry, _ new: T.Geometry, movesTail: Bool = true) -> T.Reflow? {
        T.reflow(old: old, new: new, edit: nil, visibleRect: visible, movesTail: movesTail)
    }

    /// The first line is plain, the second holds the span, and the last is plain.
    private var chipOnOneLine: T.Geometry {
        T.Geometry(lines: [line(0, start: 0), line(1, start: 20, length: 40), line(2, start: 60)], spans: [span(50, 120, line: 1)])
    }

    /// The same text with the span wrapped onto a third line.
    private var textOnTwoLines: T.Geometry {
        T.Geometry(
            lines: [line(0, start: 0), line(1, start: 20), line(2, start: 40), line(3, start: 60)],
            spans: [span(50, 90, line: 1, endLine: 2)]
        )
    }

    @Test func theSameLineBreaksDoNotReflow() {
        #expect(reflow(chipOnOneLine, chipOnOneLine) == nil)
    }

    @Test func aWrappingChipFadesOnlyFromWhereItStarts() throws {
        let change = try #require(reflow(chipOnOneLine, textOnTwoLines))
        #expect(change.fadingOut == [CGRect(x: 50, y: 16, width: 250, height: 16)])
        #expect(change.fadingIn == [CGRect(x: 50, y: 16, width: 250, height: 16), CGRect(x: 0, y: 32, width: 300, height: 16)])
        #expect(change.tail == T.Tail(old: CGRect(x: 0, y: 32, width: 300, height: 16), newTop: 48))
    }

    @Test func anUnwrappingChipMovesTheLastLinesUp() throws {
        let change = try #require(reflow(textOnTwoLines, chipOnOneLine))
        #expect(change.fadingIn == [CGRect(x: 50, y: 16, width: 250, height: 16)])
        #expect(change.tail == T.Tail(old: CGRect(x: 0, y: 48, width: 300, height: 16), newTop: 32))
    }

    @Test func lastLinesThatCannotMoveCrossfade() throws {
        let change = try #require(reflow(chipOnOneLine, textOnTwoLines, movesTail: false))
        #expect(change.tail == nil)
        #expect(change.fadingOut.last == CGRect(x: 0, y: 32, width: 300, height: 16))
        #expect(change.fadingIn.last == CGRect(x: 0, y: 48, width: 300, height: 16))
    }

    /// A paragraph can rewrap and keep its line count, so nothing below moves.
    @Test func linesBelowARewrapOfTheSameHeightStayLive() throws {
        let old = T.Geometry(lines: [line(0, start: 0), line(1, start: 20), line(2, start: 40)], spans: [span(50, 80)])
        let new = T.Geometry(lines: [line(0, start: 0, length: 16), line(1, start: 16, length: 24), line(2, start: 40)], spans: [span(50, 120)])
        let change = try #require(reflow(old, new))
        #expect(change.tail == nil)
        #expect(change.fadingOut == [CGRect(x: 50, y: 0, width: 250, height: 16), CGRect(x: 0, y: 16, width: 300, height: 16)])
        #expect(change.fadingIn == change.fadingOut)
    }

    @Test func baseRectsLeaveTheHolesOut() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 50)
        let rects = T.baseRects(in: rect, excluding: [CGRect(x: 40, y: 10, width: 60, height: 10)])
        #expect(rects == [
            CGRect(x: 0, y: 0, width: 100, height: 10),
            CGRect(x: 0, y: 10, width: 40, height: 10),
            CGRect(x: 0, y: 20, width: 100, height: 30),
        ])
    }
}
