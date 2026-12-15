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
        value(for: text) { text, _ in compute(text) }
    }

    /// `compute` also gets the most recent entry, to update rather than
    /// start over.
    func value(for text: String, compute: (String, _ latest: (text: String, value: Value)?) -> Value) -> Value {
        let (hit, latest) = entries.withLock { entries -> (Value?, (text: String, value: Value)?) in
            guard let index = entries.firstIndex(where: { TextDiff.isIdentical($0.text as NSString, text as NSString) }) else {
                return (nil, entries.first)
            }
            let entry = entries.remove(at: index)
            entries.insert(entry, at: 0)
            return (entry.value, nil)
        }
        if let hit { return hit }
        let value = compute(text, latest)
        entries.withLock { entries in
            entries.insert((text, value), at: 0)
            if entries.count > capacity { entries.removeLast() }
        }
        return value
    }
}

/// Compares texts UTF-16 unit for unit, a block of memory at a time.
nonisolated enum TextDiff {
    /// The lengths of the longest shared start and end of two texts. They
    /// never overlap in the shorter text.
    static func unchangedEnds(_ old: NSString, _ new: NSString) -> (prefix: Int, suffix: Int) {
        withUnits(old) { old in
            withUnits(new) { new in
                let shorter = min(old.count, new.count)
                let prefix = sharedPrefix(old, new, limit: shorter)
                return (prefix, sharedSuffix(old, new, limit: shorter - prefix))
            }
        }
    }

    static func isIdentical(_ lhs: NSString, _ rhs: NSString) -> Bool {
        if lhs === rhs { return true }
        guard lhs.length == rhs.length else { return false }
        return unchangedEnds(lhs, rhs).prefix == lhs.length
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
