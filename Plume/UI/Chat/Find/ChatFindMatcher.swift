import Foundation

/// One run of searchable text: a piece's fragment, starting `offset` UTF-16
/// units into the piece's `ChatSelectableText`.
nonisolated struct ChatFindSource: Equatable {
    var pieceID: String
    var text: String
    var offset = 0
}

/// A match, in the piece's `ChatSelectableText` offsets — the space
/// `PieceSelection.range` uses.
nonisolated struct ChatFindMatch: Hashable {
    var pieceID: String
    var range: Range<Int>
}

/// What `ChatSelectionStore` draws for find, per piece.
nonisolated struct ChatFindHighlights: Equatable {
    var byPiece: [String: [Range<Int>]] = [:]
    var current: ChatFindMatch?

    init(matches: [ChatFindMatch] = [], current: ChatFindMatch? = nil) {
        byPiece = Dictionary(grouping: matches, by: \.pieceID).mapValues { $0.map(\.range) }
        self.current = current
    }
}

/// Plain substring search, ignoring case and diacritics.
nonisolated enum ChatFindMatcher {
    /// In source order, then by offset. Matches never overlap, as in a
    /// browser: after a match the search resumes at its end. A match never
    /// spans two sources, so it never crosses a list item or table cell.
    static func matches(query: String, in sources: [ChatFindSource]) -> [ChatFindMatch] {
        guard !query.isEmpty else { return [] }
        var found: [ChatFindMatch] = []
        for source in sources {
            let text = source.text as NSString
            var start = 0
            while start < text.length {
                let range = text.range(
                    of: query,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: NSRange(location: start, length: text.length - start)
                )
                guard range.location != NSNotFound, range.length > 0 else { break }
                let lower = source.offset + range.location
                found.append(ChatFindMatch(pieceID: source.pieceID, range: lower..<(lower + range.length)))
                start = range.location + range.length
            }
        }
        return found
    }

    /// One source per fragment, so offsets land exactly where the
    /// selection's do even where a fragment's length differs from its text.
    static func sources(of pieceID: String, _ text: ChatSelectableText) -> [ChatFindSource] {
        text.fragments.compactMap { fragment in
            fragment.length > 0
                ? ChatFindSource(pieceID: pieceID, text: String(fragment.source.characters), offset: fragment.start)
                : nil
        }
    }
}

/// Which match is current, as matches come and go.
nonisolated enum ChatFindCursor {
    /// The first match at or after the piece at `pieceIndex`, wrapping to the
    /// first match. Nil `pieceIndex` means the top of the transcript.
    static func initialIndex(of matches: [ChatFindMatch], pieceIndex: [String: Int], from start: Int?) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let start else { return 0 }
        return matches.firstIndex { (pieceIndex[$0.pieceID] ?? 0) >= start } ?? 0
    }

    /// Where `current` landed in `matches`, or the next match after where it
    /// was, wrapping; nil only when there are no matches.
    static func carried(
        _ current: ChatFindMatch?,
        into matches: [ChatFindMatch],
        pieceIndex: [String: Int]
    ) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let current else { return 0 }
        if let same = matches.firstIndex(of: current) { return same }
        let piece = pieceIndex[current.pieceID] ?? 0
        return matches.firstIndex { match in
            let index = pieceIndex[match.pieceID] ?? 0
            return index > piece || (index == piece && match.range.lowerBound >= current.range.lowerBound)
        } ?? 0
    }

    static func step(_ index: Int?, by delta: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let index else { return delta >= 0 ? 0 : count - 1 }
        return ((index + delta) % count + count) % count
    }

    /// The corpus index of the first piece at or below the reader's top
    /// edge. The top piece may be one the corpus lacks, such as a turn's
    /// toggle row, so the search starts just after the nearest shown piece
    /// above it the corpus holds. Starting from the next shown piece below
    /// would skip a collapsed turn's hidden work, which the corpus holds.
    static func startPieceIndex(topID: String?, shownIDs: [String], pieceIndex: [String: Int]) -> Int? {
        guard let topID, let top = shownIDs.firstIndex(of: topID) else { return nil }
        if let index = pieceIndex[topID] { return index }
        for id in shownIDs[..<top].reversed() {
            if let index = pieceIndex[id] { return index + 1 }
        }
        return nil
    }
}
