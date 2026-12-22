import Foundation

/// The newest lines of a terminal's screen.
///
/// Ghostty publishes its row count only when it draws, so a terminal that has
/// not drawn lately has an old one or none. The read finds the end itself: a
/// row past it reads as the last row. That end is approximate, and a soft wrap
/// spreads one line over several rows, so the read runs past the end and
/// widens upward until it holds enough lines or starts at the top.
nonisolated struct TerminalScreenTail: Equatable {
    /// Past the end of any scrollback.
    static let rowLimit = 1 << 24
    /// Enough for most screens, then for a run of blank rows.
    private static let probeRows = [8, 1024]

    let text: String
    /// Whether the read started at the top of the scrollback.
    let isWholeScreen: Bool

    var lineCount: Int { Self.newlines(in: text) + 1 }

    static func read(
        lines: Int,
        maxBytes: Int,
        gridRows: Int,
        columns: Int,
        readRows: (ClosedRange<Int>) -> String?
    ) -> TerminalScreenTail? {
        let end = lastProbedRow(columns: columns, readRows: readRows)
        var span = max(1, lines + 2 * gridRows)
        while true {
            let start = max(0, end - span)
            guard let text = readRows(start...rowLimit) else { return nil }
            if start == 0 || newlines(in: text) >= lines || text.utf8.count >= maxBytes {
                return TerminalScreenTail(text: text, isWholeScreen: start == 0)
            }
            span *= 2
        }
    }

    /// The last row found to have another below it. This is too low when a
    /// probe lands on more blank rows than it reads, and the read then runs
    /// from there to the end, however far that is. It never loses output.
    private static func lastProbedRow(columns: Int, readRows: (ClosedRange<Int>) -> String?) -> Int {
        func hasRowBelow(_ row: Int) -> Bool {
            probeRows.contains { count in
                guard let text = readRows(row...(row + count - 1)) else { return false }
                return newlines(in: text) > 0 || text.count > columns
            }
        }
        var low = rowLimit / 2
        while low > 0, !hasRowBelow(low) { low /= 2 }
        var high = max(1, low * 2)
        while high - low > 1 {
            let middle = (low + high) / 2
            if hasRowBelow(middle) { low = middle } else { high = middle }
        }
        return low
    }

    private static func newlines(in text: String) -> Int {
        text.utf8.count { $0 == UInt8(ascii: "\n") }
    }
}
