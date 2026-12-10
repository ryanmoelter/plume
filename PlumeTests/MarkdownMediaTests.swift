import AppKit
import ImageIO
import UniformTypeIdentifiers
import Foundation
import SwiftUI
import Testing
@testable import Plume

struct MarkdownMediaTests {
    private static let attachment = "https://github.com/user-attachments/assets/0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b"

    private static func image(_ source: String, alt: String = "", width: CGFloat? = nil, height: CGFloat? = nil) -> MarkdownMedia {
        MarkdownMedia(source: source, alt: alt, width: width, height: height, kind: .image)
    }

    // MARK: - Media paragraphs

    @Test func imgTagWithHeight() {
        let blocks = MarkdownBlock.parse(#"<img alt="Tablet" src="\#(Self.attachment)" height="300" />"#)
        #expect(blocks == [.media([Self.image(Self.attachment, alt: "Tablet", height: 300)])])
    }

    @Test func imgTagAttributeOrderAndClosingVary() {
        let blocks = MarkdownBlock.parse(#"<img width='120px' src=https://example.com/a.png alt="A &amp; B">"#)
        #expect(blocks == [.media([Self.image("https://example.com/a.png", alt: "A & B", width: 120)])])
    }

    @Test func percentageSizeIsIgnored() {
        let blocks = MarkdownBlock.parse(#"<img src="https://example.com/a.png" width="50%">"#)
        #expect(blocks == [.media([Self.image("https://example.com/a.png")])])
    }

    @Test func markdownImage() {
        let blocks = MarkdownBlock.parse("![Before](https://example.com/before.png)")
        #expect(blocks == [.media([Self.image("https://example.com/before.png", alt: "Before")])])
    }

    @Test func localPathImage() {
        let blocks = MarkdownBlock.parse("![](/tmp/shot.png)")
        #expect(blocks == [.media([Self.image("/tmp/shot.png")])])
    }

    @Test func bareAttachmentURLIsUnknownMedia() {
        let blocks = MarkdownBlock.parse(Self.attachment)
        #expect(blocks == [.media([MarkdownMedia(source: Self.attachment, kind: .unknown)])])
    }

    @Test func bareVideoFileURLIsVideo() {
        let blocks = MarkdownBlock.parse("https://example.com/demo.mp4")
        #expect(blocks == [.media([MarkdownMedia(source: "https://example.com/demo.mp4", kind: .video)])])
    }

    @Test func otherBareURLStaysAParagraph() {
        let blocks = MarkdownBlock.parse("https://example.com/page")
        #expect(blocks == [.paragraph("https://example.com/page")])
    }

    @Test func videoTag() {
        let blocks = MarkdownBlock.parse(#"<video src="https://example.com/v.mov" width="400"></video>"#)
        #expect(blocks == [.media([MarkdownMedia(source: "https://example.com/v.mov", width: 400, kind: .video)])])
    }

    @Test func videoTagWithSourceChild() {
        let blocks = MarkdownBlock.parse(#"<video controls><source src="https://example.com/v.webm"></video>"#)
        #expect(blocks == [.media([MarkdownMedia(source: "https://example.com/v.webm", kind: .video)])])
    }

    @Test func mediaSeparatedByBreaksFormOneRun() {
        let blocks = MarkdownBlock.parse("""
        <p align="center">
        <img src="https://example.com/a.png" height="300"><br>
        <img src="https://example.com/b.png" height="300" />
        </p>
        """)
        #expect(blocks == [.media([
            Self.image("https://example.com/a.png", height: 300),
            Self.image("https://example.com/b.png", height: 300),
        ])])
    }

    @Test func linkedImageRendersTheImage() {
        let blocks = MarkdownBlock.parse("[![Build](https://example.com/badge.svg)](https://example.com/ci)")
        var badge = Self.image("https://example.com/badge.svg", alt: "Build")
        badge.link = "https://example.com/ci"
        #expect(blocks == [.media([badge])])
    }

    @Test func anchorAroundAnImgKeepsItsLink() {
        let blocks = MarkdownBlock.parse(#"<a href="https://example.com/full"><img src="https://example.com/a.png" width="100"></a>"#)
        var image = Self.image("https://example.com/a.png", width: 100)
        image.link = "https://example.com/full"
        #expect(blocks == [.media([image])])
    }

    @Test func fillerInsideCodeSpansStaysInTheProse() {
        let blocks = MarkdownBlock.parse("Wrap it in `<p>` and `<br>`: ![a](https://example.com/a.png)")
        #expect(blocks == [.paragraph("Wrap it in `<p>` and `<br>`:"), .media([Self.image("https://example.com/a.png", alt: "a")])])
    }

    @Test func bareFileAttachmentStaysALink() {
        let url = "https://github.com/user-attachments/files/123/log.txt"
        #expect(MarkdownBlock.parse(url) == [.paragraph(url)])
    }

    @Test func imagesMixedIntoProseSplitInSourceOrder() {
        let parsed = MarkdownBlock.parseWithSources("""
        Tablet: attach, remove, send, reply.
        \(Self.attachment)
        Phone below.
        """)
        #expect(parsed.map(\.block) == [
            .paragraph("Tablet: attach, remove, send, reply."),
            .media([MarkdownMedia(source: Self.attachment, kind: .unknown)]),
            .paragraph("Phone below."),
        ])
        #expect(parsed.map(\.source) == ["Tablet: attach, remove, send, reply.", Self.attachment, "Phone below."])
    }

    @Test func imgInBackticksStaysAParagraph() {
        let text = "Use `<img src=\"x.png\">` for sized images, or `![alt](url)`."
        #expect(MarkdownBlock.parse(text) == [.paragraph(text)])
    }

    @Test func fencedDetailsAndImagesStayCode() {
        let code = "<details>\n<summary>x</summary>\n<img src=\"https://example.com/a.png\">\n</details>"
        let blocks = MarkdownBlock.parse("```html\n\(code)\n```")
        #expect(blocks == [.codeBlock(language: "html", code: code)])
    }

    @Test func tableCellOfOnlyImages() {
        #expect(MarkdownHTML.mediaOnly(#"<img src="https://example.com/a.png" width="250">"#)
            == [Self.image("https://example.com/a.png", width: 250)])
        #expect(MarkdownHTML.mediaOnly("Before") == nil)
        #expect(MarkdownHTML.mediaOnly("see ![a](https://example.com/a.png)") == nil)
    }

    @Test func beforeAfterTableKeepsTagsInItsCells() {
        let blocks = MarkdownBlock.parse("""
        | Before | After |
        | --- | --- |
        | <img src="https://example.com/a.png" width="250"> | <img src="https://example.com/b.png" width="250"> |
        """)
        guard case let .table(_, _, rows) = blocks.first else {
            Issue.record("expected a table, got \(blocks)")
            return
        }
        #expect(rows[0].allSatisfy { MarkdownHTML.mediaOnly($0) != nil })
    }

    // MARK: - Details

    @Test func detailsWithHeadingSummary() {
        let blocks = MarkdownBlock.parse("""
        <details>
        <summary><h3>Screenshots</h3></summary>

        Tablet: attach, remove, send, reply.
        <img alt="Tablet" src="\(Self.attachment)" height="300" />
        </details>
        """)
        #expect(blocks == [.details(
            summary: "Screenshots",
            blocks: [
                .paragraph("Tablet: attach, remove, send, reply."),
                .media([Self.image(Self.attachment, alt: "Tablet", height: 300)]),
            ],
            isOpen: false
        )])
    }

    @Test func detailsOpenStartsExpanded() {
        let blocks = MarkdownBlock.parse("<details open>\n<summary>Logs</summary>\n\nAll green.\n</details>")
        #expect(blocks == [.details(summary: "Logs", blocks: [.paragraph("All green.")], isOpen: true)])
    }

    @Test func summaryOnTheOpeningLine() {
        let blocks = MarkdownBlock.parse("<details><summary>Notes <b>here</b></summary>\n\nBody\n</details>\n\nAfter")
        #expect(blocks == [
            .details(summary: "Notes here", blocks: [.paragraph("Body")], isOpen: false),
            .paragraph("After"),
        ])
    }

    @Test func detailsOnOneLine() {
        let blocks = MarkdownBlock.parse("<details><summary>A</summary>Body</details>")
        #expect(blocks == [.details(summary: "A", blocks: [.paragraph("Body")], isOpen: false)])
    }

    @Test func missingSummaryReadsDetails() {
        let blocks = MarkdownBlock.parse("<details>\n\nBody\n</details>")
        #expect(blocks == [.details(summary: "Details", blocks: [.paragraph("Body")], isOpen: false)])
    }

    @Test(arguments: ["<summary></summary>", "<summary> </summary>", #"<summary><img src="https://e.com/a.png"></summary>"#])
    func anEmptySummaryReadsDetails(_ summary: String) {
        let blocks = MarkdownBlock.parse("<details>\n\(summary)\nBody\n</details>")
        #expect(blocks == [.details(summary: "Details", blocks: [.paragraph("Body")], isOpen: false)])
    }

    @Test func aNestedEmptySummaryReadsDetails() {
        let blocks = MarkdownBlock.parse("<details><summary>Outer</summary>\n<details><summary></summary>\nInner\n</details>\n</details>")
        #expect(blocks == [.details(
            summary: "Outer",
            blocks: [.details(summary: "Details", blocks: [.paragraph("Inner")], isOpen: false)],
            isOpen: false
        )])
    }

    @MainActor
    @Test func detailsBodiesAreSelectableOnlyOutsideTheTranscript() {
        #expect(!MarkdownDetailsView.bodyIsSelectable(inTranscript: true))
        #expect(MarkdownDetailsView.bodyIsSelectable(inTranscript: false))
        #expect(!EnvironmentValues().markdownIsInTranscript)
    }

    @MainActor
    @Test func aHostedChatRowIsInTheTranscript() {
        final class Seen { var isInTranscript: Bool? }
        struct Probe: View {
            @Environment(\.markdownIsInTranscript) private var isInTranscript
            let seen: Seen
            var body: some View {
                seen.isInTranscript = isInTranscript
                return Color.clear.frame(width: 10, height: 10)
            }
        }
        let seen = Seen()
        let root = ChatListItemRoot(state: ChatListItemState(), width: 100, environment: ChatListItemEnvironment(chatFontSize: 13)) { _ in
            Probe(seen: seen)
        }
        _ = NSHostingController(rootView: root).sizeThatFits(in: CGSize(width: 100, height: CGFloat.infinity))
        #expect(seen.isInTranscript == true)
    }

    @Test func unterminatedDetailsRunsToTheEnd() {
        let blocks = MarkdownBlock.parse("<details>\n<summary>Open</summary>\n\n# Title\n\nText")
        #expect(blocks == [.details(
            summary: "Open",
            blocks: [.heading(level: 1, text: "Title"), .paragraph("Text")],
            isOpen: false
        )])
    }

    @Test func nestedDetails() {
        let blocks = MarkdownBlock.parse("""
        <details>
        <summary>Outer</summary>

        Before
        <details>
        <summary>Inner</summary>

        Deep
        </details>

        After
        </details>
        Tail
        """)
        #expect(blocks == [
            .details(
                summary: "Outer",
                blocks: [
                    .paragraph("Before"),
                    .details(summary: "Inner", blocks: [.paragraph("Deep")], isOpen: false),
                    .paragraph("After"),
                ],
                isOpen: false
            ),
            .paragraph("Tail"),
        ])
    }

    @Test func closingTagInsideBodyFenceDoesNotClose() {
        let blocks = MarkdownBlock.parse("<details>\n<summary>S</summary>\n\n```\n</details>\n```\n</details>")
        #expect(blocks == [.details(summary: "S", blocks: [.codeBlock(language: nil, code: "</details>")], isOpen: false)])
    }

    @Test func detailsEndsAParagraphAboveIt() {
        let blocks = MarkdownBlock.parse("Intro\n<details>\n<summary>S</summary>\nBody\n</details>")
        #expect(blocks == [
            .paragraph("Intro"),
            .details(summary: "S", blocks: [.paragraph("Body")], isOpen: false),
        ])
    }

    @Test func detailsTagsInInlineCodeDoNotNest() {
        let blocks = MarkdownBlock.parse("<details>\n<summary>S</summary>\n\nUse `<details>` like this.\n</details>\nAfter")
        #expect(blocks == [
            .details(summary: "S", blocks: [.paragraph("Use `<details>` like this.")], isOpen: false),
            .paragraph("After"),
        ])
    }

    @Test func textAfterTheClosingTagIsNotTheDetailsSource() {
        let parsed = MarkdownBlock.parseWithSources("<details>\n<summary>S</summary>\nBody\n</details> Tail")
        #expect(parsed.map(\.block) == [
            .details(summary: "S", blocks: [.paragraph("Body")], isOpen: false),
            .paragraph(" Tail"),
        ])
        #expect(parsed.first?.source == "<details>\n<summary>S</summary>\nBody\n</details>")
    }

    @Test func strayClosingTagIsHidden() {
        #expect(MarkdownBlock.parse("Text\n</details>") == [.paragraph("Text")])
    }

    @Test func noBreakSpaceBeforeDetailsStillOpensIt() {
        let parsed = MarkdownBlock.parseWithSources("\u{00A0}<details>\n<summary>S</summary>\nBody\n</details>")
        #expect(parsed.map(\.block) == [.details(summary: "S", blocks: [.paragraph("Body")], isOpen: false)])
    }

    @Test func aMalformedSummaryNeverTakesASiblingsSummary() {
        let blocks = MarkdownBlock.parse("""
        <details>
        <summary>Broken
        body one
        </details>
        <details>
        <summary>Good</summary>
        body two
        </details>
        """)
        #expect(blocks.count == 2)
        guard case let .details(first, _, _) = blocks.first else {
            Issue.record("expected details, got \(blocks)")
            return
        }
        #expect(first == "Details")
        #expect(blocks.last == .details(summary: "Good", blocks: [.paragraph("body two")], isOpen: false))
    }

    @Test func aSummaryNeverTakesANestedSectionsSummary() {
        let blocks = MarkdownBlock.parse("<details>\n<summary>Outer\n<details>\n<summary>Inner</summary>\nDeep\n</details>\n</details>")
        guard case let .details(summary, inner, _) = blocks.first else {
            Issue.record("expected details, got \(blocks)")
            return
        }
        #expect(summary == "Details")
        #expect(inner.contains(.details(summary: "Inner", blocks: [.paragraph("Deep")], isOpen: false)))
    }

    @Test func sameLineNestingKeepsTrailingText() {
        let parsed = MarkdownBlock.parseWithSources(
            "<details><summary>A</summary><details><summary>B</summary>inner</details></details> tail"
        )
        #expect(parsed.map(\.block) == [
            .details(
                summary: "A",
                blocks: [.details(summary: "B", blocks: [.paragraph("inner")], isOpen: false)],
                isOpen: false
            ),
            .paragraph(" tail"),
        ])
    }

    @Test func detailsNestEightDeepAndANinthIsText() {
        func nested(_ count: Int) -> String {
            (1...count).map { "<details>\n<summary>L\($0)</summary>" }.joined(separator: "\n")
                + "\ncore\n" + Array(repeating: "</details>", count: count).joined(separator: "\n")
        }
        #expect(Self.detailsDepth(MarkdownBlock.parse(nested(8))) == 8)
        #expect(Self.innermost(MarkdownBlock.parse(nested(8))) == [.paragraph("core")])

        let nine = MarkdownBlock.parse(nested(9))
        #expect(Self.detailsDepth(nine) == 8)
        #expect(Self.innermost(nine) == [.paragraph("<details>\n<summary>L9</summary>\ncore")])
    }

    @Test func hostileNestingParsesToTheCap() {
        let hostile = Array(repeating: "<details><summary>x", count: 6500).joined(separator: "\n")
        let blocks = MarkdownBlock.parse(hostile)
        #expect(blocks.count == 1)
        #expect(Self.detailsDepth(blocks) == MarkdownBlock.maxDetailsDepth)
    }

    private static func detailsDepth(_ blocks: [MarkdownBlock]) -> Int {
        blocks.map { block in
            if case let .details(_, inner, _) = block { 1 + detailsDepth(inner) } else { 0 }
        }.max() ?? 0
    }

    private static func innermost(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
        for block in blocks {
            if case let .details(_, inner, _) = block { return innermost(inner) }
        }
        return blocks
    }

    // MARK: - Sizes

    @Test(arguments: [
        ("640", 640), ("640.5", 640.5), ("1", 1), ("8192", 8192), ("8192.1", nil), ("0", nil), ("-5", nil),
        ("inf", nil), ("nan", nil), ("1e20", nil),
    ] as [(String, CGFloat?)])
    func sizeAttributesOutsideTheRangeReadAsAbsent(value: String, expected: CGFloat?) {
        #expect(MarkdownHTML.dimension(value) == expected)
        let blocks = MarkdownBlock.parse(#"<img src="https://e.com/a.png" width="\#(value)">"#)
        #expect(blocks == [.media([Self.image("https://e.com/a.png", width: expected)])])
    }

    @MainActor
    @Test func sourceNeverTrapsOnAnInvalidSize() {
        for value in [CGFloat.infinity, -.infinity, .nan, 1e20, -5, 0] {
            let media = Self.image("https://e.com/a.png", alt: "A", width: value, height: 300)
            #expect(MarkdownSource.markdown(of: .media([media])) == #"<img alt="A" src="https://e.com/a.png" height="300" />"#)
            let bare = Self.image("https://e.com/a.png", alt: "A", width: value)
            #expect(MarkdownSource.markdown(of: .media([bare])) == "![A](https://e.com/a.png)")
        }
        let fractional = Self.image("https://e.com/a.png", alt: "A", width: 640.5)
        #expect(MarkdownSource.markdown(of: .media([fractional])) == #"<img alt="A" src="https://e.com/a.png" width="641" />"#)
    }

    @Test func fittedLayoutOfAnInfiniteSizeIsEmpty() {
        #expect(FittedMediaLayout(size: CGSize(width: CGFloat.infinity, height: 100)).fitted(to: 400) == .zero)
        #expect(FittedMediaLayout(size: CGSize(width: 100, height: CGFloat.nan)).fitted(to: 400) == .zero)
    }

    @MainActor
    @Test func anEscapedSummaryRoundTripsAsText() {
        let blocks = MarkdownBlock.parse("<details>\n<summary>Fix &lt;details&gt; &amp; more</summary>\n\nBody\n</details>")
        let details = MarkdownBlock.details(summary: "Fix <details> & more", blocks: [.paragraph("Body")], isOpen: false)
        #expect(blocks == [details])
        let written = MarkdownSource.markdown(of: details)
        #expect(written.contains("<summary>Fix &lt;details&gt; &amp; more</summary>"))
        #expect(MarkdownBlock.parse(written) == [details])
    }

    @Test func displaySizeHonorsAttributes() {
        let both = MarkdownMedia(source: "x", width: 200, height: 100, kind: .image)
        #expect(both.displaySize(natural: CGSize(width: 1000, height: 1000)) == CGSize(width: 200, height: 100))
        let height = MarkdownMedia(source: "x", height: 300, kind: .image)
        #expect(height.displaySize(natural: CGSize(width: 540, height: 1200)) == CGSize(width: 135, height: 300))
    }

    @Test func displaySizeCapsANaturalSizeAtTheDefaultHeight() {
        let media = MarkdownMedia(source: "x", kind: .image)
        #expect(media.displaySize(natural: CGSize(width: 540, height: 1200)) == CGSize(width: 162, height: 360))
        #expect(media.displaySize(natural: CGSize(width: 300, height: 100)) == CGSize(width: 300, height: 100))
        #expect(media.displaySize(natural: nil) == MarkdownMedia.placeholderSize)
    }

    @Test func fittedLayoutScalesDownToTheColumn() {
        let layout = FittedMediaLayout(size: CGSize(width: 800, height: 400))
        #expect(layout.fitted(to: 400) == CGSize(width: 400, height: 200))
        #expect(layout.fitted(to: nil) == CGSize(width: 800, height: 400))
        #expect(layout.fitted(to: 1000) == CGSize(width: 800, height: 400))
    }

    // MARK: - Auth scoping

    @Test(arguments: [
        "https://github.com/user-attachments/assets/abc",
        "https://GitHub.com/user-attachments/assets/abc",
        "https://github.com/acme/widgets/assets/12345/abc",
    ])
    func tokenGoesToGitHubAttachments(_ url: String) {
        #expect(RemoteMediaPolicy.authorizes(URL(string: url)))
    }

    @Test(arguments: [
        "http://github.com/user-attachments/assets/abc",
        "https://github.com/user-attachments/files/123/log.txt",
        "https://github.com/user-attachments/assets/",
        "https://avatars.githubusercontent.com/u/1",
        "https://github.com.evil.com/user-attachments/assets/abc",
        "https://evil.com/github.com/user-attachments/assets/abc",
        "https://api.github.com/user-attachments/assets/abc",
        "https://raw.githubusercontent.com/acme/widgets/main/a.png",
        "https://github.com/acme/widgets/blob/main/a.png",
        "https://github.com:8443/user-attachments/assets/abc",
        "https://user:pass@github.com/user-attachments/assets/abc",
        "https://github-production-user-asset-6210df.s3.amazonaws.com/1/abc.png",
        "file:///github.com/user-attachments/assets/abc",
        "https://github.com/user-attachments/assets/../../acme/private/raw/main/x.png",
        "https://github.com/user-attachments/assets/%2F..%2F..%2Facme/private/raw/main/x.png",
        "https://github.com/user-attachments/assets/abc%2f..%2f..%2fx.png",
        "https://github.com/user-attachments/assets/%2e%2e/x.png",
        "https://github.com/user-attachments/assets/./abc",
        "https://github.com/user-attachments/assets/abc/..",
        "https://github.com/acme/widgets/assets/../../../x/raw/main/a.png",
        "https://github.com/user-attachments/assets/abc%5c..%5cx",
    ])
    func tokenStaysHome(_ url: String) {
        #expect(!RemoteMediaPolicy.authorizes(URL(string: url)))
        if let parsed = URL(string: url), parsed.path.contains("..") || parsed.path.contains("/./") {
            #expect(!RemoteMediaPolicy.autoLoads(parsed))
        }
    }

    @Test func redirectToStorageDropsTheToken() throws {
        var request = URLRequest(url: try #require(URL(string: "https://github-production-user-asset-6210df.s3.amazonaws.com/1/a.png")))
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let redirected = try #require(RemoteMediaPolicy.redirected(request, from: nil))
        #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func redirectWithinAttachmentsKeepsTheToken() throws {
        var request = URLRequest(url: try #require(URL(string: "https://github.com/user-attachments/assets/b")))
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        #expect(RemoteMediaPolicy.redirected(request, from: nil)?.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    @Test func redirectOffHTTPIsRefused() throws {
        let request = URLRequest(url: try #require(URL(string: "file:///etc/passwd")))
        #expect(RemoteMediaPolicy.redirected(request, from: nil) == nil)
    }

    @Test(arguments: [
        "https://github.com/user-attachments/assets/abc",
        "https://github.com/acme/widgets/assets/12345/abc",
        "https://avatars.githubusercontent.com/u/1?v=4",
        "https://private-user-images.githubusercontent.com/1/abc.png?jwt=x",
        "https://camo.githubusercontent.com/abc/def",
    ])
    func gitHubMediaLoadsOnItsOwn(_ source: String) {
        #expect(RemoteMediaPolicy.decision(for: MarkdownMedia(source: source, kind: .image), trust: .forge) == .load)
    }

    @Test(arguments: [
        ("https://img.shields.io/badge/a.svg", "img.shields.io"),
        ("https://githubusercontent.com.evil.com/a.png", "githubusercontent.com.evil.com"),
        ("https://github-production-user-asset-6210df.s3.amazonaws.com/1/a.png", "github-production-user-asset-6210df.s3.amazonaws.com"),
        ("https://github.com/user-attachments/files/1/a.png", "github.com"),
    ])
    func otherHostsWaitForAClick(_ source: String, _ host: String) {
        #expect(RemoteMediaPolicy.decision(for: MarkdownMedia(source: source, kind: .image), trust: .local) == .askFirst(host: host))
    }

    @Test func localFilesLoadOnlyFromTheChat() {
        for source in ["/tmp/shot.png", "~/shot.png", "file:///tmp/shot.png"] {
            let media = MarkdownMedia(source: source, kind: .image)
            #expect(RemoteMediaPolicy.decision(for: media, trust: .local) == .load)
            #expect(RemoteMediaPolicy.decision(for: media, trust: .forge) == .refuse)
        }
    }

    @Test(arguments: [
        "http://avatars.githubusercontent.com/u/1",
        "http://github.com/user-attachments/assets/abc",
        "http://example.com/a.png",
    ])
    func plainHTTPNeverLoads(_ source: String) {
        let media = MarkdownMedia(source: source, kind: .image)
        #expect(RemoteMediaPolicy.decision(for: media, trust: .local) == .refuse)
        #expect(RemoteMediaLocation(source)?.browserURL != nil)
    }

    @Test(arguments: ["/net/server/a.png", "/Network/Servers/a.png", "/home/me/a.png", "/Volumes/Share/a.png", "/tmp/../Volumes/x.png", "file:///net/a.png"])
    func automountPathsNeverLoad(_ source: String) {
        #expect(RemoteMediaPolicy.decision(for: MarkdownMedia(source: source, kind: .image), trust: .local) == .refuse)
    }

    @Test func onlyARegularFileLoadsLocally() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-regular-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "a.png")
        try Data("x".utf8).write(to: file)
        let fifo = directory.appending(path: "pipe.png")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let link = directory.appending(path: "link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

        #expect(RemoteMediaLocation.isRegularFile(file))
        #expect(!RemoteMediaLocation.isRegularFile(fifo))
        #expect(!RemoteMediaLocation.isRegularFile(link))
        #expect(!RemoteMediaLocation.isRegularFile(directory))
        #expect(!RemoteMediaLocation.isRegularFile(directory.appending(path: "missing.png")))
        #expect(!RemoteMediaLocation.isRegularFile(URL(fileURLWithPath: "/Volumes/Share/a.png")))
    }

    @Test func webmNeverLoads() {
        let media = MarkdownMedia(source: "https://github.com/user-attachments/assets/clip.webm", kind: .video)
        #expect(RemoteMediaPolicy.decision(for: media, trust: .local) == .refuse)
    }

    @Test func automaticLoadsRedirectOnlyToGitHubStorage() throws {
        let original = try #require(URL(string: "https://github.com/user-attachments/assets/abc"))
        let storage = URLRequest(url: try #require(URL(string: "https://github-production-user-asset-6210df.s3.amazonaws.com/1/a.png")))
        #expect(RemoteMediaPolicy.redirected(storage, from: original) != nil)
        let images = URLRequest(url: try #require(URL(string: "https://private-user-images.githubusercontent.com/1/a.png")))
        #expect(RemoteMediaPolicy.redirected(images, from: original) != nil)
        let elsewhere = URLRequest(url: try #require(URL(string: "https://tracker.example.com/pixel.png")))
        #expect(RemoteMediaPolicy.redirected(elsewhere, from: original) == nil)
        let lookalike = URLRequest(url: try #require(URL(string: "https://github-production-user-asset-x.s3.amazonaws.com.evil.com/a")))
        #expect(RemoteMediaPolicy.redirected(lookalike, from: original) == nil)
    }

    @Test func aClickedLoadMayRedirectAnywhere() throws {
        let original = try #require(URL(string: "https://img.shields.io/badge/a.svg"))
        let elsewhere = URLRequest(url: try #require(URL(string: "https://cdn.example.com/a.svg")))
        #expect(RemoteMediaPolicy.redirected(elsewhere, from: original) != nil)
    }

    @Test func downloadCaps() {
        let caps = RemoteMediaLimits.Caps()
        #expect(!caps.exceeds(mimeType: "image/png", expected: -1, received: 50 << 20))
        #expect(caps.exceeds(mimeType: "image/png", expected: -1, received: (50 << 20) + 1))
        #expect(caps.exceeds(mimeType: "image/png", expected: 60 << 20, received: 0))
        #expect(!caps.exceeds(mimeType: "video/mp4", expected: 400 << 20, received: 400 << 20))
        #expect(caps.exceeds(mimeType: "video/mp4", expected: -1, received: (500 << 20) + 1))
        #expect(caps.exceeds(mimeType: nil, expected: 51 << 20, received: 0))
        let automatic = RemoteMediaLimits.Caps(video: RemoteMediaLimits.automaticVideoBytes)
        #expect(automatic.exceeds(mimeType: "video/mp4", expected: (50 << 20) + 1, received: 0))
        #expect(!automatic.exceeds(mimeType: "video/mp4", expected: 50 << 20, received: 50 << 20))
    }

    @Test func imageBudgetNeverOverflows() {
        #expect(RemoteMediaLimits.budget(frames: 1, width: 1000, height: 1000) == .still)
        #expect(RemoteMediaLimits.budget(frames: 3, width: 100, height: 100) == .animate(bytes: 120_000))
        #expect(RemoteMediaLimits.budget(frames: 1, width: Int.max, height: Int.max) == .refuse)
        #expect(RemoteMediaLimits.budget(frames: Int.max, width: Int.max, height: 2) == .refuse)
        #expect(RemoteMediaLimits.budget(frames: Int.max, width: 5000, height: 5000) == .still)
        #expect(RemoteMediaLimits.budget(frames: 1, width: 10_001, height: 10_000) == .refuse)
        #expect(RemoteMediaLimits.budget(frames: 1, width: 10_000, height: 10_000) == .still)
        #expect(RemoteMediaLimits.budget(frames: 1, width: 0, height: 10) == .refuse)
    }

    /// A 15 KB one-bit PNG of 12000 × 10000 pixels, 120 megapixels, which
    /// would decode to about 480 MB.
    @Test func anImageClaimingTooManyPixelsIsRefusedUndecoded() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-bomb-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "bomb.png")
        try Self.blankPNG(width: 12_000, height: 10_000).write(to: file)
        #expect(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max < 100_000)
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 12_000)
        #expect(RemoteMediaStore.decodedImage(file) == nil)
    }

    private static func blankPNG(width: UInt32, height: UInt32) throws -> Data {
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let typed = Array(type.utf8) + body
            return bigEndian(UInt32(body.count)) + typed + bigEndian(crc32(typed))
        }
        func bigEndian(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        func crc32(_ bytes: [UInt8]) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in bytes {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
            }
            return ~crc
        }
        // Each row is a filter byte and one bit per pixel, all zero.
        let raw = Data(count: Int(height) * (Int(width) / 8 + 1))
        let deflated = try (raw as NSData).compressed(using: .zlib) as Data
        // Adler-32 of zeros: the low half stays 1 and the high half is the length.
        let adler = UInt32(raw.count % 65521) << 16 | 1
        let idat = [0x78, 0x9C] + [UInt8](deflated) + bigEndian(adler)
        let header = bigEndian(width) + bigEndian(height) + [1, 0, 0, 0, 0]
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        return Data(signature + chunk("IHDR", header) + chunk("IDAT", idat) + chunk("IEND", []))
    }

    @MainActor
    @Test func svgSniffsAndDecodes() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-svg-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let download = directory.appending(path: "download")
        try Data(#"<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20" fill="red"/></svg>"#.utf8).write(to: download)
        #expect(RemoteMediaDiskCache.fileExtension(mimeType: "image/svg+xml", sniffing: download) == "svg")
        let page = directory.appending(path: "page")
        try Data("<html><body><svg></svg></body></html>".utf8).write(to: page)
        #expect(RemoteMediaDiskCache.fileExtension(mimeType: "text/html", sniffing: page) == nil)

        let stored = directory.appending(path: "media.svg")
        try FileManager.default.moveItem(at: download, to: stored)
        let resolved = try #require(RemoteMediaStore.decodedImage(stored))
        guard case let .image(image, file, isAnimated) = resolved.entry else {
            Issue.record("expected an image, got \(resolved.entry)")
            return
        }
        #expect(image.size == CGSize(width: 40, height: 20))
        #expect(image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width == 80)
        #expect(file == stored)
        #expect(!isAnimated)

        let wide = MarkdownMedia(source: stored.path, width: 4000, kind: .image)
        let large = try #require(RemoteMediaStore.decodedImage(stored, for: wide))
        guard case let .image(raster, _, _) = large.entry else {
            Issue.record("expected an image, got \(large.entry)")
            return
        }
        #expect(raster.size == CGSize(width: 40, height: 20))
        let pixels = raster.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #expect(pixels?.width == 4096)
        #expect(pixels?.height == 2048)
        #expect(large.cost >= 4096 * 2048 * 4)
    }

    @Test func locationsRefuseOtherSchemes() {
        #expect(RemoteMediaLocation("https://example.com/a.png") == .remote(URL(string: "https://example.com/a.png")!))
        #expect(RemoteMediaLocation("/tmp/a.png") == .file(URL(fileURLWithPath: "/tmp/a.png")))
        #expect(RemoteMediaLocation("javascript:alert(1)") == nil)
        #expect(RemoteMediaLocation("data:image/png;base64,AAAA") == nil)
        #expect(RemoteMediaLocation("images/a.png") == nil)
    }

    @Test func protocolRelativeSourcesAreHTTPS() {
        #expect(RemoteMediaLocation("//example.com/a.png") == .remote(URL(string: "https://example.com/a.png")!))
        #expect(RemoteMediaPolicy.decision(for: Self.image("//example.com/a.png"), trust: .local) == .askFirst(host: "example.com"))
        #expect(RemoteMediaPolicy.decision(for: Self.image("//avatars.githubusercontent.com/u/1"), trust: .forge) == .load)
    }

    @Test func angleBracketDestinationsMayHoldSpaces() {
        #expect(MarkdownBlock.parse("![Shot](</tmp/my shots/a b.png>)") == [.media([Self.image("/tmp/my shots/a b.png", alt: "Shot")])])
    }

    @MainActor
    @Test func localPathsLoadLiterallyThenDecoded() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-local-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = try #require(FakeRemoteMediaFetcher.png(width: 20, height: 20, label: "x"))
        for name in ["a b.png", "c%20d.png", "e#f.png"] {
            try png.write(to: directory.appending(path: name))
        }
        let fetcher = FakeRemoteMediaFetcher(directory: directory)

        func loadedFile(_ source: String, trusted: Bool = true) async -> String? {
            let entry = await RemoteMediaStore.resolve(MarkdownMedia(source: source, kind: .image), fetcher: fetcher, allowsLocalFiles: trusted).entry
            return entry.file?.lastPathComponent
        }
        let base = directory.path
        let bracketed = MarkdownBlock.parse("![](<\(base)/a b.png>)")
        #expect(bracketed == [.media([Self.image("\(base)/a b.png")])])
        #expect(await loadedFile("\(base)/a b.png") == "a b.png")
        #expect(await loadedFile("\(base)/a%20b.png") == "a b.png")
        #expect(await loadedFile("\(base)/c%20d.png") == "c%20d.png")
        #expect(await loadedFile("\(base)/e%23f.png") == "e#f.png")
        #expect(await loadedFile("\(base)/a%20b.png", trusted: false) == nil)
        #expect(RemoteMediaPolicy.decision(for: Self.image("\(base)/a%20b.png"), trust: .forge) == .refuse)
    }

    @Test func bothLinkedImageFormsAreOneMediaRun() {
        let blocks = MarkdownBlock.parse(
            #"[<img src="https://e.com/ci.svg" alt="CI">](https://e.com/ci) [![Docs](https://e.com/docs.svg)](https://e.com/docs)"#
        )
        var ci = Self.image("https://e.com/ci.svg", alt: "CI")
        ci.link = "https://e.com/ci"
        var docs = Self.image("https://e.com/docs.svg", alt: "Docs")
        docs.link = "https://e.com/docs"
        #expect(blocks == [.media([ci, docs])])
    }

    // MARK: - Fake fetcher

    @Test func fakeFetcherDrawsImagesAndVideosAndFails() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-fake-media-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetcher = FakeRemoteMediaFetcher(directory: directory)
        let assets = "https://github.com/user-attachments/assets"

        let image = await RemoteMediaStore.resolve(
            MarkdownMedia(source: "\(assets)/shot?w=400&h=200", kind: .unknown), fetcher: fetcher, allowsLocalFiles: false
        ).entry
        guard case let .image(drawn, file, isAnimated) = image else {
            Issue.record("expected an image, got \(image)")
            return
        }
        #expect(drawn.size == CGSize(width: 200, height: 100))
        #expect(!isAnimated)
        #expect(file.pathExtension == "png")
        #expect(FileManager.default.fileExists(atPath: file.path))

        let video = await RemoteMediaStore.resolve(
            MarkdownMedia(source: "\(assets)/flow-video?w=320&h=180", kind: .unknown), fetcher: fetcher, allowsLocalFiles: false
        ).entry
        guard case let .video(_, size) = video else {
            Issue.record("expected a video, got \(video)")
            return
        }
        #expect(size == CGSize(width: 160, height: 90))

        let missing = await RemoteMediaStore.resolve(
            MarkdownMedia(source: "\(assets)/missing-shot", kind: .image), fetcher: fetcher, allowsLocalFiles: false
        ).entry
        guard case .failed = missing else {
            Issue.record("expected a failure, got \(missing)")
            return
        }

        let large = MarkdownMedia(source: "\(assets)/large-video?w=320&h=180", kind: .unknown)
        let waiting = await RemoteMediaStore.resolve(large, fetcher: fetcher, allowsLocalFiles: false).entry
        guard case let .largeVideo(bytes) = waiting else {
            Issue.record("expected a large video, got \(waiting)")
            return
        }
        #expect(bytes == FakeRemoteMediaFetcher.largeVideoBytes)
        let clicked = await RemoteMediaStore.resolve(
            large, fetcher: fetcher, allowsLocalFiles: false, videoByteLimit: RemoteMediaLimits.videoBytes
        ).entry
        guard case .video = clicked else {
            Issue.record("expected a video, got \(clicked)")
            return
        }
    }

    @Test func fakeFetcherDrawsAnimatedGIFsAndSVGs() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-fake-media-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetcher = FakeRemoteMediaFetcher(directory: directory)
        let assets = "https://github.com/user-attachments/assets"

        let gif = await RemoteMediaStore.resolve(
            MarkdownMedia(source: "\(assets)/typing-gif?w=120&h=60", kind: .image), fetcher: fetcher, allowsLocalFiles: false
        ).entry
        guard case let .image(_, gifFile, isAnimated) = gif else {
            Issue.record("expected an image, got \(gif)")
            return
        }
        #expect(isAnimated)
        #expect(gifFile.pathExtension == "gif")

        let svg = await RemoteMediaStore.resolve(
            MarkdownMedia(source: "\(assets)/flow-svg?w=300&h=150", kind: .image), fetcher: fetcher, allowsLocalFiles: false
        ).entry
        guard case let .image(drawn, svgFile, _) = svg else {
            Issue.record("expected an image, got \(svg)")
            return
        }
        #expect(svgFile.pathExtension == "svg")
        #expect(drawn.size == CGSize(width: 300, height: 150))
    }

    @Test func animatedGIFLoadsWholeAndLocalFilesNeedTrust() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-gif-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gif = directory.appending(path: "spin.gif")
        try Self.writeGIF(to: gif, frames: 3)
        let fetcher = FakeRemoteMediaFetcher(directory: directory)
        let media = MarkdownMedia(source: gif.path, kind: .image)

        let trusted = await RemoteMediaStore.resolve(media, fetcher: fetcher, allowsLocalFiles: true).entry
        guard case let .image(image, _, isAnimated) = trusted else {
            Issue.record("expected an image, got \(trusted)")
            return
        }
        #expect(isAnimated)
        #expect(image.size == CGSize(width: 20, height: 10))

        let untrusted = await RemoteMediaStore.resolve(media, fetcher: fetcher, allowsLocalFiles: false).entry
        guard case .failed = untrusted else {
            Issue.record("expected a failure, got \(untrusted)")
            return
        }
    }

    private static func writeGIF(to url: URL, frames: Int) throws {
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames, nil))
        for frame in 0..<frames {
            let context = try #require(CGContext(
                data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(CGColor(red: CGFloat(frame) / CGFloat(frames), green: 0.5, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        }
        #expect(CGImageDestinationFinalize(destination))
    }

    @MainActor
    @Test func aFailureExpiresSoARemountRetries() async {
        let media = MarkdownMedia(source: "javascript:retry-\(UUID().uuidString)", kind: .image)
        guard case .failed = await RemoteMediaStore.load(media, trust: .local) else {
            Issue.record("expected a failure")
            return
        }
        #expect(RemoteMediaStore.cached(media) != nil)
        #expect(RemoteMediaStore.cached(media, now: Date().addingTimeInterval(RemoteMediaStore.failureLifetime + 1)) == nil)
    }

    // MARK: - View state

    @MainActor
    @Test func aCachedLargeVideoPlaysOnAHostThatAsksFirst() {
        let media = MarkdownMedia(source: "https://example.com/big.mp4", kind: .video)
        let decision = RemoteMediaPolicy.decision(for: media, trust: .local)
        #expect(decision == .askFirst(host: "example.com"))
        var state = MarkdownMediaLoadState(source: media.source, cached: .largeVideo(bytes: 60 << 20))
        #expect(state.stateValue(decision) == "large-video")
        #expect(state.work(decision) == MarkdownMediaLoadState.Work.none)

        state.playLargeVideo()
        #expect(state.stateValue(decision) == "loading")
        #expect(state.work(decision) == .load(allowsLargeVideo: true))
        state.finish(.video(URL(fileURLWithPath: "/tmp/big.mp4"), naturalSize: nil), startedAt: state.generation)
        #expect(state.stateValue(decision) == "video")
    }

    @MainActor
    @Test func aMountedViewKeepsWhatTheStoreForgetsAndARemountRetries() async {
        let media = MarkdownMedia(source: "javascript:forget-\(UUID().uuidString)", kind: .image)
        _ = await RemoteMediaStore.load(media, trust: .local)
        let mounted = MarkdownMediaLoadState(source: media.source, cached: RemoteMediaStore.cached(media))
        #expect(mounted.stateValue(.load) == "failed")

        let later = Date().addingTimeInterval(RemoteMediaStore.failureLifetime + 1)
        #expect(RemoteMediaStore.cached(media, now: later) == nil)
        #expect(mounted.stateValue(.load) == "failed")
        #expect(mounted.work(.load) == MarkdownMediaLoadState.Work.none)

        let remounted = MarkdownMediaLoadState(source: media.source, cached: RemoteMediaStore.cached(media, now: later))
        #expect(remounted.stateValue(.load) == "loading")
        #expect(remounted.work(.load) == .load(allowsLargeVideo: false))
    }

    /// Each mount draws what the store cached, then checks the file behind
    /// it: a rewrite, corruption, deletion and a file reappearing all show.
    @MainActor
    @Test func aCachedLocalImageIsCheckedOnEveryMount() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-local-media-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "shot.png")
        let small = try #require(FakeRemoteMediaFetcher.png(width: 20, height: 20, label: "a"))
        let large = try #require(FakeRemoteMediaFetcher.png(width: 40, height: 40, label: "b"))
        try small.write(to: file)
        let media = MarkdownMedia(source: file.path, kind: .image)

        func mount() async -> MarkdownMediaLoadState {
            let cached = RemoteMediaStore.cachedEntry(media)
            var state = MarkdownMediaLoadState(source: media.source, cached: cached?.entry, freshness: cached?.freshness ?? .settled)
            let generation = state.generation
            switch state.work(.load) {
            case let .revalidate(stamp):
                if let changed = await RemoteMediaStore.revalidate(media, against: stamp) {
                    state.finish(changed.entry, startedAt: generation)
                } else {
                    state.confirmFresh(startedAt: generation)
                }
            case .load:
                state.finish(await RemoteMediaStore.load(media, trust: .local), startedAt: generation)
            case .none, .loadCached:
                break
            }
            #expect(state.work(.load) == .none)
            return state
        }
        func width(_ state: MarkdownMediaLoadState) -> CGFloat? {
            if case let .loaded(.image(image, _, _)) = state.phase(.load) { image.size.width } else { nil }
        }

        #expect(width(await mount()) == 10)
        #expect(width(await mount()) == 10)
        try large.write(to: file)
        #expect(width(await mount()) == 20)
        try Data("not an image".utf8).write(to: file)
        #expect(await mount().stateValue(.load) == "failed")
        try FileManager.default.removeItem(at: file)
        #expect(await mount().stateValue(.load) == "failed")
        try small.write(to: file)
        #expect(width(await mount()) == 10)
    }

    @MainActor
    @Test func anOlderResultNeverReplacesANewerOne() {
        var state = MarkdownMediaLoadState(source: "/tmp/a.png", cached: .failed, freshness: .local(nil))
        let started = state.generation
        state.finish(.video(URL(fileURLWithPath: "/tmp/new.mp4"), naturalSize: nil), startedAt: started)
        state.finish(.failed, startedAt: started)
        state.confirmFresh(startedAt: started)
        #expect(state.stateValue(.load) == "video")
        #expect(state.freshness == .settled)
    }

    @MainActor
    @Test func consentLoadsBlockedMedia() {
        var state = MarkdownMediaLoadState(source: "https://example.com/a.png", cached: nil)
        let decision = RemoteMediaPolicy.Decision.askFirst(host: "example.com")
        #expect(state.stateValue(decision) == "blocked")
        #expect(state.work(decision) == .loadCached)
        state.consent()
        #expect(state.work(decision) == .load(allowsLargeVideo: false))
    }

    // MARK: - Disk cache

    @Test func cachedExtensionComesFromTheBytes() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-sniff-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = directory.appending(path: "download")
        try #require(FakeRemoteMediaFetcher.png(width: 20, height: 20, label: "x")).write(to: png)
        #expect(RemoteMediaDiskCache.fileExtension(mimeType: "application/octet-stream", sniffing: png) == "png")
        #expect(RemoteMediaDiskCache.fileExtension(mimeType: "image/jpeg", sniffing: png) == "png")
        let script = directory.appending(path: "script")
        try Data("#!/bin/sh\necho hi".utf8).write(to: script)
        #expect(RemoteMediaDiskCache.fileExtension(mimeType: "image/png", sniffing: script) == nil)
        #expect(RemoteMediaDiskCache.fileExtension(mimeType: "video/mp4", sniffing: script) == "mp4")
        #expect(RemoteMediaDiskCache.fileExtension(mimeType: "video/webm", sniffing: script) == nil)
    }

    @Test func storeReplacesTheEntryAndRefusesUnknownExtensions() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-store-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try #require(URL(string: "https://github.com/user-attachments/assets/a"))
        func temporary(_ text: String) throws -> URL {
            let file = directory.appending(path: "tmp-\(UUID().uuidString)")
            try Data(text.utf8).write(to: file)
            return file
        }
        _ = try RemoteMediaDiskCache.store(try temporary("one"), for: url, fileExtension: "png", in: directory)
        let second = try RemoteMediaDiskCache.store(try temporary("two"), for: url, fileExtension: "gif", in: directory)
        let folder = second.deletingLastPathComponent()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["media.gif"])
        #expect(RemoteMediaDiskCache.cachedFile(for: url, in: directory)?.lastPathComponent == second.lastPathComponent)
        #expect(throws: RemoteMediaError.self) {
            try RemoteMediaDiskCache.store(try temporary("x"), for: url, fileExtension: "app", in: directory)
        }
    }

    @Test func evictionRemovesTheLeastRecentlyUsedFirst() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-evict-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        for (name, age) in [("old", 300.0), ("middle", 200.0), ("new", 100.0)] {
            let folder = directory.appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "media.png")
            try Data(count: 1000).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: file.path)
        }
        RemoteMediaDiskCache.evict(in: directory, limit: 2000, now: now.addingTimeInterval(RemoteMediaDiskCache.recentUse))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["middle", "new"])
    }

    @Test func evictionKeepsEntriesInUse() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-evict-use-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        for (name, age) in [("shown", 3600.0), ("recent", 60.0), ("stale", 1800.0)] {
            let folder = directory.appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "media.png")
            try Data(count: 1000).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: file.path)
        }
        RemoteMediaDiskCache.evict(in: directory, limit: 0, protected: ["shown"], now: now)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["shown", "recent"])
    }

    @Test func evictionSkipsAnEntryStoredBetweenItsScanAndItsDelete() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-evict-race-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try #require(URL(string: "https://github.com/user-attachments/assets/a"))
        func download(_ text: String) throws -> URL {
            let file = directory.appending(path: "download-\(UUID().uuidString)")
            try Data(text.utf8).write(to: file)
            return file
        }
        func age(_ file: URL) throws {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86400)], ofItemAtPath: file.path)
        }

        try age(try RemoteMediaDiskCache.store(try download("old"), for: url, fileExtension: "png", in: directory))
        var restored: URL?
        RemoteMediaDiskCache.evict(in: directory, limit: 0) { _ in
            restored = try? RemoteMediaDiskCache.store(try download("new"), for: url, fileExtension: "gif", in: directory)
        }
        let file = try #require(restored)
        #expect(try String(contentsOf: file, encoding: .utf8) == "new")

        try age(file)
        RemoteMediaDiskCache.evict(in: directory, limit: 0)
        #expect(RemoteMediaDiskCache.cachedFile(for: url, in: directory) == nil)
    }

    @MainActor
    @Test func mediaScenarioCoversEveryShape() {
        var kinds: [String] = []
        func walk(_ blocks: [MarkdownBlock]) {
            for block in blocks {
                switch block {
                case let .media(items): kinds += items.map { "\($0.kind)" }
                case let .details(_, inner, isOpen):
                    kinds.append(isOpen ? "details-open" : "details")
                    walk(inner)
                case let .table(_, _, rows) where rows.flatMap({ $0 }).contains { MarkdownHTML.mediaOnly($0) != nil }:
                    kinds.append("media-table")
                default: break
                }
            }
        }
        #expect(FakeGitHubScenario.named("media") != nil)
        walk(MarkdownBlock.parse(FakeGitHubScenario.mediaBody))
        #expect(Set(kinds).isSuperset(of: ["image", "video", "unknown", "media-table", "details", "details-open"]))
        #expect(FakeGitHubScenario.mediaBody.contains("-gif?") && FakeGitHubScenario.mediaBody.contains("-svg?"))
        #expect(kinds.filter { $0.hasPrefix("details") }.count >= 3)
    }

    // MARK: - Chat integration

    @MainActor
    @Test func markdownOutsideTheChatIsForgeTrustAndSelectable() {
        let environment = EnvironmentValues()
        #expect(environment.markdownSourceTrust == .forge)
        #expect(environment.markdownTextSelectable)
        #expect(ChatListItemEnvironment(chatFontSize: 13).sourceTrust == .local)
    }

    @Test func detailsSourceIgnoresTrailingWhitespaceAndIndentation() {
        let parsed = MarkdownBlock.parseWithSources("  <details><summary>S</summary>Body</details> Tail   ")
        #expect(parsed.first?.block == .details(summary: "S", blocks: [.paragraph("Body")], isOpen: false))
        #expect(parsed.first?.source == "  <details><summary>S</summary>Body</details>")
        let multiline = MarkdownBlock.parseWithSources("<details>  \n<summary>S</summary>  \nBody  \n</details> Tail  ")
        #expect(multiline.first?.source == "<details>  \n<summary>S</summary>  \nBody  \n</details>")
    }

    @Test func proseAroundMediaKeepsItsOwnTags() {
        let blocks = MarkdownBlock.parse(#"See <a href="https://e.com/d">the docs</a> and H<sub>2</sub>O:<br><img src="https://example.com/a.png">"#)
        #expect(blocks == [
            .paragraph(#"See <a href="https://e.com/d">the docs</a> and H<sub>2</sub>O:"#),
            .media([Self.image("https://example.com/a.png")]),
        ])
    }

    @Test func mediaOnlyAnswersTheSameTwice() {
        let cell = #"<img src="https://example.com/a.png">"#
        #expect(MarkdownHTML.mediaOnly(cell) == [Self.image("https://example.com/a.png")])
        #expect(MarkdownHTML.mediaOnly(cell) == [Self.image("https://example.com/a.png")])
        #expect(MarkdownHTML.mediaOnly("plain") == nil)
        #expect(MarkdownHTML.mediaOnly("plain") == nil)
    }

    @MainActor
    @Test func detailsRevealAndSelectOnlyTheSummary() {
        let block = MarkdownBlock.details(summary: "Logs", blocks: [.paragraph("A long body")], isOpen: true)
        #expect(ChatReveal.length(of: block) == 4)
        let piece = ChatPiece(id: "p", messageID: "m", role: .assistant, content: .markdown(block, index: 0), wash: .none)
        #expect(ChatSelectableText.fragments(of: piece).map(\.length) == [4])
    }

    @MainActor
    @Test func mediaRevealsAndSelectsNothing() {
        let block = MarkdownBlock.media([Self.image("https://example.com/a.png")])
        #expect(ChatReveal.length(of: block) == 0)
        let piece = ChatPiece(id: "p", messageID: "m", role: .assistant, content: .markdown(block, index: 0), wash: .none)
        #expect(ChatSelectableText.fragments(of: piece).isEmpty)
    }

    @MainActor
    @Test func mediaTableCellsRevealAsEmpty() {
        let cells = ChatReveal.tableCells(header: ["Before", "After"], rows: [[#"<img src="https://example.com/a.png">"#, "text"]])
        #expect(cells == ["Before", "After", "", "text"])
    }

    @MainActor
    @Test func sourceWritesMediaAndDetailsBack() {
        #expect(MarkdownSource.markdown(of: .media([Self.image("https://e.com/a.png", alt: "A")])) == "![A](https://e.com/a.png)")
        #expect(MarkdownSource.markdown(of: .media([Self.image("https://e.com/a.png", alt: "A", height: 300)]))
            == #"<img alt="A" src="https://e.com/a.png" height="300" />"#)
        var linked = Self.image("https://e.com/a.png", alt: "A")
        linked.link = "https://e.com/full"
        #expect(MarkdownSource.markdown(of: .media([linked])) == "[![A](https://e.com/a.png)](https://e.com/full)")
        let quoted = Self.image(#"https://e.com/a.png?q="x"&y=1"#, alt: #"A "quote" <b>"#, height: 10)
        let written = MarkdownSource.markdown(of: .media([quoted]))
        #expect(written == #"<img alt="A &quot;quote&quot; &lt;b&gt;" src="https://e.com/a.png?q=&quot;x&quot;&amp;y=1" height="10" />"#)
        #expect(MarkdownBlock.parse(written) == [.media([quoted])])
        let tagged = MarkdownMedia(source: "https://e.com/stream", kind: .video)
        #expect(MarkdownSource.markdown(of: .media([tagged])) == #"<video src="https://e.com/stream"></video>"#)
        #expect(MarkdownBlock.parse(MarkdownSource.markdown(of: .media([tagged]))) == [.media([tagged])])
        let bare = MarkdownMedia(source: "https://e.com/a.mp4", kind: .video)
        #expect(MarkdownSource.markdown(of: .media([bare])) == "https://e.com/a.mp4")
        let details = MarkdownBlock.details(summary: "S", blocks: [.paragraph("Body")], isOpen: true)
        #expect(MarkdownSource.markdown(of: details) == "<details open>\n<summary>S</summary>\n\nBody\n</details>")
        #expect(MarkdownBlock.parse(MarkdownSource.markdown(of: details)) == [details])
    }
}
