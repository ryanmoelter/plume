import Foundation

/// Reads the file Claude Code writes a background task's output to,
/// `tasks/<id>.output` in the session's temporary folder.
nonisolated enum BackgroundTaskOutput {
    enum Reading: Equatable, Sendable {
        case missing
        /// `truncated` when the file holds more than the tail read.
        case text(String, truncated: Bool)
    }

    /// A task can print for hours, so only this much of the end is shown.
    static let tailLimit = 256 * 1024

    static func read(path: String, limit: Int = tailLimit) -> Reading {
        guard let handle = FileHandle(forReadingAtPath: path) else { return .missing }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return .missing }
        let start = size > UInt64(limit) ? size - UInt64(limit) : 0
        guard (try? handle.seek(toOffset: start)) != nil else { return .missing }
        var data = (try? handle.readToEnd()) ?? Data()
        // A cut mid-line would also split a multibyte character.
        if start > 0, let newline = data.firstIndex(of: UInt8(ascii: "\n")) {
            data = Data(data[data.index(after: newline)...])
        }
        return .text(displayText(String(decoding: data, as: UTF8.self)), truncated: start > 0)
    }

    /// Output meant for a terminal, as plain text: escape sequences dropped,
    /// and a line a progress bar redrew with `\r` reduced to its last state.
    static func displayText(_ raw: String) -> String {
        resolvingCarriageReturns(strippingANSI(raw))
    }

    static func strippingANSI(_ text: String) -> String {
        guard text.unicodeScalars.contains("\u{1B}") else { return text }
        var result = String.UnicodeScalarView()
        var scalars = text.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            guard scalar == "\u{1B}" else {
                result.append(scalar)
                continue
            }
            switch scalars.next() {
            case "[":
                // CSI: parameter and intermediate bytes, then one final byte.
                while let next = scalars.next(), !(0x40...0x7E).contains(next.value) {}
            case "]", "P", "_", "^":
                // OSC and other strings end at BEL or ESC \.
                while let next = scalars.next() {
                    if next == "\u{07}" { break }
                    if next == "\u{1B}" {
                        _ = scalars.next()
                        break
                    }
                }
            case let next? where (0x20...0x2F).contains(next.value):
                // A charset or mode selection, like `ESC ( B`, takes one more byte.
                _ = scalars.next()
            default:
                continue
            }
        }
        return String(result)
    }

    private static func resolvingCarriageReturns(_ text: String) -> String {
        guard text.unicodeScalars.contains("\r") else { return text }
        // `\r\n` is one Character, so it never matches a split on `\n`.
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            guard let last = line.lastIndex(of: "\r") else { return String(line) }
            return String(line[line.index(after: last)...])
        }.joined(separator: "\n")
    }

    /// Where the CLI keeps a session's task output by default, for a session
    /// whose transcript has not named an output path yet. Nil unless the
    /// folder exists, since `CLAUDE_CODE_TMPDIR` can move it.
    static func defaultTasksDirectory(transcriptPath: String) -> String? {
        let transcript = URL(fileURLWithPath: transcriptPath)
        let sessionID = transcript.deletingPathExtension().lastPathComponent
        let projectKey = transcript.deletingLastPathComponent().lastPathComponent
        guard !sessionID.isEmpty, !projectKey.isEmpty else { return nil }
        let directory = "/private/tmp/claude-\(getuid())/\(projectKey)/\(sessionID)/tasks"
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        return directory
    }
}
