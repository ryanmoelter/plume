import Foundation

/// How the document lays out a file's lines.
nonisolated enum ReviewDiffLayout: String, CaseIterable, Sendable {
    case unified
    /// The base on the left, the change on the right.
    case split

    var title: String {
        switch self {
        case .unified: "Unified"
        case .split: "Split"
        }
    }
}

/// One row of a split file: the base's line on the left, the change's on the
/// right, either one absent.
nonisolated struct ReviewSplitLine: Equatable, Sendable {
    var left: DiffLine?
    var leftSpans: [CodeSyntax.Span] = []
    var right: DiffLine?
    var rightSpans: [CodeSyntax.Span] = []
    /// What changed within a removed line paired with an added one.
    var leftEmphasis: Range<Int>?
    var rightEmphasis: Range<Int>?

    func line(on side: DiffSide) -> DiffLine? {
        side == .old ? left : right
    }
}

/// The unchanged lines hidden between two hunks, or above the first or below
/// the last.
nonisolated struct ReviewGapRow: Equatable, Sendable {
    let gap: DiffContextExpander.Gap
    /// The `@@` header of the hunk below; nil below the last hunk.
    let header: String?
    /// False below the last hunk until the new side is read.
    var isCountKnown = true

    var isTop: Bool { gap.index == 0 }
    var isBottom: Bool { header == nil }
}

/// One row of the review document: every changed file, one after another.
nonisolated struct ReviewDocumentRow: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// `comments` counts the drafts and threads on the file.
        case fileHeader(DiffFileSummary, collapsed: Bool, comments: Int)
        /// A hunk with nothing hidden above it.
        case hunk(String)
        case expander(ReviewGapRow)
        /// `spans` color the text; `wraps` is set for prose, which soft-wraps
        /// instead of scrolling sideways.
        case line(DiffLine, spans: [CodeSyntax.Span], wraps: Bool)
        /// Always wraps within its half.
        case splitLine(ReviewSplitLine)
        case placeholder(ReviewFilePlaceholder)
        case images(DiffImagePair)
        case comment(UUID)
        case thread(String)
        /// The host's content above the first file.
        case leading
    }

    /// What a row is across reloads, so a relist can tell an edited row from
    /// a moved one and the scroll can stay on the line the reader was at.
    enum Identity: Hashable, Sendable {
        case fileHeader(String)
        case hunk(String, String)
        case expander(String, Int)
        case line(String, old: Int?, new: Int?, String)
        case splitLine(String, old: Int?, new: Int?, String?, String?)
        case placeholder(String)
        case images(String)
        case comment(UUID)
        case thread(String)
        case leading
    }

    /// No file has an empty path, so the leading row's segment never pairs
    /// with a file's.
    static let leading = ReviewDocumentRow(path: "", kind: .leading)

    let path: String
    let kind: Kind

    var identity: Identity {
        switch kind {
        case .fileHeader: .fileHeader(path)
        case .hunk(let header): .hunk(path, header)
        case .expander(let gap): .expander(path, gap.gap.index)
        case .line(let line, _, _): .line(path, old: line.oldNumber, new: line.newNumber, line.text)
        case .splitLine(let split):
            .splitLine(path, old: split.left?.oldNumber, new: split.right?.newNumber, split.left?.text, split.right?.text)
        case .placeholder: .placeholder(path)
        case .images: .images(path)
        case .comment(let id): .comment(id)
        case .thread(let id): .thread(id)
        case .leading: .leading
        }
    }

    var isLeading: Bool { kind == .leading }

    var isFileHeader: Bool {
        if case .fileHeader = kind { return true }
        return false
    }

    var isLine: Bool {
        switch kind {
        case .line, .splitLine: true
        default: false
        }
    }

    /// The row's line on `side`. A unified row has one line whatever the
    /// side; a split row given no side offers its right, else its left.
    func line(on side: DiffSide?) -> DiffLine? {
        switch kind {
        case .line(let line, _, _): line
        case .splitLine(let split): side.map(split.line(on:)) ?? split.right ?? split.left
        default: nil
        }
    }

    /// The old and new numbers a row shows, to find the same place in the
    /// other layout.
    var numbers: (old: Int?, new: Int?)? {
        switch kind {
        case .line(let line, _, _): (line.oldNumber, line.newNumber)
        case .splitLine(let split): (split.left?.oldNumber, split.right?.newNumber)
        default: nil
        }
    }
}

/// What stands in for a file's lines.
nonisolated enum ReviewFilePlaceholder: Equatable, Sendable {
    /// Not loaded yet. Reserves about the room the lines will take.
    case pending(estimatedRows: Int)
    /// Over the line cap; nil when the file was too large to count.
    case tooLarge(changedLines: Int?)
    case binary
    case empty
    case failed(String)
}

/// A file's hunks once loaded and highlighted, off the main actor.
nonisolated struct ReviewTextBody: Sendable {
    let hunks: [DiffHunk]
    /// Per hunk, per line.
    let spans: [[[CodeSyntax.Span]]]
    /// The widest line in characters, a tab at its widest stop; zero for
    /// prose.
    let columns: Int
    let wraps: Bool
    /// The new side's lines, which expanding context reads from. Nil until
    /// read; a file with context to show reads it then.
    var newLines: [String]?
    /// False for a file with no new side, such as a deleted one, which
    /// shows no expanders.
    var hasNewSide = true

    func withNewLines(_ lines: [String]?) -> ReviewTextBody {
        var body = self
        if let lines { body.newLines = lines }
        return body
    }
}

/// A file's content once loaded, built off the main actor.
nonisolated enum ReviewFileBody: Sendable {
    case text(ReviewTextBody)
    case images(DiffImagePair)
    case placeholder(ReviewFilePlaceholder)
}

/// One file's rows in the document, header first.
nonisolated struct ReviewDocumentSegment: Equatable, Sendable {
    let path: String
    let rows: [ReviewDocumentRow]
    /// Zero unless the file shows code that scrolls sideways.
    let columns: Int
    /// The line rows a draft or thread covers, as offsets into `rows`.
    var draftedRows = IndexSet()
    /// The line rows a thread ends at, with its side, as offsets into `rows`.
    var threadMarks: [Int: Set<DiffSide>] = [:]
    /// Rows a draft may not cover, as offsets into `rows`: expanded context
    /// lines, and every hunk header and expander, since GitHub refuses a
    /// comment that spans two hunks. Empty unless comments stay in the diff.
    var uncommentableRows = IndexSet()
}

/// A drag in the gutter, from the line it started on to the row under the
/// pointer.
nonisolated enum ReviewLineSelection {
    /// The rows from `anchor` toward `current`, stopping at the last line of
    /// the anchor's file in that direction. Nil unless `anchor` has a line on
    /// `side`. Hunk headers and drafts inside the range stay in it.
    /// The range also stops before any row `isBlocked` refuses.
    static func rows(
        from anchor: Int,
        to current: Int,
        in rows: [ReviewDocumentRow],
        side: DiffSide? = nil,
        isBlocked: (Int) -> Bool = { _ in false }
    ) -> ClosedRange<Int>? {
        guard rows.indices.contains(anchor), rows[anchor].line(on: side) != nil, !isBlocked(anchor) else { return nil }
        let path = rows[anchor].path
        let target = min(max(current, 0), rows.count - 1)
        let step = target < anchor ? -1 : 1
        var end = anchor
        var index = anchor
        while index != target {
            index += step
            guard rows[index].path == path, !isBlocked(index) else { break }
            if rows[index].isLine { end = index }
        }
        return min(anchor, end) ... max(anchor, end)
    }

    static func lines(in range: ClosedRange<Int>, of rows: [ReviewDocumentRow], side: DiffSide? = nil) -> [DiffLine] {
        rows[range].compactMap { $0.line(on: side) }
    }
}

/// Where a draft or thread sits: after the row its last line is on, tinting
/// every line row from its first.
nonisolated struct ReviewAnchor: Sendable {
    enum Row: Sendable {
        case comment(UUID)
        case thread(String)
    }

    let row: Row
    let side: DiffSide
    let lines: ClosedRange<Int>

    init(_ comment: ReviewComment) {
        row = .comment(comment.id)
        side = comment.side
        lines = comment.lines
    }

    init(_ thread: ReviewInlineThread) {
        row = .thread(thread.id)
        side = thread.side
        lines = min(thread.startLine ?? thread.line, thread.line) ... thread.line
    }

    /// Whether `line` is numbered `number` on the anchor's side. Old numbers
    /// are unique among a diff's lines, so a context line matches either.
    func matches(_ line: DiffLine?, _ number: Int) -> Bool {
        guard let line else { return false }
        switch side {
        case .new: return line.newNumber == number
        case .old: return line.oldNumber == number
        }
    }

    func matches(_ row: ReviewDocumentRow, _ number: Int) -> Bool {
        switch row.kind {
        case .line(let line, _, _): matches(line, number)
        case .splitLine(let split): matches(split.line(on: side), number)
        default: false
        }
    }
}

nonisolated enum ReviewDocument {
    /// Past this a line renders plain: it is a minified dump, not code to
    /// read, and the tokenize would dominate the load.
    static let maxHighlightedLength = 2_000

    static func wraps(_ path: String) -> Bool {
        ["md", "markdown"].contains((path as NSString).pathExtension.lowercased())
    }

    static func spans(for text: String, language: String) -> [CodeSyntax.Span] {
        text.utf16.count <= maxHighlightedLength ? CodeSyntax.spans(for: text, language: language) : []
    }

    /// Each line highlighted. Runs off the main actor, once per load.
    static func body(for content: DiffFileContent, path: String, newLines: [String]? = nil, hasNewSide: Bool? = nil) -> ReviewFileBody {
        switch content {
        case .binary: return .placeholder(.binary)
        case .images(let pair): return .images(pair)
        case .empty: return .placeholder(.empty)
        case .tooLarge(let changedLines): return .placeholder(.tooLarge(changedLines: changedLines))
        case .text(let hunks):
            let wraps = wraps(path)
            let language = (path as NSString).pathExtension
            var columns = 0
            let spans = hunks.map { hunk in
                hunk.lines.map { line in
                    if !wraps { columns = max(columns, Self.columns(of: line.text)) }
                    return Self.spans(for: line.text, language: language)
                }
            }
            return .text(ReviewTextBody(
                hunks: hunks, spans: spans, columns: columns, wraps: wraps, newLines: newLines, hasNewSide: hasNewSide ?? (newLines != nil)
            ))
        }
    }

    static func columns(of text: String) -> Int {
        let tabs = text.utf8.reduce(0) { $1 == 0x09 ? $0 + 1 : $0 }
        return text.count + tabs * (tabWidth - 1)
    }

    static let tabWidth = 8

    /// About how many rows a changed image takes, whose size is unknown
    /// until it loads.
    static let estimatedImageRows = 16

    /// About how many rows a file's diff takes, from its line counts alone:
    /// each changed line, plus a header and some context per hunk. An added
    /// or deleted file is one hunk with no context.
    static func estimatedRows(for file: DiffFileSummary) -> Int {
        let changed = file.changedLines
        guard changed > 0 else { return file.isNamedAsRasterImage ? estimatedImageRows : 1 }
        if file.kind == .added || file.kind == .deleted { return changed + 1 }
        let hunks = max(1, min(changed / 12, 50))
        return changed + hunks * 7
    }

    /// The reader's expansions, widened so each anchor's first and last line
    /// show with a little context.
    static func expansions(
        _ expansions: [Int: DiffContextExpander.Expansion],
        revealing anchors: [ReviewAnchor],
        in gaps: [DiffContextExpander.Gap?]
    ) -> [Int: DiffContextExpander.Expansion] {
        var result = expansions
        for anchor in anchors {
            for number in [anchor.lines.lowerBound, anchor.lines.upperBound] {
                for case let gap? in gaps {
                    let new: Int
                    switch anchor.side {
                    case .new:
                        guard gap.new.contains(number) else { continue }
                        new = number
                    case .old:
                        guard gap.old.contains(number) else { continue }
                        new = gap.newNumber(forOld: number)
                    }
                    let current = result[gap.index] ?? DiffContextExpander.Expansion()
                    result[gap.index] = DiffContextExpander.revealing(newLine: new, in: gap, expansion: current)
                }
            }
        }
        return result
    }

    /// A file's rows: its header, then its lines or what stands in for them,
    /// with each draft and thread after the line it ends at.
    ///
    /// Context the reader expanded, or that an anchor needs, merges into the
    /// hunks, and an expander row stands for each run still hidden. Until
    /// the new side is read, only the runs between hunks have a known size,
    /// and the one below the last hunk shows without a count unless the
    /// diff shows the file ends there. A file with no new side shows plain
    /// hunk headers instead.
    static func segment(
        file: DiffFileSummary,
        state: ReviewContentState?,
        collapsed: Bool,
        comments: [ReviewComment],
        threads: [ReviewInlineThread] = [],
        layout: ReviewDiffLayout = .unified,
        expansions: [Int: DiffContextExpander.Expansion] = [:],
        contextSpans: [Int: [CodeSyntax.Span]] = [:],
        commentsStayInDiff: Bool = false
    ) -> ReviewDocumentSegment {
        let fileComments = comments.filter { $0.path == file.path }
        let fileThreads = threads.filter { $0.path == file.path }
        let anchors = fileComments.map(ReviewAnchor.init) + fileThreads.map(ReviewAnchor.init)
        let saved = fileComments.count { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let header = ReviewDocumentRow(path: file.path, kind: .fileHeader(file, collapsed: collapsed, comments: saved + fileThreads.count))
        guard !collapsed else { return ReviewDocumentSegment(path: file.path, rows: [header], columns: 0) }
        var builder = SegmentBuilder(path: file.path, anchors: anchors)
        builder.rows.append(header)
        switch state {
        case nil, .loading:
            builder.rows.append(ReviewDocumentRow(path: file.path, kind: .placeholder(.pending(estimatedRows: estimatedRows(for: file)))))
        case .failed(let message):
            builder.rows.append(ReviewDocumentRow(path: file.path, kind: .placeholder(.failed(message))))
        case .loaded(.placeholder(let placeholder), _):
            builder.rows.append(ReviewDocumentRow(path: file.path, kind: .placeholder(placeholder)))
        case .loaded(.images(let pair), _):
            builder.rows.append(ReviewDocumentRow(path: file.path, kind: .images(pair)))
        case .loaded(.text(let body), _):
            if commentsStayInDiff { builder.diffLines = Set(body.hunks.flatMap(\.lines).map(SegmentBuilder.LineKey.init)) }
            builder.build(body, layout: layout, expansions: expansions, contextSpans: contextSpans)
        }
        return ReviewDocumentSegment(
            path: file.path,
            rows: builder.rows,
            columns: layout == .split ? 0 : builder.columns,
            draftedRows: builder.drafted,
            threadMarks: builder.marks,
            uncommentableRows: builder.uncommentable
        )
    }

    private struct SegmentBuilder {
        let path: String
        let anchors: [ReviewAnchor]
        var rows: [ReviewDocumentRow] = []
        var columns = 0
        var drafted = IndexSet()
        var marks: [Int: Set<DiffSide>] = [:]
        var uncommentable = IndexSet()
        /// The diff's own lines, before any expansion. Nil lets every line
        /// take a comment.
        var diffLines: Set<LineKey>?
        private var open = Set<Int>()

        struct LineKey: Hashable {
            let old: Int?
            let new: Int?

            init(_ line: DiffLine) {
                old = line.oldNumber
                new = line.newNumber
            }
        }

        init(path: String, anchors: [ReviewAnchor]) {
            self.path = path
            self.anchors = anchors
        }

        mutating func build(
            _ body: ReviewTextBody,
            layout: ReviewDiffLayout,
            expansions: [Int: DiffContextExpander.Expansion],
            contextSpans: [Int: [CodeSyntax.Span]]
        ) {
            columns = body.columns
            var hunks = body.hunks
            var gaps: [DiffContextExpander.Gap?] = []
            var lineSpans = body.spans
            var trailingCountUnknown = false
            if body.newLines == nil, body.hasNewSide {
                gaps = DiffContextExpander.gaps(of: body.hunks, newLineCount: nil)
                if !DiffContextExpander.endsAtLastLine(body.hunks), let last = body.hunks.last {
                    let old = DiffContextExpander.bounds(start: last.oldStart, count: last.oldCount).upperBound
                    let new = DiffContextExpander.bounds(start: last.newStart, count: last.newCount).upperBound
                    gaps[gaps.count - 1] = DiffContextExpander.Gap(index: body.hunks.count, old: old ..< old, new: new ..< new)
                    trailingCountUnknown = true
                }
            } else if let newLines = body.newLines {
                gaps = DiffContextExpander.gaps(of: body.hunks, newLineCount: newLines.count)
                let effective = ReviewDocument.expansions(expansions, revealing: anchors, in: gaps)
                if !effective.isEmpty {
                    let original = gaps.compactMap { $0 }
                    let expanded = DiffContextExpander.expand(body.hunks, newLines: newLines, expansions: effective)
                    (hunks, gaps) = (expanded.hunks, expanded.gaps)
                    lineSpans = Self.spans(
                        of: hunks, from: body, contextSpans: contextSpans, language: (path as NSString).pathExtension,
                        highlightedByModel: { ReviewDocument.isShown($0, by: expansions, in: original) }
                    )
                    if !body.wraps {
                        for hunk in hunks {
                            for line in hunk.lines where line.kind == .context {
                                columns = max(columns, ReviewDocument.columns(of: line.text))
                            }
                        }
                    }
                }
            }
            rows.reserveCapacity(rows.count + hunks.reduce(0) { $0 + $1.lines.count + 1 } + anchors.count + 1)
            for (index, hunk) in hunks.enumerated() {
                if index < gaps.count, let gap = gaps[index] {
                    rows.append(ReviewDocumentRow(path: path, kind: .expander(ReviewGapRow(gap: gap, header: hunk.header))))
                } else {
                    rows.append(ReviewDocumentRow(path: path, kind: .hunk(hunk.header)))
                }
                if diffLines != nil { uncommentable.insert(rows.count - 1) }
                switch layout {
                case .unified:
                    for (offset, line) in hunk.lines.enumerated() {
                        append(ReviewDocumentRow(path: path, kind: .line(line, spans: lineSpans[index][offset], wraps: body.wraps)))
                    }
                case .split:
                    for pair in DiffSplitPairing.pairs(hunk.lines) {
                        var split = ReviewSplitLine()
                        if let left = pair.left {
                            split.left = hunk.lines[left]
                            split.leftSpans = lineSpans[index][left]
                        }
                        if let right = pair.right {
                            split.right = hunk.lines[right]
                            split.rightSpans = lineSpans[index][right]
                        }
                        if let old = split.left, let new = split.right, old.kind == .removed,
                           let ranges = DiffSplitPairing.changedRanges(old.text, new.text) {
                            split.leftEmphasis = ranges.old
                            split.rightEmphasis = ranges.new
                        }
                        append(ReviewDocumentRow(path: path, kind: .splitLine(split)))
                    }
                }
            }
            if gaps.count > hunks.count, let last = gaps.last, let gap = last {
                rows.append(ReviewDocumentRow(path: path, kind: .expander(ReviewGapRow(
                    gap: gap, header: nil, isCountKnown: !trailingCountUnknown
                ))))
            }
        }

        /// Appends a line row, then the rows of any anchor that ends on it.
        private mutating func append(_ row: ReviewDocumentRow) {
            rows.append(row)
            let index = rows.count - 1
            if let diffLines, let line = row.line(on: nil), !diffLines.contains(LineKey(line)) {
                uncommentable.insert(index)
            }
            guard !anchors.isEmpty else { return }
            for (offset, anchor) in anchors.enumerated() where anchor.matches(row, anchor.lines.lowerBound) {
                open.insert(offset)
            }
            if !open.isEmpty { drafted.insert(index) }
            for (offset, anchor) in anchors.enumerated() where anchor.matches(row, anchor.lines.upperBound) {
                open.remove(offset)
                switch anchor.row {
                case .comment(let id):
                    rows.append(ReviewDocumentRow(path: path, kind: .comment(id)))
                case .thread(let id):
                    marks[index, default: []].insert(anchor.side)
                    rows.append(ReviewDocumentRow(path: path, kind: .thread(id)))
                }
            }
        }

        /// Spans for expanded hunks. A diff line keeps the ones its load
        /// computed, and a context line takes the model's. A line the model's
        /// own expansion shows stays plain until those land, so only the few
        /// lines a thread reveals are highlighted here, on the main actor.
        /// The diff's lines appear in the expanded hunks in their order, so
        /// one pass pairs them up.
        private static func spans(
            of hunks: [DiffHunk],
            from body: ReviewTextBody,
            contextSpans: [Int: [CodeSyntax.Span]],
            language: String,
            highlightedByModel: (Int) -> Bool
        ) -> [[[CodeSyntax.Span]]] {
            var hunk = 0
            var line = 0
            func current() -> (DiffLine, [CodeSyntax.Span])? {
                while hunk < body.hunks.count, line >= body.hunks[hunk].lines.count {
                    hunk += 1
                    line = 0
                }
                guard hunk < body.hunks.count else { return nil }
                return (body.hunks[hunk].lines[line], body.spans[hunk][line])
            }
            return hunks.map { expanded in
                expanded.lines.map { diffLine in
                    if let (original, spans) = current(), original == diffLine {
                        line += 1
                        return spans
                    }
                    guard let number = diffLine.newNumber else { return [] }
                    if let spans = contextSpans[number] { return spans }
                    return highlightedByModel(number) ? [] : ReviewDocument.spans(for: diffLine.text, language: language)
                }
            }
        }
    }

    /// Whether `expansions` shows new line `number` of one of `gaps`.
    static func isShown(_ number: Int, by expansions: [Int: DiffContextExpander.Expansion], in gaps: [DiffContextExpander.Gap]) -> Bool {
        gaps.contains { gap in
            guard gap.new.contains(number), let expansion = expansions[gap.index] else { return false }
            return number < gap.new.lowerBound + expansion.fromTop || number >= gap.new.upperBound - expansion.fromBottom
        }
    }
}
