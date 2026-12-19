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

    /// Splits on scalars, because `\r\n` is one Character and never
    /// matches a split on either half.
    private static func resolvingCarriageReturns(_ text: String) -> String {
        guard text.unicodeScalars.contains("\r") else { return text }
        let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            // A trailing `\r` only parks the cursor; the redraw it awaits
            // hasn't been written yet.
            let segments = line.split(separator: "\r", omittingEmptySubsequences: true)
            return segments.last.map { String(String.UnicodeScalarView($0)) } ?? ""
        }
        return lines.joined(separator: "\n")
    }

    /// The folders a session's tasks may write to, best first: the newest
    /// one the transcript named for this session, then the default folder
    /// for the transcript's current project key. A folder named for another
    /// session never counts, since a forked transcript first names its
    /// parent's. Whether the CLI's folder follows a move to another project
    /// (`EnterWorktree`, `/cd`) is unmeasured, so both stay candidates and
    /// the reader opens whichever file exists.
    static func tasksDirectories(transcriptPath: String, named: [String: String]) -> [String] {
        let sessionID = URL(fileURLWithPath: transcriptPath).deletingPathExtension().lastPathComponent
        let candidates = [named[sessionID], defaultTasksDirectory(transcriptPath: transcriptPath)].compactMap { $0 }
        return candidates.count == 2 && candidates[0] == candidates[1] ? [candidates[0]] : candidates
    }

    /// The first of `paths` that exists. Touches the disk, so call it off
    /// the main actor.
    static func firstExisting(_ paths: [String]) -> String? {
        paths.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// The session id a `tasks` folder belongs to, nil for any other path.
    static func sessionID(ofTasksDirectory directory: String) -> String? {
        let url = URL(fileURLWithPath: directory)
        guard url.lastPathComponent == "tasks" else { return nil }
        let sessionID = url.deletingLastPathComponent().lastPathComponent
        return sessionID.isEmpty ? nil : sessionID
    }

    // MARK: Updates

    /// How to turn the text last shown into the next, in UTF-16 offsets for
    /// `NSTextStorage`: drop `dropFront` from the start, keep the next `keep`,
    /// and replace everything after with `insert`. An append keeps all of
    /// it; a tail window that moved on drops whole lines from the front; a
    /// redrawn last line replaces only that line.
    struct Edit: Equatable, Sendable {
        let dropFront: Int
        let keep: Int
        let insert: String
    }

    /// Nil when nothing changed. Walks both texts, so call it off the main actor.
    static func edit(from old: String, to new: String) -> Edit? {
        guard old != new else { return nil }
        let oldScalars = old.unicodeScalars
        var best = (start: oldScalars.startIndex, keep: commonPrefix(oldScalars[...], new.unicodeScalars[...]))
        // More than old's last line changed, so look for a window that moved.
        let lastLineStart = old.utf16.lastIndex(of: 0x0A)
            .map { old.utf16.distance(from: old.utf16.startIndex, to: $0) } ?? 0
        if best.keep.utf16 < lastLineStart, let moved = movedWindow(from: old, to: new), moved.keep.utf16 > best.keep.utf16 {
            best = moved
        }
        let dropFront = old.utf16.distance(from: old.utf16.startIndex, to: best.start)
        let insert = String(new.unicodeScalars[best.keep.end...])
        return Edit(dropFront: dropFront, keep: best.keep.utf16, insert: insert)
    }

    static func lineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let newlines = text.utf8.reduce(0) { $0 + ($1 == UInt8(ascii: "\n") ? 1 : 0) }
        return text.utf8.last == UInt8(ascii: "\n") ? newlines : newlines + 1
    }

    private static func commonPrefix(
        _ old: Substring.UnicodeScalarView,
        _ new: Substring.UnicodeScalarView
    ) -> (end: String.UnicodeScalarView.Index, utf16: Int) {
        var newIndex = new.startIndex
        var oldIndex = old.startIndex
        var utf16 = 0
        while oldIndex < old.endIndex, newIndex < new.endIndex, old[oldIndex] == new[newIndex] {
            utf16 += old[oldIndex].utf16.count
            oldIndex = old.index(after: oldIndex)
            newIndex = new.index(after: newIndex)
        }
        return (newIndex, utf16)
    }

    /// The longest end of `old` that `new` starts with, for a tail window
    /// that moved forward. One Knuth–Morris–Pratt pass, so output whose
    /// lines all look alike still finds the true overlap in linear time.
    private static func movedWindow(
        from old: String,
        to new: String
    ) -> (start: String.UnicodeScalarView.Index, keep: (end: String.UnicodeScalarView.Index, utf16: Int))? {
        let pattern = Array(new.unicodeScalars)
        guard !pattern.isEmpty else { return nil }
        var failure = [Int](repeating: 0, count: pattern.count)
        var matched = 0
        for i in 1..<pattern.count {
            while matched > 0, pattern[i] != pattern[matched] { matched = failure[matched - 1] }
            if pattern[i] == pattern[matched] { matched += 1 }
            failure[i] = matched
        }
        matched = 0
        for scalar in old.unicodeScalars {
            while matched > 0, matched == pattern.count || scalar != pattern[matched] {
                matched = failure[matched - 1]
            }
            if scalar == pattern[matched] { matched += 1 }
        }
        guard matched > 0 else { return nil }
        let oldScalars = old.unicodeScalars
        let start = oldScalars.index(oldScalars.endIndex, offsetBy: -matched)
        let utf16 = oldScalars[start...].reduce(0) { $0 + $1.utf16.count }
        let end = new.unicodeScalars.index(new.unicodeScalars.startIndex, offsetBy: matched)
        return (start, (end, utf16))
    }

    /// Where the CLI keeps a session's task output by default, whether or not
    /// it exists yet. `CLAUDE_CODE_TMPDIR` can move it.
    static func defaultTasksDirectory(transcriptPath: String) -> String? {
        let transcript = URL(fileURLWithPath: transcriptPath)
        let sessionID = transcript.deletingPathExtension().lastPathComponent
        let projectKey = transcript.deletingLastPathComponent().lastPathComponent
        guard !sessionID.isEmpty, !projectKey.isEmpty else { return nil }
        return "/private/tmp/claude-\(getuid())/\(projectKey)/\(sessionID)/tasks"
    }
}
