import Foundation
import Synchronization

/// The last few results of a pure function of a text, so the composer's
/// styler, decorations, caret snapping and editing commands share one parse
/// of each version of the draft instead of each parsing it again.
///
/// Texts match UTF-16 unit for unit, not by `==`: canonically equivalent
/// strings compare equal but have different UTF-16 offsets, and every parse
/// here is a list of UTF-16 ranges.
nonisolated final class TextMemo<Value: Sendable>: Sendable {
    private let capacity: Int
    private let entries = Mutex<[(text: String, value: Value)]>([])

    init(capacity: Int = 4) {
        self.capacity = capacity
    }

    func value(for text: String, compute: (String) -> Value) -> Value {
        let (hit, _) = lookUp(text, findingClosest: false)
        if let hit { return hit }
        let value = compute(text)
        insert(value, for: text)
        return value
    }

    /// An entry for a text that shares `prefix` units at its start and
    /// `suffix` at its end with the one asked for.
    struct Base {
        let text: String
        let value: Value
        let prefix: Int
        let suffix: Int
    }

    /// `compute` also gets the entry whose text shares the most with
    /// `text`, to update rather than start over. Not simply the latest: two
    /// texts edited side by side take turns at the front.
    func value(for text: String, compute: (String, Base?) -> Value) -> Value {
        let (hit, base) = lookUp(text, findingClosest: true)
        if let hit { return hit }
        let value = compute(text, base)
        insert(value, for: text)
        return value
    }

    private func lookUp(_ text: String, findingClosest: Bool) -> (hit: Value?, base: Base?) {
        let ns = text as NSString
        return entries.withLock { entries -> (Value?, Base?) in
            guard let index = entries.firstIndex(where: { TextDiff.isIdentical($0.text as NSString, ns) }) else {
                guard findingClosest else { return (nil, nil) }
                let closest = TextDiff.closest(to: ns, among: entries.map { $0.text as NSString })
                return (nil, closest.map { Base(text: entries[$0.index].text, value: entries[$0.index].value, prefix: $0.prefix, suffix: $0.suffix) })
            }
            let entry = entries.remove(at: index)
            entries.insert(entry, at: 0)
            return (entry.value, nil)
        }
    }

    private func insert(_ value: Value, for text: String) {
        entries.withLock { entries in
            entries.insert((text, value), at: 0)
            if entries.count > capacity { entries.removeLast() }
        }
    }
}

/// Compares texts UTF-16 unit for unit, a block of memory at a time.
nonisolated enum TextDiff {
    /// The lengths of the longest shared start and end of two texts. They
    /// never overlap in the shorter text.
    static func unchangedEnds(_ old: NSString, _ new: NSString) -> (prefix: Int, suffix: Int) {
        withUnits(old) { old in withUnits(new) { new in ends(old, new) } }
    }

    /// The candidate sharing the longest start and end with `text`, nil
    /// when none shares any.
    static func closest(to text: NSString, among candidates: [NSString]) -> (index: Int, prefix: Int, suffix: Int)? {
        guard !candidates.isEmpty else { return nil }
        return withUnits(text) { new in
            var best: (index: Int, prefix: Int, suffix: Int)?
            for (index, candidate) in candidates.enumerated() {
                let shared = withUnits(candidate) { old in ends(old, new) }
                if shared.prefix + shared.suffix > (best.map { $0.prefix + $0.suffix } ?? 0) {
                    best = (index, shared.prefix, shared.suffix)
                }
            }
            return best
        }
    }

    static func isIdentical(_ lhs: NSString, _ rhs: NSString) -> Bool {
        if lhs === rhs { return true }
        guard lhs.length == rhs.length else { return false }
        return unchangedEnds(lhs, rhs).prefix == lhs.length
    }

    private static func ends(_ old: UnsafeBufferPointer<unichar>, _ new: UnsafeBufferPointer<unichar>) -> (prefix: Int, suffix: Int) {
        let shorter = min(old.count, new.count)
        let prefix = sharedPrefix(old, new, limit: shorter)
        return (prefix, sharedSuffix(old, new, limit: shorter - prefix))
    }

    private static let block = 256

    private static func sharedPrefix(_ a: UnsafeBufferPointer<unichar>, _ b: UnsafeBufferPointer<unichar>, limit: Int) -> Int {
        guard limit > 0, let a = a.baseAddress, let b = b.baseAddress else { return 0 }
        var count = 0
        while count + block <= limit, memcmp(a + count, b + count, block * 2) == 0 { count += block }
        while count < limit, a[count] == b[count] { count += 1 }
        return count
    }

    private static func sharedSuffix(_ a: UnsafeBufferPointer<unichar>, _ b: UnsafeBufferPointer<unichar>, limit: Int) -> Int {
        guard limit > 0, let aEnd = a.baseAddress.map({ $0 + a.count }), let bEnd = b.baseAddress.map({ $0 + b.count }) else { return 0 }
        var count = 0
        while count + block <= limit, memcmp(aEnd - count - block, bEnd - count - block, block * 2) == 0 { count += block }
        while count < limit, aEnd[-count - 1] == bEnd[-count - 1] { count += 1 }
        return count
    }

    private static func withUnits<Result>(_ text: NSString, _ body: (UnsafeBufferPointer<unichar>) -> Result) -> Result {
        let length = text.length
        if let pointer = CFStringGetCharactersPtr(text) {
            return body(UnsafeBufferPointer(start: pointer, count: length))
        }
        let buffer = UnsafeMutableBufferPointer<unichar>.allocate(capacity: max(length, 1))
        defer { buffer.deallocate() }
        text.getCharacters(buffer.baseAddress!, range: NSRange(location: 0, length: length))
        return body(UnsafeBufferPointer(start: buffer.baseAddress, count: length))
    }
}
