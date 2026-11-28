import Foundation

/// The unchanged lines a diff leaves out of a file, and the hunks that result
/// from showing some of them.
///
/// Line ranges are 1-based and half-open. Within a gap every line is
/// unchanged, so its old and new ranges have the same length and differ by
/// a fixed offset.
nonisolated enum DiffContextExpander {
    struct Gap: Hashable, Sendable {
        /// 0 is above the first hunk, `hunks.count` below the last. Stays the
        /// gap's key however much of it is shown.
        let index: Int
        let old: Range<Int>
        let new: Range<Int>

        var count: Int { new.count }

        func oldNumber(forNew number: Int) -> Int { number - new.lowerBound + old.lowerBound }
        func newNumber(forOld number: Int) -> Int { number - old.lowerBound + new.lowerBound }
    }

    /// How much of a gap the reader has shown, from each end.
    struct Expansion: Hashable, Sendable, Codable {
        /// Lines shown at the top of the gap, below the hunk above it.
        var fromTop = 0
        /// Lines shown at the bottom of the gap, above the hunk below it.
        var fromBottom = 0

        static let all = Expansion(fromTop: .max / 2, fromBottom: 0)
    }

    /// The hunks with any shown context merged in. `gaps[i]` is what still
    /// hides above `hunks[i]`, and the last entry what hides below the last
    /// hunk; nil where nothing hides.
    struct Result: Hashable, Sendable {
        var hunks: [DiffHunk]
        var gaps: [Gap?]
    }

    /// The first line a hunk covers, and the one after it. A side with no
    /// lines sits after its start line, as git numbers it.
    static func bounds(start: Int, count: Int) -> Range<Int> {
        count == 0 ? start + 1 ..< start + 1 : start ..< start + count
    }

    /// The gaps around `hunks`, including above the first and below the last.
    /// Pass a nil `newLineCount` when the new side is unknown; then there is
    /// no gap below the last hunk.
    static func gaps(of hunks: [DiffHunk], newLineCount: Int?) -> [Gap?] {
        guard !hunks.isEmpty else { return [] }
        var gaps: [Gap?] = []
        var oldNext = 1
        var newNext = 1
        for (index, hunk) in hunks.enumerated() {
            let old = bounds(start: hunk.oldStart, count: hunk.oldCount)
            let new = bounds(start: hunk.newStart, count: hunk.newCount)
            gaps.append(gap(index: index, old: oldNext ..< old.lowerBound, new: newNext ..< new.lowerBound))
            oldNext = old.upperBound
            newNext = new.upperBound
        }
        if let newLineCount, newLineCount >= newNext {
            let count = newLineCount - newNext + 1
            gaps.append(gap(index: hunks.count, old: oldNext ..< oldNext + count, new: newNext ..< newNext + count))
        } else {
            gaps.append(nil)
        }
        return gaps
    }

    /// Whether the diff itself shows that nothing follows the last hunk: an
    /// added file's one hunk, or a last new line with no newline after it.
    static func endsAtLastLine(_ hunks: [DiffHunk]) -> Bool {
        guard let last = hunks.last else { return true }
        if hunks.count == 1, last.oldCount == 0, last.newStart <= 1 { return true }
        return last.lines.last(where: { $0.newNumber != nil })?.missingNewline == true
    }

    private static func gap(index: Int, old: Range<Int>, new: Range<Int>) -> Gap? {
        guard !new.isEmpty, old.count == new.count else { return nil }
        return Gap(index: index, old: old, new: new)
    }

    /// What of `gap` stays hidden after `expansion`, or nil when none does.
    static func remaining(_ gap: Gap, after expansion: Expansion) -> Gap? {
        let top = min(max(expansion.fromTop, 0), gap.count)
        let bottom = min(max(expansion.fromBottom, 0), gap.count - top)
        let new = gap.new.lowerBound + top ..< gap.new.upperBound - bottom
        guard !new.isEmpty else { return nil }
        let old = gap.oldNumber(forNew: new.lowerBound) ..< gap.oldNumber(forNew: new.upperBound)
        return Gap(index: gap.index, old: old, new: new)
    }

    /// The smallest widening of `expansion` that shows new line `number` with
    /// `margin` lines around it, from whichever end of the gap is nearer.
    /// Unchanged when the line is not in the gap or already shows.
    static func revealing(newLine number: Int, margin: Int = 3, in gap: Gap, expansion: Expansion) -> Expansion {
        guard gap.new.contains(number), let hidden = remaining(gap, after: expansion), hidden.new.contains(number) else {
            return expansion
        }
        var widened = expansion
        let fromTop = number - gap.new.lowerBound + 1 + margin
        let fromBottom = gap.new.upperBound - number + margin
        if number - hidden.new.lowerBound <= hidden.new.upperBound - 1 - number {
            widened.fromTop = max(widened.fromTop, fromTop)
        } else {
            widened.fromBottom = max(widened.fromBottom, fromBottom)
        }
        return widened
    }

    /// Merges the shown context into the hunks, joining two hunks when the
    /// gap between them shows in full. `newLines` is the new side, 0-based;
    /// a line past its end is left hidden.
    static func expand(
        _ hunks: [DiffHunk],
        newLines: [String]?,
        expansions: [Int: Expansion]
    ) -> Result {
        let gaps = gaps(of: hunks, newLineCount: newLines?.count)
        guard let newLines, !expansions.isEmpty else { return Result(hunks: hunks, gaps: gaps) }
        func context(_ range: Range<Int>, in gap: Gap) -> [DiffLine] {
            range.compactMap { number in
                guard newLines.indices.contains(number - 1) else { return nil }
                return DiffLine(kind: .context, text: newLines[number - 1], oldNumber: gap.oldNumber(forNew: number), newNumber: number)
            }
        }
        var result = Result(hunks: [], gaps: [])
        var pending: DiffHunk?
        var pendingGap: Gap?
        // A hidden run waiting for the hunk below it.
        var nextGap: Gap?
        func append(_ lines: [DiffLine]) {
            guard !lines.isEmpty else { return }
            if pending != nil {
                pending?.lines.append(contentsOf: lines)
            } else {
                pending = makeHunk(lines)
                pendingGap = nextGap
                nextGap = nil
            }
        }
        func flush() {
            guard let hunk = pending else { return }
            result.gaps.append(pendingGap)
            result.hunks.append(hunk)
            pending = nil
            pendingGap = nil
        }
        for index in 0 ... hunks.count {
            if let gap = gaps[index] {
                let hidden = remaining(gap, after: expansions[gap.index] ?? Expansion())
                append(context(gap.new.lowerBound ..< (hidden?.new.lowerBound ?? gap.new.upperBound), in: gap))
                if let hidden {
                    flush()
                    nextGap = hidden
                    append(context(hidden.new.upperBound ..< gap.new.upperBound, in: gap))
                }
            }
            if index < hunks.count {
                if pending == nil {
                    pending = hunks[index]
                    pendingGap = nextGap
                    nextGap = nil
                } else if let open = pending {
                    pending = DiffHunk(
                        header: open.header.isEmpty ? hunks[index].header : open.header,
                        oldStart: open.oldStart, oldCount: open.oldCount,
                        newStart: open.newStart, newCount: open.newCount,
                        lines: open.lines + hunks[index].lines
                    )
                }
            }
        }
        flush()
        result.gaps.append(nextGap)
        result.hunks = result.hunks.map(renumbered)
        return result
    }

    private static func makeHunk(_ lines: [DiffLine]) -> DiffHunk {
        DiffHunk(header: "", oldStart: 0, oldCount: 0, newStart: 0, newCount: 0, lines: lines)
    }

    /// Recounts a hunk from its lines, keeping the section heading git gave
    /// the first of the hunks it joined.
    private static func renumbered(_ hunk: DiffHunk) -> DiffHunk {
        let oldNumbers = hunk.lines.compactMap(\.oldNumber)
        let newNumbers = hunk.lines.compactMap(\.newNumber)
        let oldStart = oldNumbers.first ?? hunk.oldStart
        let newStart = newNumbers.first ?? hunk.newStart
        if hunk.oldStart == oldStart, hunk.newStart == newStart,
           hunk.oldCount == oldNumbers.count, hunk.newCount == newNumbers.count, !hunk.header.isEmpty {
            return hunk
        }
        let heading = section(of: hunk.header)
        let header = "@@ -\(oldStart),\(oldNumbers.count) +\(newStart),\(newNumbers.count) @@" + (heading.isEmpty ? "" : " " + heading)
        return DiffHunk(header: header, oldStart: oldStart, oldCount: oldNumbers.count, newStart: newStart, newCount: newNumbers.count, lines: hunk.lines)
    }

    /// The function or section name after a hunk header's second `@@`.
    static func section(of header: String) -> String {
        guard header.hasPrefix("@@"), let close = header.range(of: "@@", range: header.index(header.startIndex, offsetBy: 2) ..< header.endIndex) else {
            return ""
        }
        return header[close.upperBound...].trimmingCharacters(in: .whitespaces)
    }
}
