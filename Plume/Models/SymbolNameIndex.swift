import Foundation

/// The SF Symbol names Plume ships, searched and ranked for the icon name field.
nonisolated struct SymbolNameIndex: Sendable {
    /// Shortest first, so `star.fill` comes before `star.leadinghalf.filled`.
    let names: [String]
    private let entries: [Entry]

    private struct Entry {
        let name: String
        let isVariant: Bool
    }

    init(names: [String]) {
        let listed = Set(names)
        self.names = names.sorted { ($0.utf8.count, $0) < ($1.utf8.count, $1) }
        entries = self.names.map { Entry(name: $0, isVariant: Self.isVariant($0, listed: listed)) }
    }

    /// The suffixes a symbol's version for one script, language or writing direction takes.
    private static let variantSuffixes: Set<Substring> = [
        "ar", "bn", "el", "gu", "he", "hi", "ja", "km", "kn", "ko", "ml", "mni", "mr", "my",
        "or", "pa", "rtl", "ru", "sat", "si", "ta", "te", "th", "zh",
    ]

    private static func isVariant(_ name: String, listed: Set<String>) -> Bool {
        guard let dot = name.lastIndex(of: "."),
              variantSuffixes.contains(name[name.index(after: dot)...])
        else { return false }
        return listed.contains(String(name[..<dot]))
    }

    /// Names from every macOS version, so some may not draw on this one.
    static let bundled: SymbolNameIndex = {
        guard let url = Bundle.main.url(forResource: "symbol-names", withExtension: "txt"),
              let contents = try? String(contentsOf: url, encoding: .utf8)
        else { return SymbolNameIndex(names: []) }
        return SymbolNameIndex(names: contents.split(separator: "\n").map(String.init))
    }()

    private enum Rank: Int, CaseIterable {
        case exact, prefix, wordPrefix, substring, variant
    }

    /// Names containing every word of `query`, in any order, best first.
    func matches(_ query: String) -> [String] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map { Array($0.utf8) }
        guard !words.isEmpty else { return [] }
        let phrase = Array(words.joined(separator: [Self.dot]))

        var ranked = Array(repeating: [String](), count: Rank.allCases.count)
        for entry in entries {
            guard var rank = Self.rank(entry.name, words: words, phrase: phrase) else { continue }
            if entry.isVariant, rank != .exact { rank = .variant }
            ranked[rank.rawValue].append(entry.name)
        }
        return Array(ranked.joined())
    }

    private static let dot = UInt8(ascii: ".")

    private static func rank(_ name: String, words: [[UInt8]], phrase: [UInt8]) -> Rank? {
        var name = name
        // `String.contains` is about ten times slower over the whole list.
        return name.withUTF8 { name in
            var startsWords = true
            for word in words {
                switch match(word, in: name) {
                case nil: return nil
                case .substring: startsWords = false
                default: break
                }
            }
            if name.starts(with: phrase) {
                return name.count == phrase.count ? .exact : .prefix
            }
            return startsWords ? .wordPrefix : .substring
        }
    }

    private static func match(_ word: [UInt8], in name: UnsafeBufferPointer<UInt8>) -> Rank? {
        guard let base = name.baseAddress else { return nil }
        var found: Rank?
        var start = 0
        while let hit = memmem(base + start, name.count - start, word, word.count) {
            let offset = UnsafeRawPointer(hit) - UnsafeRawPointer(base)
            if offset == 0 || name[offset - 1] == dot { return .wordPrefix }
            found = .substring
            start = offset + 1
        }
        return found
    }
}
