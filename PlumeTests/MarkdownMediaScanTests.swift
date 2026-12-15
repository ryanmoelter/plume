import Foundation
import Testing
@testable import Plume

/// Media and details scanning over hostile text finishes and keeps its
/// structure. Each input is one a backtracking regex took seconds over; a
/// regression shows as the time limit, not as a tight wall-clock bound.
@Suite(.timeLimit(.minutes(1)))
struct MarkdownMediaScanTests {
    private static func image(_ source: String, alt: String = "", link: String? = nil) -> MarkdownMedia {
        var media = MarkdownMedia(source: source, alt: alt, kind: .image)
        media.link = link
        return media
    }

    private static func mediaCount(_ text: String) -> Int {
        (MarkdownHTML.segments(ofParagraph: text) ?? []).reduce(0) { count, segment in
            if case let .media(items, _) = segment { count + items.count } else { count }
        }
    }

    // MARK: - Hostile input

    @Test func backtickRunsOfEveryLength() {
        let runs = (1...240).map { String(repeating: "`", count: $0) }.joined(separator: " ")
        #expect(Self.mediaCount(runs + " ![a](https://e.com/a.png)") == 1)
        let unclosed = String(repeating: "`", count: 2000) + " ![a](https://e.com/a.png)"
        #expect(Self.mediaCount(unclosed) == 1)
        let closed = "``" + String(repeating: "x`", count: 10000) + "``"
        #expect(MarkdownHTML.segments(ofParagraph: closed + "<img src=x>") != nil)
    }

    @Test func bracketedImgTagsWithNoLink() {
        let text = String(repeating: "[<img src=x>](", count: 2000)
        #expect(text.utf16.count < MarkdownHTML.maxScannedLength)
        #expect(Self.mediaCount(text) == 2000)
    }

    @Test func manyImageOpenersWithNoClose() {
        #expect(MarkdownHTML.segments(ofParagraph: String(repeating: "![", count: 15000)) == nil)
        #expect(MarkdownHTML.segments(ofParagraph: String(repeating: "[![a](", count: 5000)) == nil)
        #expect(MarkdownHTML.segments(ofParagraph: String(repeating: "![a](x![a](", count: 2700)) == nil)
    }

    @Test func unclosedVideoTags() {
        #expect(MarkdownHTML.segments(ofParagraph: String(repeating: "<video ", count: 4500)) == nil)
        let openings = String(repeating: "<video>", count: 4500)
        #expect(MarkdownHTML.segments(ofParagraph: openings) == nil)
        #expect(Self.mediaCount(openings + #"<source src="https://e.com/v.mp4"></video>"#) == 1)
    }

    @Test func manyVideosShareOneSourceWithoutSrc() {
        let text = String(repeating: "<video>", count: 2000) + "<source " + String(repeating: "a ", count: 1500) + "></video>"
        #expect(MarkdownHTML.segments(ofParagraph: text) == nil)
    }

    @Test func aMisleadingEarlyImageThenAHostileSuffix() {
        let text = "![a](https://e.com/a.png) " + String(repeating: "[<img ", count: 5000)
        let segments = MarkdownHTML.segments(ofParagraph: text)
        #expect(segments?.first == .media([Self.image("https://e.com/a.png", alt: "a")], source: "![a](https://e.com/a.png)"))
        #expect(segments?.count == 2)
    }

    @Test func wrappersBetweenMediaStripLinearly() {
        let wrappers = String(repeating: "<br>", count: 3000)
        let text = "<img src=x>" + wrappers + "prose" + wrappers + "<img src=y>"
        let segments = MarkdownHTML.segments(ofParagraph: text)
        #expect(segments?.count == 3)
        #expect(segments?[1] == .text("prose"))
    }

    @Test func manyFillerOpenersBetweenMedia() {
        let text = "<img src=x>" + String(repeating: "<br <p ", count: 3000) + "<img src=y>"
        #expect(Self.mediaCount(text) == 2)
    }

    @Test func aParagraphPastTheCapIsText() {
        let image = "![a](https://e.com/a.png)"
        let below = image + String(repeating: " ", count: MarkdownHTML.maxScannedLength - image.utf16.count)
        #expect(Self.mediaCount(below) == 1)
        #expect(MarkdownHTML.segments(ofParagraph: below + " ") == nil)
        #expect(MarkdownBlock.parse(below + "x") == [.paragraph(below + "x")])
    }

    @Test func summaryOfManyOpeningBrackets() {
        let label = "<b>" + String(repeating: "<", count: 30000) + "</b>"
        #expect(MarkdownHTML.summaryLabel(label) == String(repeating: "<", count: 30000))
        let blocks = MarkdownBlock.parse("<details><summary>" + String(repeating: "<", count: 30000) + "</summary>\nbody\n</details>")
        guard case let .details(summary, inner, _) = blocks.first else {
            Issue.record("expected details, got \(blocks)")
            return
        }
        #expect(summary.utf16.count == 30000)
        #expect(inner == [.paragraph("body")])
    }

    @Test func aSummaryPastTheCapReadsDetails() {
        #expect(MarkdownHTML.summaryLabel(String(repeating: "a", count: MarkdownHTML.maxScannedLength + 1)).isEmpty)
    }

    @Test func hostileDetailsLines() {
        let line = String(repeating: "<details ", count: 3500)
        #expect(MarkdownHTML.detailsTags(in: line).isEmpty)
        #expect(MarkdownHTML.summaryClose(in: String(repeating: "</summary ", count: 3000)) == nil)
        #expect(MarkdownHTML.summaryOpening(String(repeating: " ", count: 30000) + "<summary " + String(repeating: "x", count: 9000)) == nil)

        let nested = (1...8).map { _ in "<details>" }.joined(separator: "\n") + "\n" + line
        let blocks = MarkdownBlock.parse(nested)
        #expect(blocks.count == 1)
    }

    @Test func detailsTagsAtAndPastTheCap() {
        let padding = String(repeating: "x", count: MarkdownHTML.maxScannedLength - 10)
        #expect(MarkdownHTML.detailsTags(in: padding + "</details>").count == 1)
        #expect(MarkdownHTML.detailsTags(in: padding + " </details>").isEmpty)
    }

    /// Linear time reads about 4 between n and 4n; quadratic reads about 16.
    /// The first pair straddles the tag cap and the second nears the
    /// paragraph cap. An even count keeps the backtick runs paired, so the
    /// trailing image sits outside code.
    @Test(arguments: [(36, 144), (76, 304)])
    func scanningScalesLinearly(_ small: Int, _ large: Int) {
        let unit = #"``![<video [![a](<a <img x [<img y ![a](b![a](<details <summary <img alt=" <a title='> \\\![a](b) "#
        let tail = #"<img alt="q > r" src="https://e.com/a.png">"#
        func duration(_ repeats: Int) -> Duration {
            let text = String(repeating: unit, count: repeats) + tail
            #expect(text.utf16.count < MarkdownHTML.maxScannedLength)
            let segments = MarkdownHTML.segments(ofParagraph: text)
            #expect(segments?.last == .media([Self.image("https://e.com/a.png", alt: "q > r")], source: tail))
            #expect(Self.mediaCount(text) == 1)
            let clock = ContinuousClock()
            return (0..<5).map { _ in
                clock.measure {
                    _ = MarkdownHTML.segments(ofParagraph: text)
                    _ = MarkdownHTML.detailsTags(in: text)
                    _ = MarkdownHTML.summaryLabel(text)
                }
            }.min()!
        }
        let ratio = duration(large) / duration(small)
        #expect(ratio < 8, "ratio \(ratio)")
    }

    // MARK: - Destinations

    @Test(arguments: [
        ("![a](https://e.com/shot(1).png)", "https://e.com/shot(1).png"),
        ("![a](https://e.com/a((b)(c(d))).png)", "https://e.com/a((b)(c(d))).png"),
        (#"![a](https://e.com/a\).png)"#, "https://e.com/a).png"),
        (#"![a](https://e.com/a\(b.png)"#, "https://e.com/a(b.png"),
        ("![a](<https://e.com/my shot (1).png>)", "https://e.com/my shot (1).png"),
        (#"![a](<https://e.com/a\>b.png>)"#, "https://e.com/a>b.png"),
        (#"![a](https://e.com/a.png "Title (1)")"#, "https://e.com/a.png"),
        ("![a](https://e.com/a.png 'Title')", "https://e.com/a.png"),
        ("![a](https://e.com/a.png (Title))", "https://e.com/a.png"),
        ("![a](https://e.com/a.png?x=1&amp;y=2)", "https://e.com/a.png?x=1&y=2"),
        ("![a](https://e.com/a.png?x=1&#38;y=2&#x26;z=3)", "https://e.com/a.png?x=1&y=2&z=3"),
        (#"![a](https://e.com/a.png?x=\&amp;)"#, "https://e.com/a.png?x=&amp;"),
        ("![a](https://e.com/a.png?x=&amp;amp;)", "https://e.com/a.png?x=&amp;"),
        ("![a](https://e.com/a&#41;b&#40;.png)", "https://e.com/a)b(.png"),
        ("![a](<https://e.com/a&lt;b&gt;.png>)", "https://e.com/a<b>.png"),
        ("![a](https://e.com/a.png?x=&foo;&amp)", "https://e.com/a.png?x=&foo;&amp"),
        ("![a](<https://e.com/a&nbsp;b.png>)", "https://e.com/a\u{A0}b.png"),
        ("![a](https://e.com/a&#0;&#xD800;&#x110000;.png)", "https://e.com/a\u{FFFD}\u{FFFD}\u{FFFD}.png"),
    ])
    func destinations(_ markdown: String, _ source: String) {
        #expect(MarkdownBlock.parse(markdown) == [.media([Self.image(source, alt: "a")])])
    }

    @Test(arguments: [
        "![a](https://e.com/a(.png)",
        "![a](https://e.com/a).png)x(",
        "![a](<https://e.com/a.png)",
        "![a](<https://e.com/a\n.png>)",
        "![a]()",
        "![a](https://e.com/a.png \"open)",
        "![a](" + String(repeating: "(", count: 40) + "x" + String(repeating: ")", count: 40) + ")",
    ])
    func malformedDestinationsStayText(_ markdown: String) {
        let blocks = MarkdownBlock.parse(markdown)
        let images = blocks.filter { if case .media = $0 { true } else { false } }
        if markdown == "![a](https://e.com/a).png)x(" {
            #expect(images == [.media([Self.image("https://e.com/a", alt: "a")])])
        } else {
            #expect(images.isEmpty)
        }
    }

    @Test func linkedImagesShareTheDestinationScanner() {
        #expect(MarkdownBlock.parse("[![a](https://e.com/a(1).png)](https://e.com/page(2))")
            == [.media([Self.image("https://e.com/a(1).png", alt: "a", link: "https://e.com/page(2)")])])
        #expect(MarkdownBlock.parse(#"[<img src="https://e.com/a.png">](<https://e.com/my page>)"#)
            == [.media([Self.image("https://e.com/a.png", link: "https://e.com/my page")])])
        #expect(MarkdownBlock.parse(#"[![a](https://e.com/a.png)](https://e.com/b\)c "t")"#)
            == [.media([Self.image("https://e.com/a.png", alt: "a", link: "https://e.com/b)c")])])
        #expect(MarkdownBlock.parse("[![a](https://e.com/a.png?x&amp;y)](https://e.com/p?x=1&amp;y=2)")
            == [.media([Self.image("https://e.com/a.png?x&y", alt: "a", link: "https://e.com/p?x=1&y=2")])])
    }

    @Test func attributeValuesDecodeReferencesButNotBackslashes() {
        #expect(MarkdownBlock.parse(#"<img src="https://e.com/a.png?x=1&#38;y=2&amp;z=\&amp;" alt="&lt;b&gt; &foo;">"#)
            == [.media([Self.image(#"https://e.com/a.png?x=1&y=2&z=\&"#, alt: "<b> &foo;")])])
        #expect(MarkdownBlock.parse(#"<a href="https://e.com/p?x&amp;y"><img src=https://e.com/a.png></a>"#)
            == [.media([Self.image("https://e.com/a.png", link: "https://e.com/p?x&y")])])
    }

    // MARK: - Quoted attribute values

    @Test(arguments: [
        #"<img alt="a > b" src="https://e.com/a.png">"#,
        #"<img alt='a > b' src=https://e.com/a.png>"#,
        #"<img alt = "a > b" src='https://e.com/a.png'>"#,
    ])
    func aQuotedGreaterThanStaysInTheTag(_ tag: String) {
        #expect(MarkdownBlock.parse(tag) == [.media([Self.image("https://e.com/a.png", alt: "a > b")])])
    }

    @Test func oppositeQuotesInsideAValue() {
        #expect(MarkdownBlock.parse(#"<img alt="it's > x" src='https://e.com/"a".png'>"#)
            == [.media([Self.image(#"https://e.com/"a".png"#, alt: "it's > x")])])
    }

    @Test func aQuotedGreaterThanInWrappers() {
        #expect(MarkdownBlock.parse(#"<a href="https://e.com/p?a>b"><img src="https://e.com/a.png" alt='x > y'></a>"#)
            == [.media([Self.image("https://e.com/a.png", alt: "x > y", link: "https://e.com/p?a>b")])])
        #expect(MarkdownHTML.segments(ofParagraph: #"<p title="a > b"><img src=https://e.com/a.png></p>"#)?.count == 1)
    }

    @Test func aQuotedGreaterThanInVideoTags() {
        let video = MarkdownMedia(source: "https://e.com/v.mp4", alt: "a > b", kind: .video)
        #expect(MarkdownBlock.parse(#"<video title="a > b" src="https://e.com/v.mp4"></video>"#) == [.media([video])])
        let sourced = #"<video title="a > b"><source type='video/mp4; x>y' src="https://e.com/v.mp4"></video>"#
        #expect(MarkdownBlock.parse(sourced) == [.media([video])])
    }

    @MainActor
    @Test func aQuotedGreaterThanInDetailsAndSummary() {
        let blocks = MarkdownBlock.parse("<details title=\"open > x\">\n<summary title='a > b'>Label</summary>\n\nBody\n</details>")
        #expect(blocks == [.details(summary: "Label", blocks: [.paragraph("Body")], isOpen: false)])
        #expect(MarkdownHTML.summaryLabel(#"<b title="a > b">Bold</b> text"#) == "Bold text")
    }

    @Test func aTagNeverHoldsAnotherLessThanEvenQuoted() {
        #expect(Self.mediaCount(#"<img alt="<b>" src=https://e.com/a.png>"#) == 0)
        #expect(MarkdownHTML.segments(ofParagraph: #"<img alt="oops <img src=https://e.com/a.png>"#) == [
            .text(#"<img alt="oops"#),
            .media([Self.image("https://e.com/a.png")], source: "<img src=https://e.com/a.png>"),
        ])
    }

    @Test func anUnterminatedQuoteIsNotATag() {
        #expect(Self.mediaCount(#"<img src="https://e.com/a.png>"#) == 0)
        #expect(Self.mediaCount(#"<img src=https://e.com/a.png alt='x>"#) == 0)
    }

    @Test func aQuotedValueAtTheTagCap() {
        let head = #"<img src=https://e.com/a.png alt=""#
        let tail = #"">"#
        func tag(_ length: Int) -> String {
            head + String(repeating: ">", count: length - head.utf16.count - tail.utf16.count) + tail
        }
        #expect(Self.mediaCount(tag(MarkdownTextScanner.maxTagLength)) == 1)
        #expect(Self.mediaCount(tag(MarkdownTextScanner.maxTagLength + 1)) == 0)
    }

    // MARK: - Escapes

    @Test func anEscapedImageStaysProse() {
        let text = #"\![a](https://e.com/a.png)"#
        #expect(MarkdownHTML.segments(ofParagraph: text) == nil)
        #expect(MarkdownBlock.parse(text) == [.paragraph(text)])
    }

    @Test func anEscapedBackslashLeavesTheImage() {
        #expect(MarkdownHTML.segments(ofParagraph: #"\\![a](https://e.com/a.png)"#) == [
            .text(#"\\"#),
            .media([Self.image("https://e.com/a.png", alt: "a")], source: "![a](https://e.com/a.png)"),
        ])
    }

    @Test func anEscapedLinkBracketLeavesTheImageUnlinked() {
        #expect(MarkdownHTML.segments(ofParagraph: #"\[![a](https://e.com/a.png)](https://e.com/page)"#) == [
            .text(#"\["#),
            .media([Self.image("https://e.com/a.png", alt: "a")], source: "![a](https://e.com/a.png)"),
            .text("](https://e.com/page)"),
        ])
    }

    @Test(arguments: [(1, 0), (2, 1), (3, 0), (4, 1)])
    func backslashesBeforeAnImgTag(_ backslashes: Int, _ count: Int) {
        #expect(Self.mediaCount(String(repeating: #"\"#, count: backslashes) + "<img src=https://e.com/a.png>") == count)
    }

    @Test func anEscapedImageBesideARealOne() {
        #expect(MarkdownHTML.segments(ofParagraph: #"\![a](https://e.com/a.png) ![b](https://e.com/b.png)"#) == [
            .text(#"\![a](https://e.com/a.png)"#),
            .media([Self.image("https://e.com/b.png", alt: "b")], source: "![b](https://e.com/b.png)"),
        ])
    }

    @Test func nestingAtTheLimitStillParses() {
        let depth = MarkdownTextScanner.maxDestinationNesting
        let source = "x" + String(repeating: "(", count: depth) + String(repeating: ")", count: depth)
        #expect(MarkdownBlock.parse("![a](\(source))") == [.media([Self.image(source, alt: "a")])])
    }
}
