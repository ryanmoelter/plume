import Foundation

/// Moves drafts written against an older head onto a newer head's diff, or
/// marks them stale.
///
/// A draft's anchor is a commit, a path, a side and a range of lines. Its
/// lines follow git's diff from that commit to the new one: the head for the
/// new side, the merge base for the old side. A range any change touches is
/// stale, and so is one that lands outside the new diff's hunks, since
/// GitHub takes a comment only on a line inside one.
///
/// When the draft's commit is gone from the clone, the draft moves instead
/// to the run of lines in one hunk that reads as its quote, nearest its old
/// line; a tie picks none.
nonisolated enum PullRequestDraftReanchoring {
    /// One file of the new head's pull request diff.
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

    enum FileChange: Equatable, Sendable {
        /// Nil `hunks` is a change git can't show by line, such as a binary file.
        case changed(path: String, hunks: [DiffHunk]?)
        case removed
    }

    /// How the files at `from` became those at `to`.
    struct CommitChange: Equatable, Sendable {
        let from: String
        let to: String
        /// Keyed by the path at `from`. A path not listed is unchanged.
        let files: [String: FileChange]
        /// The lines at `to` of each path a draft lands on, to check against
        /// the draft's quote. A path not listed skips the check.
        let targetLines: [String: [String]]

        init(from: String, to: String, files: [String: FileChange], targetLines: [String: [String]] = [:]) {
            self.from = from
            self.to = to
            self.files = files
            self.targetLines = targetLines
        }
    }

    /// Every draft not yet on `head`, placed on it or marked stale. A stale
    /// draft stays stale, and a draft already on `head` is left alone.
    /// `base` is the new diff's merge base.
    static func reanchor(
        _ drafts: [ReviewComment],
        in files: [File],
        head: String,
        base: String? = nil,
        changes: [CommitChange] = []
    ) -> [ReviewComment] {
        drafts.map { draft in
            guard !draft.isStale, draft.headOid != head else { return draft }
            var moved = draft
            switch locate(draft, in: files, head: head, base: base, changes: changes) {
            case .success(let (path, lines)):
                moved.path = path
                moved.lines = lines
                moved.headOid = head
                moved.baseOid = base
            case .failure(let reason):
                moved.isStale = true
                moved.staleReason = reason.reason
            }
            return moved
        }
    }

    struct Stale: Error {
        let reason: ReviewComment.StaleReason
    }

    static func locate(
        _ draft: ReviewComment, in files: [File], head: String, base: String?, changes: [CommitChange]
    ) -> Result<(path: String, lines: ClosedRange<Int>), Stale> {
        let target = draft.side == .new ? head : base
        guard let from = draft.anchorOid, let target,
              from == target || changes.contains(where: { $0.from == from && $0.to == target })
        else {
            return place(draft, in: files).map { .success($0) } ?? .failure(Stale(reason: .notFound))
        }
        let change = changes.first { $0.from == from && $0.to == target }
        let path: String
        let lines: ClosedRange<Int>
        switch change?.files[draft.path] {
        case nil:
            (path, lines) = (draft.path, draft.lines)
        case .removed:
            return .failure(Stale(reason: .fileRemoved))
        case .changed(let newPath, let hunks):
            guard let hunks, let mapped = mapLines(draft.lines, through: hunks) else {
                return .failure(Stale(reason: .codeChanged))
            }
            (path, lines) = (newPath, mapped)
        }
        if let text = change?.targetLines[path] {
            let read = lines.map { text.indices.contains($0 - 1) ? text[$0 - 1] : nil }
            guard read.allSatisfy({ $0 != nil }), isSubsequence(read.compactMap { $0 }, of: draft.quote) else {
                return .failure(Stale(reason: .codeChanged))
            }
        }
        guard let file = files.first(where: { $0.path == path }), inOneHunk(lines, side: draft.side, of: file.hunks) else {
            return .failure(Stale(reason: .outsideDiff))
        }
        return .success((path, lines))
    }

    /// Where `range` sits after `hunks`, or nil when a hunk removes or
    /// inserts a line within it.
    static func mapLines(_ range: ClosedRange<Int>, through hunks: [DiffHunk]) -> ClosedRange<Int>? {
        let mapped = range.map { mapLine($0, through: hunks) }
        guard let first = mapped.first ?? nil, let last = mapped.last ?? nil,
              mapped.allSatisfy({ $0 != nil }), last - first == range.count - 1
        else { return nil }
        return first ... last
    }

    /// Where old line `number` sits after `hunks`, or nil when they remove it.
    static func mapLine(_ number: Int, through hunks: [DiffHunk]) -> Int? {
        var delta = 0
        for hunk in hunks {
            // `-k,0` inserts after line k.
            if hunk.oldCount == 0 {
                guard hunk.oldStart < number else { break }
                delta += hunk.newCount
                continue
            }
            let oldEnd = hunk.oldStart + hunk.oldCount - 1
            if oldEnd < number {
                delta += hunk.newCount - hunk.oldCount
                continue
            }
            guard hunk.oldStart <= number else { break }
            guard let line = hunk.lines.first(where: { $0.oldNumber == number }) else { return nil }
            return line.kind == .context ? line.newNumber : nil
        }
        return number + delta
    }

    /// Whether `lines` are in order within `quote`, which also holds the
    /// other side's lines of a selection across removed and added lines.
    private static func isSubsequence(_ lines: [String], of quote: [String]) -> Bool {
        var remaining = quote[...]
        for line in lines {
            guard let index = remaining.firstIndex(of: line) else { return false }
            remaining = remaining[(index + 1)...]
        }
        return true
    }

    private static func inOneHunk(_ lines: ClosedRange<Int>, side: DiffSide, of hunks: [DiffHunk]) -> Bool {
        hunks.contains { hunk in
            let numbers = Set(hunk.lines.compactMap { number(of: $0, on: side) })
            return numbers.contains(lines.lowerBound) && numbers.contains(lines.upperBound)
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
