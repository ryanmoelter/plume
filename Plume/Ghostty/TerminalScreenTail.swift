import Foundation

/// The newest lines of a terminal's screen.
///
/// The row count a caller has can be stale in either direction, and a soft
/// wrap spreads one line over several rows, so the read widens until it holds
/// enough lines or starts at the top.
nonisolated struct TerminalScreenTail: Equatable {
    let text: String
    /// Whether the read started at the top of the scrollback.
    let isWholeScreen: Bool

    var lineCount: Int { Self.newlines(in: text) + 1 }

    /// `readFrom` returns the text from a row to the end of the screen.
    static func read(
        lines: Int,
        maxBytes: Int,
        totalRows: Int,
        gridRows: Int,
        readFrom: (Int) -> String?
    ) -> TerminalScreenTail? {
        var span = max(1, lines + 2 * gridRows)
        while true {
            let start = max(0, totalRows - span)
            guard let text = readFrom(start) else { return nil }
            if start == 0 || newlines(in: text) >= lines || text.utf8.count >= maxBytes {
                return TerminalScreenTail(text: text, isWholeScreen: start == 0)
            }
            span *= 2
        }
    }

    private static func newlines(in text: String) -> Int {
        text.utf8.count { $0 == UInt8(ascii: "\n") }
    }
}
