import Foundation

/// Decodes the character references, and for markdown the backslash
/// escapes, in a link destination or an HTML attribute value.
///
/// One pass over the source, so what a reference or escape produces is never
/// decoded again: `&amp;lt;` reads `&lt;`, and `\&amp;` reads `&amp;`.
nonisolated enum MarkdownTextDecoder {
    /// HTML has no backslash escapes, so an attribute value passes false.
    static func decode(_ units: [UInt16], _ range: Range<Int>, backslashEscapes: Bool) -> String {
        var output: [UInt16] = []
        output.reserveCapacity(range.count)
        var index = range.lowerBound
        while index < range.upperBound {
            let unit = units[index]
            if backslashEscapes, unit == .backslash, index + 1 < range.upperBound,
               MarkdownTextScanner.isASCIIPunctuation(units[index + 1]) {
                output.append(units[index + 1])
                index += 2
            } else if unit == .ampersand, let (scalar, end) = reference(in: units, at: index, upTo: range.upperBound) {
                output.append(contentsOf: String(scalar).utf16)
                index = end
            } else {
                output.append(unit)
                index += 1
            }
        }
        return String(decoding: output, as: UTF16.self)
    }

    /// The reference whose `&` is at `start`, and the index past its `;`.
    /// Bounded by CommonMark's longest numeric reference and `maxNameLength`.
    private static func reference(in units: [UInt16], at start: Int, upTo limit: Int) -> (Unicode.Scalar, Int)? {
        var index = start + 1
        guard index < limit else { return nil }
        if units[index] == .hash {
            index += 1
            let isHex = index < limit && (units[index] == 0x78 || units[index] == 0x58)
            if isHex { index += 1 }
            let digitsStart = index
            var value: UInt32 = 0
            while index < limit, index - digitsStart < (isHex ? 6 : 7), let digit = digitValue(units[index], hex: isHex) {
                value = value * (isHex ? 16 : 10) + digit
                index += 1
            }
            guard index > digitsStart, index < limit, units[index] == .semicolon else { return nil }
            // CommonMark reads a zero, surrogate or out-of-range code point as U+FFFD.
            return (Unicode.Scalar(value).flatMap { $0.value == 0 ? nil : $0 } ?? "\u{FFFD}", index + 1)
        }
        let nameStart = index
        while index < limit, index - nameStart < maxNameLength,
              MarkdownTextScanner.isASCIILetter(units[index]) || (0x30...0x39).contains(units[index]) {
            index += 1
        }
        guard index > nameStart, index < limit, units[index] == .semicolon,
              let scalar = named[String(decoding: units[nameStart ..< index], as: UTF16.self)]
        else { return nil }
        return (scalar, index + 1)
    }

    private static func digitValue(_ unit: UInt16, hex: Bool) -> UInt32? {
        switch unit {
        case 0x30...0x39: UInt32(unit - 0x30)
        case 0x41...0x46 where hex: UInt32(unit - 0x41 + 10)
        case 0x61...0x66 where hex: UInt32(unit - 0x61 + 10)
        default: nil
        }
    }

    private static let maxNameLength = 32

    /// The named references people write by hand. An unknown name stays as
    /// written.
    private static let named: [String: Unicode.Scalar] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}",
        "copy": "\u{A9}", "reg": "\u{AE}", "trade": "\u{2122}", "deg": "\u{B0}", "plusmn": "\u{B1}",
        "times": "\u{D7}", "divide": "\u{F7}", "middot": "\u{B7}", "para": "\u{B6}", "sect": "\u{A7}",
        "cent": "\u{A2}", "pound": "\u{A3}", "euro": "\u{20AC}", "yen": "\u{A5}",
        "hellip": "\u{2026}", "mdash": "\u{2014}", "ndash": "\u{2013}", "bull": "\u{2022}",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "ldquo": "\u{201C}", "rdquo": "\u{201D}",
        "laquo": "\u{AB}", "raquo": "\u{BB}",
        "larr": "\u{2190}", "uarr": "\u{2191}", "rarr": "\u{2192}", "darr": "\u{2193}", "harr": "\u{2194}",
        "check": "\u{2713}", "cross": "\u{2717}",
    ]
}
