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

    // MARK: Mapping lines through git

    /// `-U0` hunks between two heads: line 5 replaced, two lines inserted
    /// after line 10, lines 20–21 deleted.
    private static let headChange = [
        DiffHunk(header: "@@", oldStart: 5, oldCount: 1, newStart: 5, newCount: 1, lines: [removed("five", 5), added("FIVE", 5)]),
        DiffHunk(header: "@@", oldStart: 10, oldCount: 0, newStart: 11, newCount: 2, lines: [added("i1", 11), added("i2", 12)]),
        DiffHunk(header: "@@", oldStart: 20, oldCount: 2, newStart: 21, newCount: 0, lines: [removed("t", 20), removed("u", 21)]),
    ]

    @Test(arguments: [
        (1...4, 1...4 as ClosedRange<Int>?),
        (6...10, 6...10),
        (11...11, 13...13),
        (12...19, 14...21),
        (22...23, 22...23),
    ])
    func linesAroundAndBetweenHunksShiftByTheChangesAbove(_ old: ClosedRange<Int>, _ new: ClosedRange<Int>?) {
        #expect(PullRequestDraftReanchoring.mapLines(old, through: Self.headChange) == new)
    }

    @Test(arguments: [4...5, 5...5, 10...11, 9...12, 19...20, 21...21])
    func aRangeAChangeTouchesHasNoPlace(_ old: ClosedRange<Int>) {
        #expect(PullRequestDraftReanchoring.mapLines(old, through: Self.headChange) == nil)
    }

    @Test func contextLinesInAHunkMapExactly() {
        let hunk = Self.hunk([Self.context("a", 3, 3), Self.added("new", 4), Self.context("b", 4, 5), Self.removed("c", 5), Self.context("d", 6, 6)])
        #expect(PullRequestDraftReanchoring.mapLines(3...3, through: [hunk]) == 3...3)
        #expect(PullRequestDraftReanchoring.mapLines(4...4, through: [hunk]) == 5...5)
        #expect(PullRequestDraftReanchoring.mapLines(6...9, through: [hunk]) == 6...9)
        #expect(PullRequestDraftReanchoring.mapLines(3...4, through: [hunk]) == nil)
    }

    private static func gitDraft(
        _ path: String = "a.swift", side: DiffSide = .new, lines: ClosedRange<Int>, quote: [String]
    ) -> ReviewComment {
        ReviewComment(path: path, side: side, lines: lines, quote: quote, body: "note", headOid: "old", baseOid: "base")
    }

    /// The new pull request diff, with a hunk on each side around lines 10–16.
    private static let newDiff = [PullRequestDraftReanchoring.File(path: "a.swift", hunks: [hunk([
        context("x", 12, 12), removed("gone", 13), added("eleven", 13), context("y", 14, 14),
    ])])]

    @Test func aDraftFollowsGitAndChecksItsQuote() {
        let change = PullRequestDraftReanchoring.CommitChange(
            from: "old", to: "new", files: ["a.swift": .changed(path: "a.swift", hunks: Self.headChange)],
            targetLines: ["a.swift": (1...30).map { $0 == 13 ? "eleven" : "l\($0)" }]
        )
        let draft = Self.gitDraft(lines: 11...11, quote: ["gone", "eleven"])
        let moved = PullRequestDraftReanchoring.reanchor([draft], in: Self.newDiff, head: "new", base: "base", changes: [change])[0]
        #expect(moved.lines == 13...13)
        #expect(moved.headOid == "new")
        #expect(moved.baseOid == "base")
        #expect(!moved.isStale)

        let misquoted = Self.gitDraft(lines: 11...11, quote: ["something else"])
        let stale = PullRequestDraftReanchoring.reanchor([misquoted], in: Self.newDiff, head: "new", base: "base", changes: [change])[0]
        #expect(stale.isStale)
        #expect(stale.staleReason == .codeChanged)
    }

    @Test func editedRemovedAndOutsideTheDiffAreEachStaleForTheirReason() {
        let change = PullRequestDraftReanchoring.CommitChange(
            from: "old", to: "new",
            files: ["a.swift": .changed(path: "a.swift", hunks: Self.headChange), "gone.swift": .removed]
        )
        let drafts = [
            Self.gitDraft(lines: 5...5, quote: ["five"]),
            Self.gitDraft("gone.swift", lines: 1...1, quote: ["x"]),
            Self.gitDraft(lines: 1...1, quote: ["l1"]),
        ]
        let placed = PullRequestDraftReanchoring.reanchor(drafts, in: Self.newDiff, head: "new", base: "base", changes: [change])
        #expect(placed.map(\.staleReason) == [.codeChanged, .fileRemoved, .outsideDiff])
        #expect(placed.allSatisfy { $0.isStale && $0.headOid == "old" })
    }

    @Test func aRenameMovesTheDraftsPath() {
        let renamed = [PullRequestDraftReanchoring.File(path: "b.swift", oldPath: "a.swift", hunks: Self.newDiff[0].hunks)]
        let change = PullRequestDraftReanchoring.CommitChange(from: "old", to: "new", files: ["a.swift": .changed(path: "b.swift", hunks: [])])
        let moved = PullRequestDraftReanchoring.reanchor(
            [Self.gitDraft(lines: 13...13, quote: ["eleven"])], in: renamed, head: "new", base: "base", changes: [change]
        )[0]
        #expect(moved.path == "b.swift")
        #expect(moved.lines == 13...13)
        #expect(!moved.isStale)
    }

    @Test func anOldSideDraftStaysPutOnTheSameBaseAndFollowsAMovedOne() {
        let draft = Self.gitDraft(side: .old, lines: 13...13, quote: ["gone"])
        let same = PullRequestDraftReanchoring.reanchor([draft], in: Self.newDiff, head: "new", base: "base")[0]
        #expect(same.lines == 13...13)
        #expect(!same.isStale)

        let baseMoved = PullRequestDraftReanchoring.CommitChange(
            from: "base", to: "base2",
            files: ["a.swift": .changed(path: "a.swift", hunks: [Self.hunk([Self.added("top", 1)])])]
        )
        let shifted = PullRequestDraftReanchoring.reanchor(
            [Self.gitDraft(side: .old, lines: 11...11, quote: ["x"])], in: Self.newDiff, head: "new", base: "base2", changes: [baseMoved]
        )[0]
        #expect(shifted.lines == 12...12)
        #expect(shifted.baseOid == "base2")
    }

    @Test func aDraftWhoseCommitIsGoneFallsBackToItsText() {
        let draft = Self.gitDraft(lines: 40...40, quote: ["eleven"])
        let moved = PullRequestDraftReanchoring.reanchor([draft], in: Self.newDiff, head: "new", base: "base", changes: [])[0]
        #expect(moved.lines == 13...13)
        let lost = PullRequestDraftReanchoring.reanchor(
            [Self.gitDraft(lines: 40...40, quote: ["nowhere"])], in: Self.newDiff, head: "new", base: "base"
        )[0]
        #expect(lost.staleReason == .notFound)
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
