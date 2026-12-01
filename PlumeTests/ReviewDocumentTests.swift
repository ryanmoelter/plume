import AppKit
import Foundation
import SwiftUI
import Testing

@testable import Plume

struct ReviewDocumentTests {
    static func file(_ path: String, added: Int = 2, removed: Int = 1, kind: DiffChangeKind = .modified) -> DiffFileSummary {
        DiffFileSummary(path: path, kind: kind, addedLines: added, removedLines: removed)
    }

    static func body(_ path: String, lines: [String], startingAt start: Int = 1) -> ReviewFileBody {
        let diffLines = lines.enumerated().map { offset, text in
            DiffLine(kind: .added, text: text, oldNumber: nil, newNumber: start + offset)
        }
        let hunk = DiffHunk(header: "@@ -0,0 +\(start),\(lines.count) @@", oldStart: 0, oldCount: 0, newStart: start, newCount: lines.count, lines: diffLines)
        return ReviewDocument.body(for: .text([hunk]), path: path)
    }

    static func loaded(_ path: String, lines: [String], version: Int = 1) -> ReviewContentState {
        .loaded(body(path, lines: lines), version: version)
    }

    @Test func estimatesAddedFilesAsOneHunkAndModifiedOnesWithContext() {
        #expect(ReviewDocument.estimatedRows(for: Self.file("a", added: 0, removed: 0)) == 1)
        #expect(ReviewDocument.estimatedRows(for: Self.file("a", added: 30, removed: 0, kind: .added)) == 31)
        // 24 changed lines read as two hunks of seven rows each.
        #expect(ReviewDocument.estimatedRows(for: Self.file("a", added: 20, removed: 4)) == 24 + 2 * 7)
    }

    @Test func segmentPlacesADraftAfterTheLineItEndsAt() throws {
        let comment = try #require(ReviewComment(path: "a.swift", lines: [
            DiffLine(kind: .added, text: "one", oldNumber: nil, newNumber: 1),
            DiffLine(kind: .added, text: "two", oldNumber: nil, newNumber: 2),
        ]))
        let segment = ReviewDocument.segment(
            file: Self.file("a.swift"),
            state: Self.loaded("a.swift", lines: ["one", "two", "three"]),
            collapsed: false,
            comments: [comment]
        )
        let kinds = segment.rows.map(\.identity)
        #expect(kinds == [
            .fileHeader("a.swift"),
            .hunk("a.swift", "@@ -0,0 +1,3 @@"),
            .line("a.swift", old: nil, new: 1, "one"),
            .line("a.swift", old: nil, new: 2, "two"),
            .comment(comment.id),
            .line("a.swift", old: nil, new: 3, "three"),
        ])
    }

    @Test func collapsedAndPendingFilesShowOnlyTheirHeaderAndEstimate() {
        let file = Self.file("a.swift")
        let collapsed = ReviewDocument.segment(file: file, state: Self.loaded("a.swift", lines: ["x"]), collapsed: true, comments: [])
        #expect(collapsed.rows.map(\.identity) == [.fileHeader("a.swift")])
        let pending = ReviewDocument.segment(file: file, state: nil, collapsed: false, comments: [])
        #expect(pending.rows.last?.kind == .placeholder(.pending(estimatedRows: ReviewDocument.estimatedRows(for: file))))
    }

    @Test func proseWrapsAndHasNoColumns() {
        guard case .text(let body) = Self.body("README.md", lines: ["a long line of prose"]) else {
            Issue.record("expected text")
            return
        }
        #expect(body.columns == 0)
        #expect(body.wraps)
    }

    // MARK: Changes

    static func segment(_ path: String, lines: [String]?, collapsed: Bool = false) -> ReviewDocumentSegment {
        ReviewDocument.segment(
            file: file(path),
            state: lines.map { loaded(path, lines: $0) },
            collapsed: collapsed,
            comments: []
        )
    }

    @Test func anEditInPlaceReloadsOnlyThatRow() {
        let old = [Self.segment("a", lines: ["one", "two", "three"])]
        let new = [Self.segment("a", lines: ["one", "TWO", "three"])]
        // A changed text is a new identity, so the middle run is the same
        // length and reloads.
        #expect(ReviewDocumentChanges.between(old, new) == ReviewDocumentChanges(reloaded: [3]))
    }

    @Test func anInsertedLineReplacesTheRunItShifted() {
        let old = [Self.segment("a", lines: ["one", "three"]), Self.segment("b", lines: ["x"])]
        let new = [Self.segment("a", lines: ["one", "two", "three"]), Self.segment("b", lines: ["x"])]
        let changes = ReviewDocumentChanges.between(old, new)
        // The hunk header's counts and the later new numbers changed, so
        // only the file header survives the prefix.
        #expect(changes.removed == IndexSet(1...3))
        #expect(changes.inserted == IndexSet(1...4))
        #expect(changes.reloaded.isEmpty)
    }

    @Test func filesComingAndGoingInsertAndRemoveTheirRows() {
        let a = Self.segment("a", lines: ["one"])
        let b = Self.segment("b", lines: ["two", "three"])
        let c = Self.segment("c", lines: ["four"])
        let changes = ReviewDocumentChanges.between([a, b], [a, c])
        #expect(changes.removed == IndexSet(3..<7))
        #expect(changes.inserted == IndexSet(3..<6))
    }

    @Test func collapsingReloadsTheHeaderAndRemovesTheBody() {
        let open = Self.segment("a", lines: ["one", "two"])
        let closed = Self.segment("a", lines: ["one", "two"], collapsed: true)
        let changes = ReviewDocumentChanges.between([open], [closed])
        #expect(changes.reloaded == [0])
        #expect(changes.removed == IndexSet(1...3))
        #expect(changes.inserted.isEmpty)
    }

    // MARK: Context and layouts

    /// The two-hunk, 100-line file of `DiffContextExpanderTests`, with its
    /// new side.
    static func expandable(version: Int = 1) -> ReviewContentState {
        .loaded(
            ReviewDocument.body(for: .text(DiffContextExpanderTests.hunks), path: "a.swift", newLines: DiffContextExpanderTests.newLines),
            version: version
        )
    }

    @Test func unifiedRowsPutAnExpanderInEveryGap() {
        let segment = ReviewDocument.segment(file: Self.file("a.swift"), state: Self.expandable(), collapsed: false, comments: [])
        #expect(segment.rows.map(\.identity) == [
            .fileHeader("a.swift"),
            .expander("a.swift", 0),
            .line("a.swift", old: 10, new: nil, "old 10"),
            .line("a.swift", old: nil, new: 10, "new 10"),
            .expander("a.swift", 1),
            .line("a.swift", old: 50, new: nil, "old 50"),
            .line("a.swift", old: nil, new: 50, "new 50"),
            .expander("a.swift", 2),
        ])
        guard case .expander(let top) = segment.rows[1].kind, case .expander(let bottom) = segment.rows[7].kind else {
            Issue.record("expected expanders")
            return
        }
        #expect(top.header == "@@ -10,1 +10,1 @@ first")
        #expect(top.isTop && !top.isBottom)
        #expect(bottom.isBottom && bottom.gap.count == 50)
    }

    @Test func splitRowsPairEachChangeWithItsEmphasis() {
        let segment = ReviewDocument.segment(
            file: Self.file("a.swift"), state: Self.expandable(), collapsed: false, comments: [], layout: .split
        )
        #expect(segment.columns == 0)
        let splits = segment.rows.compactMap { row -> ReviewSplitLine? in
            if case .splitLine(let split) = row.kind { return split }
            return nil
        }
        #expect(splits.count == 2)
        #expect(splits[0].left?.oldNumber == 10 && splits[0].right?.newNumber == 10)
        #expect(splits[0].leftEmphasis == 0..<3 && splits[0].rightEmphasis == 0..<3)
        #expect(segment.rows.filter { if case .expander = $0.kind { true } else { false } }.count == 3)
    }

    @Test func anExpandedGapShowsItsContextAndKeepsTheRestBehindAnExpander() throws {
        let segment = ReviewDocument.segment(
            file: Self.file("a.swift"), state: Self.expandable(), collapsed: false, comments: [],
            expansions: [1: DiffContextExpander.Expansion(fromTop: 2)]
        )
        let ids = segment.rows.map(\.identity)
        let added = try #require(ids.firstIndex(of: .line("a.swift", old: nil, new: 10, "new 10")))
        #expect(Array(ids[added + 1 ... added + 3]) == [
            .line("a.swift", old: 11, new: 11, "line 11"),
            .line("a.swift", old: 12, new: 12, "line 12"),
            .expander("a.swift", 1),
        ])
    }

    @Test func expandedContextTakesNoDraftWhenCommentsStayInTheDiff() throws {
        let expansions = [1: DiffContextExpander.Expansion(fromTop: 2)]
        let segment = ReviewDocument.segment(
            file: Self.file("a.swift"), state: Self.expandable(), collapsed: false, comments: [],
            expansions: expansions, commentsStayInDiff: true
        )
        let ids = segment.rows.map(\.identity)
        let context = try #require(ids.firstIndex(of: .line("a.swift", old: 11, new: 11, "line 11")))
        let added = try #require(ids.firstIndex(of: .line("a.swift", old: nil, new: 10, "new 10")))
        #expect(segment.uncommentableRows.filter { segment.rows[$0].isLine } == [context, context + 1])
        #expect(!segment.uncommentableRows.contains(added))
        #expect(ReviewLineSelection.rows(from: added, to: context + 1, in: segment.rows, isBlocked: segment.uncommentableRows.contains) == added...added)

        let open = ReviewDocument.segment(
            file: Self.file("a.swift"), state: Self.expandable(), collapsed: false, comments: [], expansions: expansions
        )
        #expect(open.uncommentableRows.isEmpty)
    }

    @Test func onlyTheModelsExpansionCountsAsHighlightedByTheModel() {
        let gap = DiffContextExpander.Gap(index: 1, old: 10..<30, new: 10..<30)
        let expansions = [1: DiffContextExpander.Expansion(fromTop: 2, fromBottom: 3)]
        let shown = (5..<35).filter { ReviewDocument.isShown($0, by: expansions, in: [gap]) }
        #expect(shown == [10, 11, 27, 28, 29])
    }

    @Test func aFileWhoseNewSideIsUnreadCountsInnerGapsButNotTheTrailingOne() throws {
        let state = ReviewContentState.loaded(
            ReviewDocument.body(for: .text(DiffContextExpanderTests.hunks), path: "a.swift", hasNewSide: true),
            version: 1
        )
        let segment = ReviewDocument.segment(file: Self.file("a.swift"), state: state, collapsed: false, comments: [])
        let gaps = segment.rows.compactMap { row -> ReviewGapRow? in
            if case .expander(let gap) = row.kind { return gap }
            return nil
        }
        #expect(gaps.count == 3)
        #expect(gaps[0].isCountKnown && gaps[1].isCountKnown)
        #expect(gaps[1].gap.count == 39)
        let bottom = try #require(gaps.last)
        #expect(bottom.isBottom && !bottom.isCountKnown)
    }

    @Test func aDiffEndsAtTheLastLineOnlyWhenItSaysSo() {
        let added = DiffHunk(header: "@@ -0,0 +1,1 @@", oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [
            DiffLine(kind: .added, text: "one", oldNumber: nil, newNumber: 1),
        ])
        #expect(DiffContextExpander.endsAtLastLine([added]))
        #expect(!DiffContextExpander.endsAtLastLine(DiffContextExpanderTests.hunks))
    }

    @Test func aFileWithoutItsNewSideKeepsPlainHunkHeaders() {
        let segment = Self.segment("a", lines: ["one"])
        #expect(!segment.rows.contains { if case .expander = $0.kind { true } else { false } })
    }

    @Test func aThreadInsideAHiddenGapShowsAfterItsLine() throws {
        let thread = ReviewInlineThread(id: "t1", path: "a.swift", side: .new, line: 30, startLine: 28)
        let segment = ReviewDocument.segment(
            file: Self.file("a.swift"), state: Self.expandable(), collapsed: false, comments: [], threads: [thread]
        )
        let ids = segment.rows.map(\.identity)
        let line = try #require(ids.firstIndex(of: .line("a.swift", old: 30, new: 30, "line 30")))
        #expect(ids[line + 1] == .thread("t1"))
        #expect(segment.threadMarks[line] == [.new])
        let start = try #require(ids.firstIndex(of: .line("a.swift", old: 28, new: 28, "line 28")))
        #expect(segment.draftedRows.contains(integersIn: start...line))
        #expect(ids.contains(.expander("a.swift", 1)), "the rest of the gap stays hidden")
        guard case .fileHeader(_, _, let count) = segment.rows[0].kind else {
            Issue.record("expected a header")
            return
        }
        #expect(count == 1)
    }

    @Test func theHeaderCountsOnlySavedDrafts() throws {
        let saved = ReviewComment(path: "a.swift", side: .new, lines: 2...2, quote: ["line 2"], body: "kept")
        let empty = ReviewComment(path: "a.swift", side: .new, lines: 4...4, quote: ["line 4"], body: "  ")
        let segment = ReviewDocument.segment(
            file: Self.file("a.swift"), state: Self.expandable(), collapsed: false, comments: [saved, empty], threads: []
        )
        guard case .fileHeader(_, _, let count) = segment.rows[0].kind else {
            Issue.record("expected a header")
            return
        }
        #expect(count == 1)
    }

    @Test func tokenBreaksFollowPunctuationAndMapOffsets() {
        let breaks = ReviewTokenBreaks("a.b(c, d)")
        #expect(breaks.text == "a.\u{200B}b(\u{200B}c, d)")
        #expect(breaks.offset(0) == 0)
        #expect(breaks.offset(2) == 3)
        #expect(breaks.range(2..<5) == 3..<7)
    }

    @Test func anOldSideThreadAnchorsOnTheRemovedLineInSplit() throws {
        let thread = ReviewInlineThread(id: "t2", path: "a.swift", side: .old, line: 10)
        let segment = ReviewDocument.segment(
            file: Self.file("a.swift"), state: Self.expandable(), collapsed: false, comments: [], threads: [thread], layout: .split
        )
        let row = try #require(segment.rows.firstIndex { $0.kind == .thread("t2") })
        #expect(segment.rows[row - 1].line(on: .old)?.oldNumber == 10)
        #expect(segment.threadMarks[row - 1] == [.old])
    }

    @Test func aLoadReplacesTheEstimateWithLines() {
        let pending = Self.segment("a", lines: nil)
        let loaded = Self.segment("a", lines: ["one", "two"])
        let changes = ReviewDocumentChanges.between([pending], [loaded])
        #expect(changes.removed == [1])
        #expect(changes.inserted == IndexSet(1...3))
    }
}

/// The document mounted in an offscreen window: a load above the viewport
/// must not move the line the reader is looking at.
@MainActor
struct ReviewDocumentControllerTests {
    static func makeWindow(_ controller: ReviewDocumentController) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        window.contentView = controller.scrollView
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    /// Lays out and turns the run loop until the table has a view for every
    /// visible row, which it makes a pass or two after it lays out.
    static func settle(_ window: NSWindow, _ controller: ReviewDocumentController) {
        let table = controller.tableView
        let deadline = Date(timeIntervalSinceNow: 5)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            let visible = table.rows(in: table.visibleRect)
            let made = (visible.lowerBound..<visible.upperBound).allSatisfy { table.view(atColumn: 0, row: $0, makeIfNecessary: false) != nil }
            if made { return }
        } while Date() < deadline
    }

    static var appearance: ReviewDocumentAppearance {
        ReviewDocumentAppearance(
            palette: Palette(colorScheme: .light, definitions: nil),
            font: .monospacedSystemFont(ofSize: 12, weight: .regular)
        )
    }

    @Test func aLoadAboveTheViewportKeepsTheTopLineInPlace() throws {
        let controller = ReviewDocumentController(appearance: Self.appearance)
        let window = Self.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        let lines = (1...200).map { "line \($0)" }
        let above = ReviewDocumentTests.file("a", added: 40, removed: 0)
        let pending = ReviewDocument.segment(file: above, state: nil, collapsed: false, comments: [])
        let below = ReviewDocumentTests.segment("b", lines: lines)
        controller.setSegments([pending, below])
        window.contentView?.layoutSubtreeIfNeeded()

        let target = try #require(controller.index(of: .line("b", old: nil, new: 100, "line 100"), in: "b"))
        let clip = controller.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: controller.tableView.rect(ofRow: target).minY))
        controller.scrollView.reflectScrolledClipView(clip)
        let before = clip.bounds.minY

        let loaded = ReviewDocument.segment(
            file: above,
            state: ReviewDocumentTests.loaded("a", lines: (1...5).map { "short \($0)" }),
            collapsed: false,
            comments: []
        )
        controller.setSegments([loaded, below])

        let moved = try #require(controller.index(of: .line("b", old: nil, new: 100, "line 100"), in: "b"))
        #expect(controller.tableView.rect(ofRow: moved).minY == clip.bounds.minY)
        // The estimate was 61 rows; a hunk and five lines replaced it.
        #expect(clip.bounds.minY < before)
    }

    @Test func theLeadingRowScrollsWithTheFilesAndIsNeverReportedAsOne() async throws {
        let controller = ReviewDocumentController(appearance: Self.appearance)
        var wanted: [[String]] = []
        var tops: [String] = []
        controller.actions.want = { wanted.append($0) }
        controller.actions.topFileChanged = { tops.append($0) }
        let window = Self.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        let leading = ReviewDocumentSegment(path: ReviewDocumentRow.leading.path, rows: [.leading], columns: 0)
        let file = ReviewDocumentTests.segment("b", lines: (1...200).map { "line \($0)" })
        controller.setSegments([leading, file])
        controller.setLeadingHeight(300)
        Self.settle(window, controller)
        await Task.yield()
        #expect(controller.tableView.rect(ofRow: 0).height == 300)
        #expect(controller.tableView.rect(ofRow: 1).minY == 300)
        #expect(wanted.last == ["b"])
        #expect(tops.allSatisfy { $0 == "b" })

        let target = try #require(controller.index(of: .line("b", old: nil, new: 100, "line 100"), in: "b"))
        let clip = controller.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: controller.tableView.rect(ofRow: target).minY))
        controller.scrollView.reflectScrolledClipView(clip)
        controller.setLeadingHeight(500)
        #expect(controller.tableView.rect(ofRow: target).minY == clip.bounds.minY)

        var revealed = false
        controller.reveal(ReviewDocumentRow.leading.path) { revealed = true }
        #expect(clip.bounds.minY == 0)
        await Task.yield()
        #expect(revealed)
        #expect(!tops.contains(ReviewDocumentRow.leading.path))
    }

    /// The registry lists a gutter only for a line row the table shows: not a
    /// collapsed file's lines, and not a row the table prepared beyond the
    /// visible rect while scrolling.
    @Test func onlyShownLinesKeepAGutterInTheRegistry() throws {
        let controller = ReviewDocumentController(appearance: Self.appearance)
        let window = Self.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        window.orderFrontRegardless()
        let table = controller.tableView
        func labels() -> [String] {
            ControlRegistry.shared.entries(id: AccessibilityID.reviewDiffGutter)
                .filter { $0.entry.window === window }
                .compactMap(\.entry.label)
        }
        func shownLines() -> [String] {
            let visible = table.rows(in: table.visibleRect)
            return (visible.lowerBound..<visible.upperBound).compactMap { row -> String? in
                let item = controller.rows[row]
                guard case .line(let line, _, _) = item.kind else { return nil }
                return "\(item.path):\(line.oldNumber.map(String.init) ?? "-"):\(line.newNumber.map(String.init) ?? "-")"
            }
        }
        let long = (1...200).map { "line \($0)" }
        controller.setSegments([ReviewDocumentTests.segment("a", lines: ["one", "two", "three"]), ReviewDocumentTests.segment("b", lines: long)])
        Self.settle(window, controller)
        #expect(labels().contains { $0.hasPrefix("a:") })
        #expect(Set(labels()) == Set(shownLines()))

        controller.setSegments([ReviewDocumentTests.segment("a", lines: ["one", "two", "three"], collapsed: true), ReviewDocumentTests.segment("b", lines: long)])
        Self.settle(window, controller)
        #expect(!labels().contains { $0.hasPrefix("a:") })
        #expect(Set(labels()) == Set(shownLines()))

        table.scroll(NSPoint(x: 0, y: 2000))
        Self.settle(window, controller)
        #expect(Set(labels()) == Set(shownLines()), "registered \(labels().count), shown \(shownLines().count)")
    }

    /// A press, drag and release in the gutter: the rows under the drag tint
    /// while it lasts, the release drafts a comment on every line it covered
    /// in the file it started in, and Esc drafts nothing.
    @Test func aGutterDragDraftsACommentOnItsLines() throws {
        let controller = ReviewDocumentController(appearance: Self.appearance)
        var drafted: [(String, [Int])] = []
        controller.actions.comment = { path, lines, _, _ in drafted.append((path, lines.compactMap(\.newNumber))) }
        let window = Self.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        window.orderFrontRegardless()
        controller.setSegments([ReviewDocumentTests.segment("a", lines: ["one", "two", "three"]), ReviewDocumentTests.segment("b", lines: ["four"])])
        Self.settle(window, controller)
        let table = controller.tableView
        func point(ofRow row: Int) -> NSPoint {
            table.convert(NSPoint(x: 10, y: table.rect(ofRow: row).midY), to: nil)
        }
        func event(_ type: NSEvent.EventType, row: Int) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: point(ofRow: row), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        // header a, hunk, one, two, three, header b, hunk, four
        controller.gutter.mouseDown(row: 2, event: try event(.leftMouseDown, row: 2))
        NSApp.sendEvent(try event(.leftMouseDragged, row: 7))
        #expect(controller.selectingRows == 2...4)
        #expect(controller.highlight(ofRow: 3) == .selecting)
        NSApp.sendEvent(try event(.leftMouseUp, row: 7))
        #expect(controller.selectingRows == nil)
        #expect(drafted.count == 1)
        #expect(drafted.first?.0 == "a" && drafted.first?.1 == [1, 2, 3])

        controller.gutter.mouseDown(row: 3, event: try event(.leftMouseDown, row: 3))
        NSApp.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        )))
        #expect(controller.selectingRows == nil)
        NSApp.sendEvent(try event(.leftMouseUp, row: 3))
        #expect(drafted.count == 1)

        controller.gutter.click(row: 7, extending: false)
        #expect(drafted.last?.0 == "b" && drafted.last?.1 == [1])
    }

    @Test func switchingLayoutKeepsTheTopLineAndAClickPicksItsHalf() throws {
        let controller = ReviewDocumentController(appearance: Self.appearance)
        var sides: [DiffSide?] = []
        controller.actions.comment = { _, _, side, _ in sides.append(side) }
        let window = Self.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        let lines = (1...200).map { "line \($0)" }
        func segment(_ layout: ReviewDiffLayout) -> ReviewDocumentSegment {
            ReviewDocument.segment(
                file: ReviewDocumentTests.file("b"), state: ReviewDocumentTests.loaded("b", lines: lines),
                collapsed: false, comments: [], layout: layout
            )
        }
        controller.setSegments([segment(.unified)])
        Self.settle(window, controller)
        let target = try #require(controller.index(of: .line("b", old: nil, new: 100, "line 100"), in: "b"))
        let clip = controller.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: controller.tableView.rect(ofRow: target).minY))
        controller.scrollView.reflectScrolledClipView(clip)

        controller.setSegments([segment(.split)], relayout: true)
        Self.settle(window, controller)
        let top = controller.tableView.row(at: NSPoint(x: 0, y: clip.bounds.minY))
        #expect(controller.rows[top].numbers?.new == 100)
        #expect(controller.rows.contains { if case .splitLine = $0.kind { true } else { false } })

        controller.gutter.click(row: top, side: .new, extending: false)
        controller.gutter.click(row: top, side: .old, extending: false)
        #expect(sides == [.new], "an added line has no old half to comment on")
    }
}
