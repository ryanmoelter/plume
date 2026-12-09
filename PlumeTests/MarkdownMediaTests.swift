import AppKit
import ImageIO
import UniformTypeIdentifiers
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
    ])
    func tokenStaysHome(_ url: String) {
        #expect(!RemoteMediaPolicy.authorizes(URL(string: url)))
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
        ("http://avatars.githubusercontent.com/u/1", "avatars.githubusercontent.com"),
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
        #expect(!RemoteMediaLimits.exceeds(mimeType: "image/png", expected: -1, received: 50 << 20))
        #expect(RemoteMediaLimits.exceeds(mimeType: "image/png", expected: -1, received: (50 << 20) + 1))
        #expect(RemoteMediaLimits.exceeds(mimeType: "image/png", expected: 60 << 20, received: 0))
        #expect(!RemoteMediaLimits.exceeds(mimeType: "video/mp4", expected: 400 << 20, received: 400 << 20))
        #expect(RemoteMediaLimits.exceeds(mimeType: "video/mp4", expected: -1, received: (500 << 20) + 1))
        #expect(RemoteMediaLimits.exceeds(mimeType: nil, expected: 51 << 20, received: 0))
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
        RemoteMediaDiskCache.evict(in: directory, limit: 2000)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["middle", "new"])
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
