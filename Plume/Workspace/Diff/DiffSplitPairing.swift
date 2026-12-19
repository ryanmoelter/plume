import Foundation

/// A hunk's lines as side-by-side rows: the base on the left, the change on
/// the right.
nonisolated enum DiffSplitPairing {
    /// Offsets into the hunk's lines; nil leaves that side empty.
    struct Pair: Hashable, Sendable {
        let left: Int?
        let right: Int?
    }

    /// A context line sits on both sides. A run of removals and the run of
    /// additions right after it pair up in order, and the longer run's tail
    /// faces an empty side.
    static func pairs(_ lines: [DiffLine]) -> [Pair] {
        var pairs: [Pair] = []
        pairs.reserveCapacity(lines.count)
        var index = 0
        while index < lines.count {
            switch lines[index].kind {
            case .context:
                pairs.append(Pair(left: index, right: index))
                index += 1
            case .removed, .added:
                var removed: [Int] = []
                while index < lines.count, lines[index].kind == .removed {
                    removed.append(index)
                    index += 1
                }
                var added: [Int] = []
                while index < lines.count, lines[index].kind == .added {
                    added.append(index)
                    index += 1
                }
                for offset in 0 ..< max(removed.count, added.count) {
                    pairs.append(Pair(
                        left: offset < removed.count ? removed[offset] : nil,
                        right: offset < added.count ? added[offset] : nil
                    ))
                }
            }
        }
        return pairs
    }

    static func rows(_ lines: [DiffLine]) -> [(left: DiffLine?, right: DiffLine?)] {
        pairs(lines).map { pair in (pair.left.map { lines[$0] }, pair.right.map { lines[$0] }) }
    }

    /// The part of each line that differs from the other, in UTF-16 offsets:
    /// what is left after their common prefix and suffix. Nil when the lines
    /// share nothing worth marking, which leaves the whole line tinted.
    static func changedRanges(_ old: String, _ new: String) -> (old: Range<Int>, new: Range<Int>)? {
        let a = Array(old.utf16)
        let b = Array(new.utf16)
        let shorter = min(a.count, b.count)
        var prefix = 0
        while prefix < shorter, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        func splitsPair(_ units: [UInt16], at index: Int) -> Bool {
            index > 0 && index < units.count && UTF16.isTrailSurrogate(units[index])
        }
        while prefix > 0, splitsPair(a, at: prefix) || splitsPair(b, at: prefix) { prefix -= 1 }
        while suffix > 0, splitsPair(a, at: a.count - suffix) || splitsPair(b, at: b.count - suffix) { suffix -= 1 }
        guard prefix + suffix > 0 else { return nil }
        let oldRange = prefix ..< a.count - suffix
        let newRange = prefix ..< b.count - suffix
        // Two lines that share only a little are a rewrite, not an edit.
        let shared = prefix + suffix
        guard shared * 4 >= max(a.count, b.count) else { return nil }
        return (oldRange, newRange)
    }
}
