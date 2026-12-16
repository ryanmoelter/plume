import Foundation

/// Ranks file and folder paths against a mention query: an exact name, then
/// a name prefix, then a prefix for each `/`-separated part in order, then a
/// word start inside the name, then a loose subsequence, so `frst` finds
/// `first.md` below every closer match.
nonisolated enum FileMentionMatcher {
    static let defaultLimit = 20
    static let folderPenalty = 0.5

    /// How far a loose subsequence may spread. A composer mention's top row
    /// is what Return accepts, so there each `/`-separated part of the query
    /// must fall within one path component; scattered across a large tree,
    /// `@alice` would match some file and Return would insert it instead of
    /// sending.
    enum LooseMatch: Sendable {
        case withinComponent
        case acrossPath
    }

    /// An entry with the lowercased forms matching reads, so a listing
    /// computes them once rather than on every keystroke.
    struct Prepared: Sendable {
        let entry: MentionCandidate.FileEntry
        let components: [String]

        init(_ entry: MentionCandidate.FileEntry) {
            self.entry = entry
            components = entry.path.lowercased().split(separator: "/").map(String.init)
        }
    }

    static func matches(
        _ query: String,
        in entries: [MentionCandidate.FileEntry],
        limit: Int = defaultLimit,
        looseMatch: LooseMatch = .withinComponent
    ) -> [RankedMention] {
        matches(query, in: entries.map(Prepared.init), limit: limit, looseMatch: looseMatch)
    }

    static func matches(
        _ query: String,
        in entries: [Prepared],
        limit: Int = defaultLimit,
        looseMatch: LooseMatch = .withinComponent
    ) -> [RankedMention] {
        guard limit > 0 else { return [] }
        let pattern = Pattern(query, looseMatch: looseMatch)
        // A bare `@` matches every entry, so keep only the best `limit` rather
        // than sorting a listing that can hold 200,000 paths.
        var best: [Scored] = []
        best.reserveCapacity(limit + 1)
        for (index, prepared) in entries.enumerated() {
            if index % 4096 == 4095, Task.isCancelled { return [] }
            guard let (quality, score) = pattern.match(prepared) else { continue }
            let entry = prepared.entry
            let scored = Scored(
                quality: quality,
                score: entry.isDirectory ? score - folderPenalty : score,
                entry: entry,
                length: entry.path.count
            )
            if best.count == limit, let last = best.last, !scored.ranksAhead(of: last) { continue }
            best.insert(scored, at: best.firstIndex { scored.ranksAhead(of: $0) } ?? best.count)
            if best.count > limit { best.removeLast() }
        }
        return best.map { RankedMention(candidate: .file($0.entry), quality: $0.quality) }
    }

    private struct Scored {
        let quality: MentionMatchQuality
        let score: Double
        let entry: MentionCandidate.FileEntry
        let length: Int

        func ranksAhead(of other: Scored) -> Bool {
            if quality != other.quality { return quality < other.quality }
            if score != other.score { return score > other.score }
            if length != other.length { return length < other.length }
            return entry.path < other.entry.path
        }
    }

    private struct Pattern {
        let whole: [Character]
        /// The part being typed: what follows the last `/`.
        let name: String
        /// The parts before it, which must start the path's folders in order.
        let folders: [String]
        /// `whole` without its slashes, for a cheap test before scoring.
        let unslashed: [Character]
        let looseMatch: LooseMatch
        /// The query's parts, each of which a component must hold.
        let parts: [[Character]]

        init(_ query: String, looseMatch: LooseMatch) {
            self.looseMatch = looseMatch
            var text = query.trimmingCharacters(in: .whitespaces).lowercased()
            if text.hasPrefix("./") { text.removeFirst(2) }
            whole = Array(text)
            unslashed = whole.filter { $0 != "/" }
            let parts = text.split(separator: "/").map(String.init)
            if text.hasSuffix("/") || parts.isEmpty {
                name = ""
                folders = parts
            } else {
                name = parts[parts.count - 1]
                folders = Array(parts.dropLast())
            }
            self.parts = parts.map(Array.init)
        }

        func match(_ prepared: Prepared) -> (MentionMatchQuality, Double)? {
            let components = prepared.components
            guard let entryName = components.last else { return nil }
            let depth = Double(components.count)
            let foldersMatch = Self.startsInOrder(folders, components.dropLast())

            if whole.isEmpty { return (.loose, -depth) }
            if foldersMatch, !name.isEmpty, entryName == name { return (.exact, -depth) }
            if foldersMatch, entryName.hasPrefix(name) {
                return (.prefix, -depth - Double(entryName.count - name.count) * 0.01)
            }
            // A trailing `/` asks for what is inside the folder typed, not
            // for anything that merely resembles it.
            if name.isEmpty { return nil }
            if Self.startsInOrder(folders + [name], components[...]) { return (.words, -depth) }
            if folders.isEmpty, Self.startsAWord(name, in: prepared.entry.name) { return (.words, -depth - 1) }
            switch looseMatch {
            case .acrossPath:
                guard Self.holdsInOrder(unslashed, components) else { return nil }
                let path = Array(prepared.entry.path)
                let nameStart = (path.lastIndex(of: "/") ?? -1) + 1
                return Self.subsequenceScore(whole, in: path, nameStart: nameStart).map { (.loose, $0) }
            case .withinComponent:
                return Self.componentSubsequenceScore(parts, prepared).map { (.loose, $0) }
            }
        }

        /// Each part a subsequence of one component, in order. Matches from
        /// the end so the last part lands in the name when it can.
        private static func componentSubsequenceScore(_ parts: [[Character]], _ prepared: Prepared) -> Double? {
            let components = prepared.components
            var matched: [(part: [Character], component: Int)] = []
            var next = components.count - 1
            for part in parts.reversed() {
                while next >= 0, !isSubsequence(part, of: components[next]) { next -= 1 }
                guard next >= 0 else { return nil }
                matched.append((part, next))
                next -= 1
            }
            let originals = prepared.entry.path.split(separator: "/").map(Array.init)
            guard originals.count == components.count else { return nil }
            var score = 0.0
            for (part, index) in matched {
                let original = originals[index]
                let nameStart = index == components.count - 1 ? 0 : original.count
                guard let partScore = subsequenceScore(part, in: original, nameStart: nameStart) else { return nil }
                score += partScore
            }
            return score
        }

        /// `composer` in `ChatComposer.swift`, or `list` in `chat-list.md`.
        private static func startsAWord(_ query: String, in name: String) -> Bool {
            let original = Array(name)
            let lowered = original.map { $0.lowercased().first ?? $0 }
            let query = Array(query)
            guard !query.isEmpty, query.count <= original.count else { return false }
            for index in 0...(original.count - query.count) where isWordStart(index, in: original) {
                if lowered[index..<(index + query.count)].elementsEqual(query) { return true }
            }
            return false
        }

        /// Each part starts a component, in order, skipping components as
        /// needed.
        private static func startsInOrder(_ parts: [String], _ components: ArraySlice<String>) -> Bool {
            var remaining = components[...]
            for part in parts {
                guard let index = remaining.firstIndex(where: { $0.hasPrefix(part) }) else { return false }
                remaining = remaining[(index + 1)...]
            }
            return true
        }

        /// Whether `characters` appear in order across `components`. Reads
        /// the prepared lowercased parts, so most entries are rejected
        /// without lowercasing the path again.
        private static func isSubsequence(_ characters: [Character], of component: String) -> Bool {
            var next = 0
            for character in component where character == characters[next] {
                next += 1
                if next == characters.count { return true }
            }
            return false
        }

        private static func holdsInOrder(_ characters: [Character], _ components: [String]) -> Bool {
            guard !characters.isEmpty else { return true }
            var next = 0
            for component in components {
                for character in component where character == characters[next] {
                    next += 1
                    if next == characters.count { return true }
                }
            }
            return false
        }

        /// fzf-style: the tightest window that holds the query as a
        /// subsequence, scored for runs, word starts and landing in the name.
        private static func subsequenceScore(_ query: [Character], in original: [Character], nameStart: Int) -> Double? {
            let path = original.map { $0.lowercased().first ?? $0 }
            var queryIndex = 0
            var end = -1
            for (index, character) in path.enumerated() where character == query[queryIndex] {
                queryIndex += 1
                if queryIndex == query.count {
                    end = index
                    break
                }
            }
            guard end >= 0 else { return nil }

            var start = end
            queryIndex = query.count - 1
            while start >= 0 {
                if path[start] == query[queryIndex] {
                    if queryIndex == 0 { break }
                    queryIndex -= 1
                }
                start -= 1
            }

            var score = 0.0
            var previousMatch = -2
            queryIndex = 0
            for index in start...end where queryIndex < query.count && path[index] == query[queryIndex] {
                score += 1
                if isWordStart(index, in: original) { score += 2 }
                if index == previousMatch + 1 { score += 2 }
                if index >= nameStart { score += 1 }
                previousMatch = index
                queryIndex += 1
            }
            score -= Double(end - start + 1 - query.count) * 0.1
            return score
        }

        private static func isWordStart(_ index: Int, in path: [Character]) -> Bool {
            guard index > 0 else { return true }
            let previous = path[index - 1]
            if "/_-. ".contains(previous) { return true }
            return path[index].isUppercase && previous.isLowercase
        }
    }
}
