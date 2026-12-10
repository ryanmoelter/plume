import Foundation
import Testing
@testable import Plume

/// Restored output keeps only text, tabs, newlines, SGR and web or file
/// links, and drops every other control whole, so replay changes nothing live.
struct TerminalHistorySanitizerTests {
    private func sanitize(_ input: String) -> String {
        TerminalHistorySanitizer.sanitize(input)
    }

    @Test func keepsTextTabsAndNewlines() {
        #expect(sanitize("a\tb\nc é 🙂\n") == "a\tb\nc é 🙂\n")
    }

    @Test func keepsSGRWithDigitsSemicolonsAndColons() {
        #expect(sanitize("\u{1B}[1;31mred\u{1B}[38:2:1:2:3mrgb\u{1B}[m") == "\u{1B}[1;31mred\u{1B}[38:2:1:2:3mrgb\u{1B}[m")
    }

    @Test func rewritesAn8BitSGRAs7Bit() {
        #expect(sanitize("\u{9B}31mx") == "\u{1B}[31mx")
    }

    @Test func dropsSGRWithAPrivateMarkerOrIntermediate() {
        #expect(sanitize("\u{1B}[?1mx\u{1B}[1 my") == "xy")
    }

    @Test(arguments: [
        "\u{1B}[2J", "\u{1B}[H", "\u{1B}[10;5H", "\u{1B}[?1049h", "\u{1B}[c", "\u{1B}[6n", "\u{1B}[>0q", "\u{1B}[2K",
    ])
    func dropsOtherControlSequences(_ sequence: String) {
        #expect(sanitize("a\(sequence)b") == "ab")
    }

    @Test(arguments: [
        "\u{1B}]0;title\u{07}", "\u{1B}]2;title\u{1B}\\", "\u{1B}]7;file:///tmp\u{07}", "\u{1B}]9;hi\u{07}",
        "\u{1B}]777;notify;a;b\u{07}", "\u{1B}]52;c;aGk=\u{07}", "\u{1B}]133;A\u{07}", "\u{1B}]4;1;rgb:ff/00/00\u{07}",
        "\u{1B}]10;#ffffff\u{07}", "\u{1B}]11;?\u{07}", "\u{1B}]104\u{07}", "\u{1B}]112\u{07}", "\u{9D}0;title\u{9C}",
    ])
    func dropsOtherOperatingSystemCommands(_ sequence: String) {
        #expect(sanitize("a\(sequence)b") == "ab")
    }

    @Test(arguments: ["\u{1B}P1$r\u{1B}\\", "\u{1B}_apc\u{1B}\\", "\u{1B}^pm\u{1B}\\", "\u{1B}Xsos\u{1B}\\", "\u{90}dcs\u{9C}", "\u{9F}apc\u{9C}"])
    func dropsStringSequences(_ sequence: String) {
        #expect(sanitize("a\(sequence)b") == "ab")
    }

    @Test(arguments: ["\u{1B}7", "\u{1B}8", "\u{1B}c", "\u{1B}=", "\u{1B}(B", "\u{1B}#8", "\u{1B}D"])
    func dropsOtherEscapes(_ sequence: String) {
        #expect(sanitize("a\(sequence)b") == "ab")
    }

    @Test func dropsCarriageReturnsAndOtherC0AndC1Controls() {
        #expect(sanitize("a\r\nb\u{07}c\u{08}d\u{00}e\u{7F}f\u{85}g\u{8D}h") == "a\nbcdefgh")
    }

    @Test(arguments: ["\u{1B}", "\u{1B}[31", "\u{1B}]8;;https://x", "\u{1B}]0;title", "\u{1B}Pdcs", "\u{9B}1", "\u{1B}]0;t\u{1B}"])
    func dropsASequenceCutOffAtTheEnd(_ tail: String) {
        #expect(sanitize("ok\(tail)") == "ok")
    }

    @Test func anEscapeInsideAStringSequenceEndsItAndIsParsedAgain() {
        #expect(sanitize("a\u{1B}]0;title\u{1B}[31mb") == "a\u{1B}[31mb")
    }

    @Test func keepsWebAndFileLinksAndTheirClose() {
        let link = "\u{1B}]8;id=1;https://example.com/a?b=c\u{1B}\\text\u{1B}]8;;\u{1B}\\"
        #expect(sanitize(link) == link)
        #expect(sanitize("\u{1B}]8;;http://x\u{07}t\u{1B}]8;;\u{07}") == "\u{1B}]8;;http://x\u{1B}\\t\u{1B}]8;;\u{1B}\\")
        #expect(sanitize("\u{1B}]8;;FILE:///tmp/a\u{1B}\\") == "\u{1B}]8;;FILE:///tmp/a\u{1B}\\")
    }

    @Test(arguments: ["javascript:alert(1)", "x-man-page://ls", "ssh://host", "no-scheme", "https://a b"])
    func dropsOtherLinks(_ uri: String) {
        #expect(sanitize("\u{1B}]8;;\(uri)\u{1B}\\t") == "t")
    }

    @Test func dropsAMalformedLink() {
        #expect(sanitize("\u{1B}]8;https://x\u{1B}\\t") == "t")
    }

    @Test func aPlantedDeviceAttributesQueryIsDropped() {
        #expect(sanitize("before\u{1B}[c\u{1B}[>c\u{1B}[0c\u{1B}[5n\u{1B}]11;?\u{07}after") == "beforeafter")
    }

    @Test func bracketStartsAndEndsOnDefaultStyleAndClosesALink() {
        #expect(TerminalHistorySanitizer.bracket("x") == "\u{1B}[0mx\u{1B}[0m")
        #expect(TerminalHistorySanitizer.bracket("\u{1B}]8;;https://x\u{1B}\\x") == "\u{1B}[0m\u{1B}]8;;https://x\u{1B}\\x\u{1B}[0m\u{1B}]8;;\u{1B}\\")
    }

    // MARK: - Tail

    @Test func theTailNeverSplitsASequence() {
        let text = "\u{1B}[31mab\u{1B}]8;;https://x\u{1B}\\cd"
        for budget in 0...text.utf8.count {
            let tail = TerminalHistorySanitizer.tail(text, maxBytes: budget)
            #expect(tail.utf8.count <= budget)
            #expect(TerminalHistorySanitizer.sanitize(tail) == tail)
            #expect(text.hasSuffix(tail))
        }
    }

    @Test func theTailNeverSplitsACharacter() {
        let text = "é🙂👍🏽x"
        for budget in 0...text.utf8.count {
            let tail = TerminalHistorySanitizer.tail(text, maxBytes: budget)
            #expect(tail.utf8.count <= budget)
            #expect(text.hasSuffix(tail))
            #expect(String(decoding: Array(tail.utf8), as: UTF8.self) == tail)
        }
        #expect(TerminalHistorySanitizer.tail(text, maxBytes: 9) == "👍🏽x")
    }

    // MARK: - Trimmer

    @Test func trimsTrailingSpacesAndBlankLines() {
        #expect(TerminalHistoryTrimmer.prepare("a  \nb\n   \n\n\n") == "\u{1B}[0ma\nb\u{1B}[0m\n")
    }

    @Test func nothingVisibleMeansNoCheckpoint() {
        #expect(TerminalHistoryTrimmer.prepare("") == nil)
        #expect(TerminalHistoryTrimmer.prepare("  \n\n\u{1B}[31m\n\u{1B}]0;t\u{07}") == nil)
    }

    @Test func keepsTheNewestLines() {
        let screen = (1...10).map(String.init).joined(separator: "\n")
        #expect(TerminalHistoryTrimmer.prepare(screen, maxLines: 3) == "\u{1B}[0m8\n9\n10\u{1B}[0m\n")
    }

    @Test func capsBytesAtALineBoundary() {
        let screen = "aaaa\nbbbb\ncccc"
        #expect(TerminalHistoryTrimmer.prepare(screen, maxBytes: 10) == "\u{1B}[0mbbbb\ncccc\u{1B}[0m\n")
    }

    @Test func anOversizeLastLineKeepsItsTail() {
        #expect(TerminalHistoryTrimmer.prepare("short\n0123456789", maxBytes: 4) == "\u{1B}[0m6789\u{1B}[0m\n")
    }

    @Test func blankRowsBelowThePromptDoNotCountAgainstTheLineCap() {
        let screen = "1\n2\n3" + String(repeating: "\n", count: 50)
        #expect(TerminalHistoryTrimmer.prepare(screen, maxLines: 3) == "\u{1B}[0m1\n2\n3\u{1B}[0m\n")
    }
}
