import Foundation
import Testing
@testable import Plume

/// Re-parsing and re-highlighting from the edited line gives exactly what a
/// parse of the whole text gives, across chains of random edits: fences
/// opening, closing and left unclosed, nested lists, quotes, every line
/// terminator, and edits at either end or across lines.
@MainActor
struct MarkdownIncrementalParseTests {
    private static let fragments = [
        "```", "```swift", "~~~", "````", "> ```", "  ```", "    ```", "- item", "  - nested", "    - deeper",
        "1. one", "2) two", "- [ ] task", "> quote", "> > deeper", "> - quoted item", "# Heading", "---",
        "**bold** _it_ `code`", "[link](url)", "~~gone~~", "plain", "x", "", " ", "\t", "\n", "\n\n",
        "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{85}", "`", "> ", "-", "  ",
    ]

    @Test(arguments: 0..<40)
    func incrementalParseMatchesFullParse(seed: Int) {
        var random = SeededGenerator(seed: UInt64(seed))
        var text = Self.randomText(using: &random)
        var parse = MarkdownLineStructure.parse(text as NSString)
        for step in 0..<60 {
            let edit = Self.randomEdit(of: text, using: &random)
            let ends = Self.unchangedEnds(of: edit, old: text, using: &random)
            text = edit.text
            parse = MarkdownLineStructure.parse(text as NSString, after: parse, prefix: ends.prefix, suffix: ends.suffix)
            let full = MarkdownLineStructure.parse(text as NSString)
            guard Self.expectSame(parse, full, "seed \(seed), step \(step): \(text.debugDescription)") else { return }
        }
    }

    @Test(arguments: 0..<8)
    func incrementalParseMatchesFullParseOnALongDocument(seed: Int) {
        var random = SeededGenerator(seed: UInt64(seed))
        var text = ComposerHostedTypingTests.benchmarkText(lineCount: 300, withChips: false)
        var parse = MarkdownLineStructure.parse(text as NSString)
        for step in 0..<40 {
            let edit = Self.randomEdit(of: text, using: &random)
            let ends = Self.unchangedEnds(of: edit, old: text, using: &random)
            text = edit.text
            parse = MarkdownLineStructure.parse(text as NSString, after: parse, prefix: ends.prefix, suffix: ends.suffix)
            guard Self.expectSame(parse, MarkdownLineStructure.parse(text as NSString), "seed \(seed), step \(step)") else { return }
        }
    }

    @Test(arguments: 0..<40)
    func unchangedLinesAreTheSameLines(seed: Int) {
        var random = SeededGenerator(seed: UInt64(seed))
        var text = Self.randomText(using: &random)
        for step in 0..<40 {
            let old = MarkdownLineStructure.parse(text as NSString)
            let edit = Self.randomEdit(of: text, using: &random)
            let ends = Self.unchangedEnds(of: edit, old: text, using: &random)
            text = edit.text
            let new = MarkdownLineStructure.parse(text as NSString)
            let kept = new.unchangedLines(since: old, prefix: ends.prefix, suffix: ends.suffix)
            let delta = new.length - old.length
            let context = "seed \(seed), step \(step): \(text.debugDescription)"
            #expect(kept.leading + kept.trailing <= min(new.lines.count, old.lines.count), "\(context)")
            for index in 0..<kept.leading {
                #expect(new.lines[index] == old.lines[index], "\(context)")
                #expect(new.isInsideFence(after: index) == old.isInsideFence(after: index), "\(context)")
            }
            for offset in stride(from: 1, through: kept.trailing, by: 1) {
                let index = new.lines.count - offset
                let oldIndex = old.lines.count - offset
                #expect(new.lines[index] == old.lines[oldIndex].offset(by: delta), "\(context)")
                #expect(new.isInsideFence(after: index) == old.isInsideFence(after: oldIndex), "\(context)")
            }
        }
    }

    @Test func anEditInTheMiddleKeepsTheLinesAtBothEnds() {
        let old = "# Heading\n- one\n- two\npara\nlast" as NSString
        let edited = "# Heading\n- one\n- two!\npara\nlast" as NSString
        let prefix = edited.range(of: "!").location
        let kept = MarkdownLineStructure.parse(edited).unchangedLines(
            since: MarkdownLineStructure.parse(old), prefix: prefix, suffix: old.length - prefix
        )
        #expect(kept.leading == 2)
        #expect(kept.trailing == 2)
    }

    @Test(arguments: 0..<40)
    func incrementalHighlightMatchesFullHighlight(seed: Int) {
        var random = SeededGenerator(seed: UInt64(seed))
        var text = Self.randomText(using: &random)
        var highlight = MarkdownHighlighter.highlight(of: text, after: nil)
        for step in 0..<40 {
            let previous = text
            text = Self.randomEdit(of: text, using: &random).text
            let ends = TextDiff.unchangedEnds(previous as NSString, text as NSString)
            highlight = MarkdownHighlighter.highlight(of: text, after: (highlight, ends.prefix, ends.suffix))
            let full = MarkdownHighlighter.highlight(of: text, after: nil)
            let context = "seed \(seed), step \(step): \(text.debugDescription)"
            #expect(highlight.spans(inLines: nil) == full.spans(inLines: nil), "\(context)")
            let lines = full.parse.lines
            let first = Int.random(in: 0..<lines.count, using: &random)
            let group = first...Int.random(in: first..<lines.count, using: &random)
            let start = lines[group.lowerBound].range.location
            let end = NSMaxRange(lines[group.upperBound].range)
            let expected = full.spans(inLines: nil).filter { span in
                span.style == .codeBlock
                    ? span.range.location <= end && NSMaxRange(span.range) >= start
                    : span.range.location >= start && span.range.location <= end
            }
            #expect(highlight.spans(inLines: group) == expected, "\(context), lines \(group)")
            if highlight.spans(inLines: nil) != full.spans(inLines: nil) { return }
        }
    }

    @Test func anEditAfterACarriageReturnCanJoinItToANewline() {
        let old = "a\rb"
        let new = "a\r\nb"
        let parse = MarkdownLineStructure.parse(new as NSString, after: MarkdownLineStructure.parse(old as NSString), prefix: 2, suffix: 1)
        #expect(parse.lines.map(\.range) == [NSRange(location: 0, length: 1), NSRange(location: 3, length: 1)])
    }

    @Test func closingAFenceReparsesEveryLineAfterIt() {
        let old = "```\ncode\nmore\n# not a heading"
        let new = old + "\n```"
        let parse = MarkdownLineStructure.parse(new as NSString, after: MarkdownLineStructure.parse(old as NSString), prefix: (old as NSString).length, suffix: 0)
        #expect(parse.lines.map(\.kind) == [.fence, .code, .code, .code, .fence])
        let opened = MarkdownLineStructure.parse("x\n" + new as NSString)
        let reopened = MarkdownLineStructure.parse("```\n" + new as NSString, after: opened, prefix: 0, suffix: (new as NSString).length)
        #expect(reopened.lines.map(\.kind) == [.fence, .fence, .plain, .plain, .heading(level: 1), .fence])
    }

    // MARK: - Helpers

    private static func randomText(using random: inout SeededGenerator) -> String {
        (0..<Int.random(in: 0...30, using: &random))
            .map { _ in fragments.randomElement(using: &random)! }
            .joined(separator: Bool.random(using: &random) ? "\n" : "")
    }

    private struct Edit {
        var text: String
        var location: Int
        var insertedLength: Int
    }

    private static func randomEdit(of text: String, using random: inout SeededGenerator) -> Edit {
        let ns = text as NSString
        let location: Int = switch Int.random(in: 0..<6, using: &random) {
        case 0: 0
        case 1: ns.length
        default: Int.random(in: 0...ns.length, using: &random)
        }
        let length = Int.random(in: 0...min(Bool.random(using: &random) ? 3 : 24, ns.length - location), using: &random)
        let replacement = Bool.random(using: &random)
            ? (0..<Int.random(in: 1...3, using: &random)).map { _ in fragments.randomElement(using: &random)! }.joined(separator: "\n")
            : ""
        let edited = ns.replacingCharacters(in: NSRange(location: location, length: length), with: replacement)
        return Edit(text: edited, location: location, insertedLength: (replacement as NSString).length)
    }

    /// The edit's own bounds, the exact shared ends, or less than either,
    /// since a caller may know only a conservative bound.
    private static func unchangedEnds(of edit: Edit, old: String, using random: inout SeededGenerator) -> (prefix: Int, suffix: Int) {
        let newLength = (edit.text as NSString).length
        var ends = Bool.random(using: &random)
            ? TextDiff.unchangedEnds(old as NSString, edit.text as NSString)
            : (prefix: edit.location, suffix: newLength - edit.location - edit.insertedLength)
        if Int.random(in: 0..<4, using: &random) == 0 {
            ends.prefix = Int.random(in: 0...ends.prefix, using: &random)
            ends.suffix = Int.random(in: 0...ends.suffix, using: &random)
        }
        return ends
    }

    private static func expectSame(_ parse: MarkdownLineStructure.Parse, _ full: MarkdownLineStructure.Parse, _ context: String) -> Bool {
        #expect(parse.length == full.length, "\(context)")
        #expect(parse.lines == full.lines, "\(context)")
        guard parse.lines == full.lines else { return false }
        let fences = parse.lines.indices.map(parse.isInsideFence(after:))
        #expect(fences == full.lines.indices.map(full.isInsideFence(after:)), "\(context)")
        return true
    }
}

/// SplitMix64, so a failing seed reproduces.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE5_E9B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
