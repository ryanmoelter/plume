import Foundation

/// Moves drafts written against an older head onto the same code in a newer
/// head's diff, or marks them stale when that code is gone.
///
/// A draft moves to the run of lines in one hunk that reads as its quote, on
/// the draft's side of the same file. GitHub takes a comment only on a line
/// inside a hunk, so a quote found only outside the hunks, or split across
/// two, has no place. Several matches pick the one nearest the draft's old
/// line, and a tie picks none.
nonisolated enum PullRequestDraftReanchoring {
    struct File: Equatable, Sendable {
        let path: String
        /// The path at the base, for a renamed file.
        let oldPath: String?
        let hunks: [DiffHunk]

        init(path: String, oldPath: String? = nil, hunks: [DiffHunk]) {
            self.path = path
            self.oldPath = oldPath
            self.hunks = hunks
        }
    }

    /// Every draft not yet on `head`, placed on it or marked stale. A stale
    /// draft stays stale, and a draft already on `head` is left alone.
    static func reanchor(_ drafts: [ReviewComment], in files: [File], head: String) -> [ReviewComment] {
        drafts.map { draft in
            guard !draft.isStale, draft.headOid != head else { return draft }
            var moved = draft
            if let (path, lines) = place(draft, in: files) {
                moved.path = path
                moved.lines = lines
                moved.headOid = head
            } else {
                moved.isStale = true
            }
            return moved
        }
    }

    static func place(_ draft: ReviewComment, in files: [File]) -> (path: String, lines: ClosedRange<Int>)? {
        guard !draft.quote.isEmpty,
              let file = files.first(where: { $0.path == draft.path }) ?? files.first(where: { $0.oldPath == draft.path })
        else { return nil }
        var candidates = Set<ClosedRange<Int>>()
        for hunk in file.hunks {
            candidates.formUnion(matches(of: draft.quote, in: hunk.lines, side: draft.side))
            let sideLines = hunk.lines.filter { number(of: $0, on: draft.side) != nil }
            candidates.formUnion(matches(of: draft.quote, in: sideLines, side: draft.side))
        }
        let ranked = candidates
            .map { (range: $0, distance: abs($0.lowerBound - draft.lines.lowerBound)) }
            .sorted { $0.distance < $1.distance }
        guard let best = ranked.first else { return nil }
        if ranked.count > 1, ranked[1].distance == best.distance { return nil }
        return (file.path, best.range)
    }

    /// The side's line numbers of each window of `lines` that reads as
    /// `quote`, when the window has a line on that side.
    private static func matches(of quote: [String], in lines: [DiffLine], side: DiffSide) -> [ClosedRange<Int>] {
        guard lines.count >= quote.count else { return [] }
        var found: [ClosedRange<Int>] = []
        for start in 0 ... lines.count - quote.count {
            let window = lines[start ..< start + quote.count]
            guard zip(window, quote).allSatisfy({ $0.text == $1 }) else { continue }
            let numbers = window.compactMap { number(of: $0, on: side) }
            if let first = numbers.min(), let last = numbers.max() { found.append(first ... last) }
        }
        return found
    }

    private static func number(of line: DiffLine, on side: DiffSide) -> Int? {
        side == .new ? line.newNumber : line.oldNumber
    }
}
