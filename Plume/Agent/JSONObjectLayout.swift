import Foundation

/// Where the members of a JSON document's top-level object sit in its bytes,
/// so one value can change without reformatting the rest.
///
/// Parses strictly, as Claude Code does: no comments, no trailing commas.
nonisolated struct JSONObjectLayout {
    struct Member {
        var key: String
        var keyStart: Int
        var value: Range<Int>
    }

    var openBrace = 0
    var closeBrace = 0
    var members: [Member] = []

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// Nil unless `data` is exactly one JSON object.
    init?(_ data: Data) {
        var parser = Parser(bytes: [UInt8](data))
        if parser.bytes.starts(with: [0xEF, 0xBB, 0xBF]) { parser.index = 3 }
        parser.skipWhitespace()
        openBrace = parser.index
        guard parser.object(depth: 0, onMember: { members.append($0) }) else { return nil }
        closeBrace = parser.index - 1
        parser.skipWhitespace()
        guard parser.index == parser.bytes.count else { return nil }
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        mutating func skipWhitespace() {
            while index < bytes.count, JSONObjectLayout.isWhitespace(bytes[index]) { index += 1 }
        }

        private mutating func take(_ character: Character) -> Bool {
            guard index < bytes.count, bytes[index] == character.asciiValue else { return false }
            index += 1
            return true
        }

        mutating func object(depth: Int, onMember: (Member) -> Void = { _ in }) -> Bool {
            guard take("{") else { return false }
            skipWhitespace()
            if take("}") { return true }
            repeat {
                skipWhitespace()
                let keyStart = index
                guard let key = string() else { return false }
                skipWhitespace()
                guard take(":") else { return false }
                skipWhitespace()
                let valueStart = index
                guard value(depth: depth + 1) else { return false }
                onMember(Member(key: key, keyStart: keyStart, value: valueStart..<index))
                skipWhitespace()
            } while take(",")
            return take("}")
        }

        private mutating func array(depth: Int) -> Bool {
            guard take("[") else { return false }
            skipWhitespace()
            if take("]") { return true }
            repeat {
                skipWhitespace()
                guard value(depth: depth + 1) else { return false }
                skipWhitespace()
            } while take(",")
            return take("]")
        }

        private mutating func value(depth: Int) -> Bool {
            guard depth < 256, index < bytes.count else { return false }
            switch bytes[index] {
            case UInt8(ascii: "{"): return object(depth: depth)
            case UInt8(ascii: "["): return array(depth: depth)
            case UInt8(ascii: "\""): return string() != nil
            default:
                let start = index
                while index < bytes.count, !JSONObjectLayout.isWhitespace(bytes[index]),
                      !",]}".utf8.contains(bytes[index]) {
                    index += 1
                }
                return (try? JSONSerialization.jsonObject(with: Data(bytes[start..<index]), options: .fragmentsAllowed)) != nil
            }
        }

        private mutating func string() -> String? {
            let start = index
            guard take("\"") else { return nil }
            while index < bytes.count {
                if bytes[index] == UInt8(ascii: "\\") {
                    index += 2
                } else if take("\"") {
                    let slice = Data(bytes[start..<index])
                    return (try? JSONSerialization.jsonObject(with: slice, options: .fragmentsAllowed)) as? String
                } else {
                    index += 1
                }
            }
            return nil
        }
    }
}
