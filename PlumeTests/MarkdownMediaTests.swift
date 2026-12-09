import AppKit
import Foundation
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
        #expect(blocks == [.media([Self.image("https://example.com/badge.svg", alt: "Build")])])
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

    @Test func strayClosingTagIsHidden() {
        #expect(MarkdownBlock.parse("Text\n</details>") == [.paragraph("Text")])
    }

    // MARK: - Sizes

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
        "https://github.com/user-attachments/files/123/log.txt",
        "https://GitHub.com/user-attachments/assets/abc",
        "https://github.com/acme/widgets/assets/12345/abc",
    ])
    func tokenGoesToGitHubAttachments(_ url: String) {
        #expect(RemoteMediaAuth.authorizes(URL(string: url)))
    }

    @Test(arguments: [
        "http://github.com/user-attachments/assets/abc",
        "https://github.com.evil.com/user-attachments/assets/abc",
        "https://evil.com/github.com/user-attachments/assets/abc",
        "https://api.github.com/user-attachments/assets/abc",
        "https://raw.githubusercontent.com/acme/widgets/main/a.png",
        "https://github.com/acme/widgets/blob/main/a.png",
        "https://github.com:8443/user-attachments/assets/abc",
        "https://user:pass@github.com/user-attachments/assets/abc",
        "https://github-production-user-asset-6210df.s3.amazonaws.com/1/abc.png",
        "file:///github.com/user-attachments/assets/abc",
    ])
    func tokenStaysHome(_ url: String) {
        #expect(!RemoteMediaAuth.authorizes(URL(string: url)))
    }

    @Test func redirectToStorageDropsTheToken() throws {
        var request = URLRequest(url: try #require(URL(string: "https://github-production-user-asset-6210df.s3.amazonaws.com/1/a.png")))
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let redirected = try #require(RemoteMediaAuth.redirected(request))
        #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func redirectWithinAttachmentsKeepsTheToken() throws {
        var request = URLRequest(url: try #require(URL(string: "https://github.com/user-attachments/assets/b")))
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        #expect(RemoteMediaAuth.redirected(request)?.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    @Test func redirectOffHTTPIsRefused() throws {
        let request = URLRequest(url: try #require(URL(string: "file:///etc/passwd")))
        #expect(RemoteMediaAuth.redirected(request) == nil)
    }

    @Test func locationsRefuseOtherSchemes() {
        #expect(RemoteMediaLocation("https://example.com/a.png") == .remote(URL(string: "https://example.com/a.png")!))
        #expect(RemoteMediaLocation("/tmp/a.png") == .file(URL(fileURLWithPath: "/tmp/a.png")))
        #expect(RemoteMediaLocation("javascript:alert(1)") == nil)
        #expect(RemoteMediaLocation("data:image/png;base64,AAAA") == nil)
        #expect(RemoteMediaLocation("images/a.png") == nil)
    }

    // MARK: - Fake fetcher

    @Test func fakeFetcherDrawsImagesAndVideosAndFails() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-fake-media-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetcher = FakeRemoteMediaFetcher(directory: directory)
        let assets = "https://github.com/user-attachments/assets"

        let image = await RemoteMediaStore.resolve(MarkdownMedia(source: "\(assets)/shot?w=400&h=200", kind: .unknown), fetcher: fetcher)
        guard case let .image(drawn, file) = image else {
            Issue.record("expected an image, got \(image)")
            return
        }
        #expect(drawn.size == CGSize(width: 200, height: 100))
        #expect(FileManager.default.fileExists(atPath: file.path))

        let video = await RemoteMediaStore.resolve(MarkdownMedia(source: "\(assets)/flow-video?w=320&h=180", kind: .unknown), fetcher: fetcher)
        guard case let .video(_, size) = video else {
            Issue.record("expected a video, got \(video)")
            return
        }
        #expect(size == CGSize(width: 160, height: 90))

        let missing = await RemoteMediaStore.resolve(MarkdownMedia(source: "\(assets)/missing-shot", kind: .image), fetcher: fetcher)
        guard case .failed = missing else {
            Issue.record("expected a failure, got \(missing)")
            return
        }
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
        #expect(kinds.filter { $0.hasPrefix("details") }.count >= 3)
    }

    // MARK: - Chat integration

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
        let details = MarkdownBlock.details(summary: "S", blocks: [.paragraph("Body")], isOpen: true)
        #expect(MarkdownSource.markdown(of: details) == "<details open>\n<summary>S</summary>\n\nBody\n</details>")
        #expect(MarkdownBlock.parse(MarkdownSource.markdown(of: details)) == [details])
    }
}
