import Foundation
import Testing
@testable import Plume

/// Drafts written against an older head move onto the same code in the new
/// head's hunks, keep to one hunk, prefer the nearest of several matches,
/// and turn stale when the code is gone or ambiguous.
nonisolated struct PullRequestDraftReanchoringTests {
    private static func context(_ text: String, _ old: Int, _ new: Int) -> DiffLine {
        DiffLine(kind: .context, text: text, oldNumber: old, newNumber: new)
    }

    private static func added(_ text: String, _ new: Int) -> DiffLine {
        DiffLine(kind: .added, text: text, oldNumber: nil, newNumber: new)
    }

    private static func removed(_ text: String, _ old: Int) -> DiffLine {
        DiffLine(kind: .removed, text: text, oldNumber: old, newNumber: nil)
    }

    private static func hunk(_ lines: [DiffLine]) -> DiffHunk {
        let old = lines.compactMap(\.oldNumber)
        let new = lines.compactMap(\.newNumber)
        return DiffHunk(
            header: "@@", oldStart: old.first ?? 0, oldCount: old.count, newStart: new.first ?? 0, newCount: new.count, lines: lines
        )
    }

    private static func draft(
        _ path: String = "a.swift", side: DiffSide = .new, lines: ClosedRange<Int>, quote: [String], head: String? = "old"
    ) -> ReviewComment {
        ReviewComment(path: path, side: side, lines: lines, quote: quote, body: "note", headOid: head)
    }

    private static func place(_ draft: ReviewComment, in files: [PullRequestDraftReanchoring.File]) -> ReviewComment {
        PullRequestDraftReanchoring.reanchor([draft], in: files, head: "new")[0]
    }

    @Test func aDraftFollowsItsLinesDown() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [Self.hunk([
            Self.added("inserted 1", 10), Self.added("inserted 2", 11), Self.added("inserted 3", 12), Self.added("let b = 2", 13),
        ])])
        let moved = Self.place(Self.draft(lines: 10...10, quote: ["let b = 2"]), in: [file])
        #expect(moved.lines == 13...13)
        #expect(moved.headOid == "new")
        #expect(!moved.isStale)
    }

    @Test func aDraftFollowsItsLinesUp() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [Self.hunk([
            Self.added("one", 4), Self.added("two", 5), Self.added("three", 6),
        ])])
        let moved = Self.place(Self.draft(lines: 8...9, quote: ["two", "three"]), in: [file])
        #expect(moved.lines == 5...6)
        #expect(moved.headOid == "new")
    }

    @Test func theNearestOfSeveralMatchesWins() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [
            Self.hunk([Self.added("}", 5)]),
            Self.hunk([Self.added("}", 20)]),
        ])
        #expect(Self.place(Self.draft(lines: 7...7, quote: ["}"]), in: [file]).lines == 5...5)
        #expect(Self.place(Self.draft(lines: 18...18, quote: ["}"]), in: [file]).lines == 20...20)
    }

    @Test func aTieBetweenMatchesIsStale() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [Self.hunk([
            Self.added("}", 5), Self.added("x", 6), Self.added("x", 7), Self.added("x", 8), Self.added("}", 9),
        ])])
        let draft = Self.place(Self.draft(lines: 7...7, quote: ["}"]), in: [file])
        #expect(draft.isStale)
        #expect(draft.lines == 7...7)
        #expect(draft.headOid == "old")
    }

    @Test func aFileGoneFromTheDiffIsStale() {
        let other = PullRequestDraftReanchoring.File(path: "b.swift", hunks: [Self.hunk([Self.added("x", 1)])])
        #expect(Self.place(Self.draft(lines: 1...1, quote: ["x"]), in: [other]).isStale)
    }

    @Test func aRenamedFileTakesItsDraftsAlong() {
        let renamed = PullRequestDraftReanchoring.File(path: "b.swift", oldPath: "a.swift", hunks: [Self.hunk([
            Self.context("keep", 3, 3), Self.added("x", 4),
        ])])
        let moved = Self.place(Self.draft(lines: 4...4, quote: ["x"]), in: [renamed])
        #expect(moved.path == "b.swift")
        #expect(moved.lines == 4...4)
    }

    @Test func aRunSplitAcrossTwoHunksIsStale() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [
            Self.hunk([Self.added("p", 3)]),
            Self.hunk([Self.added("q", 30)]),
        ])
        #expect(Self.place(Self.draft(lines: 3...4, quote: ["p", "q"]), in: [file]).isStale)
    }

    @Test func linesNowOutsideEveryHunkAreStale() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [Self.hunk([Self.added("unrelated", 40)])])
        #expect(Self.place(Self.draft(lines: 3...3, quote: ["gone"]), in: [file]).isStale)
    }

    @Test func anOldSideDraftMatchesOldNumbers() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [Self.hunk([
            Self.context("a", 2, 2), Self.removed("dropped", 3), Self.added("kept", 3),
        ])])
        let moved = Self.place(Self.draft(side: .old, lines: 5...5, quote: ["dropped"]), in: [file])
        #expect(moved.side == .old)
        #expect(moved.lines == 3...3)
        #expect(Self.place(Self.draft(side: .old, lines: 3...3, quote: ["kept"]), in: [file]).isStale)
    }

    @Test func aUnifiedSelectionAcrossRemovedAndAddedLinesMatchesInOrder() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [Self.hunk([
            Self.context("pad", 8, 9), Self.removed("old", 9), Self.added("new", 10),
        ])])
        let moved = Self.place(Self.draft(lines: 4...4, quote: ["old", "new"]), in: [file])
        #expect(moved.lines == 10...10)
    }

    @Test func draftsOnTheHeadOrAlreadyStaleStayPut() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [Self.hunk([Self.added("x", 9)])])
        let current = Self.draft(lines: 2...2, quote: ["x"], head: "new")
        var stale = Self.draft(lines: 2...2, quote: ["x"])
        stale.isStale = true
        #expect(PullRequestDraftReanchoring.reanchor([current, stale], in: [file], head: "new") == [current, stale])
    }

    @Test func aDraftFromBeforeHeadsWereRecordedIsPlacedToo() {
        let file = PullRequestDraftReanchoring.File(path: "a.swift", hunks: [Self.hunk([Self.added("x", 2)])])
        let moved = Self.place(Self.draft(lines: 2...2, quote: ["x"], head: nil), in: [file])
        #expect(moved.lines == 2...2)
        #expect(moved.headOid == "new")
    }

    // MARK: Submitting

    @Test func submittingWaitsForEveryDraftToBeOnTheShownHead() {
        let placed = Self.draft(lines: 1...1, quote: ["x"], head: "new")
        let elsewhere = Self.draft(lines: 1...1, quote: ["x"], head: "old")
        var stale = elsewhere
        stale.isStale = true
        var unsaved = elsewhere
        unsaved.body = " "
        #expect(PullRequestFilesLogic.draftBlocker([placed, unsaved], shownHeadOid: "new") == nil)
        #expect(PullRequestFilesLogic.draftBlocker([placed, elsewhere], shownHeadOid: "new") != nil)
        #expect(PullRequestFilesLogic.draftBlocker([placed, stale], shownHeadOid: "new")?.contains("1 comment needs a new place") == true)
    }
}
