import Testing
import Foundation
import AppKit
import SwiftUI
@testable import Plume

/// Covers how a clicked link's URL resolves to something openable. The agent
/// writes file citations as bare paths, which arrive with no scheme at all,
/// so most of these are about the scheme-less cases.
@MainActor
struct ChatLinkOpenerTests {
    /// A directory with a file in it, to resolve paths against.
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "hello".write(
            to: directory.appendingPathComponent("Notes.md"),
            atomically: true,
            encoding: .utf8
        )
        return directory
    }

    @Test func aWebLinkOpensAsIs() {
        let url = URL(string: "https://example.com/a")!
        #expect(ChatLinkOpener.target(for: url, relativeTo: nil) == .web(url))
    }

    @Test func mailtoOpens() {
        let url = URL(string: "mailto:someone@example.com")!
        #expect(ChatLinkOpener.target(for: url, relativeTo: nil) == .web(url))
    }

    /// Chat content is model output, so an executable scheme never reaches
    /// the system.
    @Test func anUnsupportedSchemeIsRefused() {
        let url = URL(string: "javascript:alert(1)")!
        #expect(ChatLinkOpener.target(for: url, relativeTo: nil) == .unopenable)
    }

    @Test func aRelativePathResolvesAgainstTheDirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = URL(string: "Notes.md")!
        let expected = directory.appendingPathComponent("Notes.md").standardizedFileURL
        #expect(ChatLinkOpener.target(for: url, relativeTo: directory) == .file(expected))
    }

    @Test func anAbsolutePathResolvesWithoutADirectory() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let path = directory.appendingPathComponent("Notes.md").path
        let url = URL(string: path)!
        #expect(url.scheme == nil)
        let expected = URL(fileURLWithPath: path).standardizedFileURL
        #expect(ChatLinkOpener.target(for: url, relativeTo: nil) == .file(expected))
    }

    /// `Foo.swift#L42` is how a citation carries a line number.
    @Test func aLineFragmentIsStrippedFromAPath() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = URL(string: "Notes.md#L42")!
        let expected = directory.appendingPathComponent("Notes.md").standardizedFileURL
        #expect(ChatLinkOpener.target(for: url, relativeTo: directory) == .file(expected))
    }

    @Test func aPathThatDoesNotExistIsUnopenable() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = URL(string: "Missing.md")!
        #expect(ChatLinkOpener.target(for: url, relativeTo: directory) == .unopenable)
    }

    /// Without a base there is nothing to resolve against, and guessing a
    /// directory would open the wrong file.
    @Test func aRelativePathWithNoDirectoryIsUnopenable() {
        let url = URL(string: "Plume/UI/Chat/MarkdownView.swift")!
        #expect(ChatLinkOpener.target(for: url, relativeTo: nil) == .unopenable)
    }

    @Test func aFileURLPointingNowhereIsUnopenable() {
        let url = URL(fileURLWithPath: "/definitely/not/here-\(UUID().uuidString).md")
        #expect(ChatLinkOpener.target(for: url, relativeTo: nil) == .unopenable)
    }

    @Test func aFileURLThatExistsOpens() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("Notes.md")
        #expect(ChatLinkOpener.target(for: url, relativeTo: nil) == .file(url.standardizedFileURL))
    }

    /// The parse these targets come from, so the suite covers the real input
    /// rather than hand-built URLs.
    @Test func markdownGivesAScheme_lessURLForAPathCitation() {
        let parsed = try? AttributedString(
            markdown: "See [Notes.md](docs/Notes.md) for more.",
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
        let link = parsed?.runs.compactMap(\.link).first
        #expect(link?.scheme == nil)
        #expect(link?.absoluteString == "docs/Notes.md")
    }

    /// A mention of a path with a space is written as a `<…>` target, which
    /// the parse hands over percent-encoded.
    @Test func anAngleBracketTargetWithASpaceResolves() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "My Notes.md"
        try "hello".write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)

        let parsed = try AttributedString(
            markdown: "See [\(name)](<\(name)>).",
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
        let link = try #require(parsed.runs.compactMap(\.link).first)
        let expected = directory.appendingPathComponent(name).standardizedFileURL
        #expect(ChatLinkOpener.target(for: link, relativeTo: directory) == .file(expected))
    }

    @Test func documentOpenRequiresAnExistingNonExecutableDocument() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let html = directory.appendingPathComponent("report.html")
        try "<h1>Report</h1>".write(to: html, atomically: true, encoding: .utf8)
        #expect(ChatLinkOpener.documentURL(for: URL(string: "report.html")!, relativeTo: directory) == html)
        #expect(ChatLinkOpener.target(for: html, relativeTo: nil) == .file(html))
        #expect(ChatLinkOpener.documentURL(for: directory.appendingPathComponent("missing.pdf"), relativeTo: nil) == nil)
        #expect(ChatLinkOpener.documentURL(for: URL(string: "https://example.com/report.html")!, relativeTo: directory) == nil)
        #expect(ChatLinkOpener.documentURL(for: directory, relativeTo: nil) == nil)
        let script = directory.appendingPathComponent("run.sh")
        try "echo hello".write(to: script, atomically: true, encoding: .utf8)
        #expect(ChatLinkOpener.documentURL(for: script, relativeTo: nil) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: html.path)
        #expect(ChatLinkOpener.documentURL(for: html, relativeTo: nil) == nil)
        let disguised = directory.appendingPathComponent("disguised.pdf")
        try FileManager.default.createSymbolicLink(at: disguised, withDestinationURL: script)
        #expect(ChatLinkOpener.documentURL(for: disguised, relativeTo: nil) == nil)
    }

    @Test func fileContextMenuKeepsCopyAndOffersTheFile() {
        let view = ChatListDocumentView()
        #expect(view.selectionMenu().items.map(\.title) == ["Copy", "Copy as Plain Text"])
        let file = URL(fileURLWithPath: "/tmp/report.html")
        let menu = view.selectionMenu(file: .init(url: file, document: file))
        #expect(menu.items.map(\.title) == ["Copy", "Copy as Plain Text", "", "Open in Default App", "Reveal in Finder"])
        #expect(menu.items.suffix(2).allSatisfy { $0.isEnabled })
        let source = view.selectionMenu(file: .init(url: file, document: nil))
        #expect(source.items.map(\.title) == ["Copy", "Copy as Plain Text", "", "Reveal in Finder"])
    }

    @Test func anyExistingFileLinkCanBeRevealedFromTheChatsFolder() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("plume-reveal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("main.swift")
        try Data("x".utf8).write(to: source)

        func linked(_ link: String) -> ChatLinkOpener.LinkedFile? {
            ChatLinkOpener.linkedFile(for: URL(string: link)!, relativeTo: directory)
        }
        #expect(linked("main.swift#L3")?.url == source.standardizedFileURL)
        #expect(linked("main.swift")?.document == nil)
        #expect(linked("missing.swift") == nil)
        #expect(linked("https://example.com/main.swift") == nil)
    }

    @Test func aContextMenuIsDroppedOnceItsClickIsStale() {
        func wanted(latestMouseDown: TimeInterval, isInClickedWindow: Bool = true) -> Bool {
            FileLinkMenu.isStillWanted(clickedAt: 5, latestMouseDown: latestMouseDown, isInClickedWindow: isInClickedWindow)
        }
        #expect(wanted(latestMouseDown: 0))
        #expect(wanted(latestMouseDown: 5))
        #expect(!wanted(latestMouseDown: 6))
        #expect(!wanted(latestMouseDown: 0, isInClickedWindow: false))
    }

    @Test func aDiskCheckIsGivenUpAfterItsLimit() async {
        let release = DispatchSemaphore(value: 0)
        let stuck = await FileLinkMenu.value(within: .milliseconds(20)) { release.wait(); return 1 }
        release.signal()
        #expect(stuck == nil)
        #expect(await FileLinkMenu.value(within: .seconds(30)) { 2 } == 2)
    }

    @Test func fileLinksAreFoundByTheOffsetsTheyCover() throws {
        let text = try AttributedString(markdown: "é 😀 [a](main.swift) [w](https://example.com) [b](/tmp/x)")
        let spans = FileLinkSpan.spans(in: text, relativeTo: URL(fileURLWithPath: "/tmp"), trust: .local)
        #expect(spans.map(\.url.relativeString) == ["main.swift", "/tmp/x"])
        #expect(spans.first?.range == 5..<6)
    }

    @Test func eachParagraphsFileLinkCoversItsOwnLine() throws {
        let text = try AttributedString(
            markdown: "See [a](a.swift)\nand [b](b.swift)",
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
        let spans = FileLinkSpan.spans(in: text, relativeTo: URL(fileURLWithPath: "/tmp"), trust: .local)
        let recorder = LayoutRecorder()
        let renderer = ImageRenderer(content: Text(text).textRenderer(recorder).frame(width: 400))
        _ = renderer.cgImage
        let layout = try #require(recorder.box.layout)
        #expect(layout.count == 2)

        let regions = FileLinkSpan.regions(of: spans, in: layout, text: String(text.characters))
        for (name, line) in zip(["a.swift", "b.swift"], layout) {
            let found = regions.filter { $0.url.relativeString == name }
            // One glyph, the link's one letter, on the link's own line.
            #expect(found.count == 1)
            let lineRect = line.typographicBounds.rect
            #expect(found.allSatisfy { lineRect.minY <= $0.rect.midY && $0.rect.midY <= lineRect.maxY })
            #expect(found.allSatisfy { $0.rect.minX > lineRect.minX })
        }
    }

    @Test func forgeTextOffersNoFileMenu() throws {
        let text = try AttributedString(markdown: "[a](file:///etc/hosts) [b](main.swift)")
        let base = URL(fileURLWithPath: "/tmp")
        #expect(FileLinkSpan.spans(in: text, relativeTo: base, trust: .forge).isEmpty)
        #expect(FileLinkSpan.spans(in: text, relativeTo: base, trust: .local).count == 2)
    }

    @Test func aLinkMenuOutsideTheTranscriptHasNoFocusDependentItem() {
        let url = URL(fileURLWithPath: "/tmp/notes.md")
        let items = FileLinkMenu.menu(for: .init(url: url, document: url), link: url).items
        #expect(items.map(\.title) == ["Open in Default App", "Reveal in Finder"])
        #expect(items.allSatisfy { $0.target != nil })
    }

    @Test func aMissingFilesLinkCanStillBeCopied() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let link = try #require(URL(string: "notes/gone.png"))
        let menu = FileLinkMenu.menu(for: nil, link: link, pasteboard: pasteboard)

        #expect(menu.items.map(\.title) == ["Copy Link"])
        menu.performActionForItem(at: 0)
        #expect(pasteboard.string(forType: .string) == "notes/gone.png")
    }

    @Test func aWrappedLinkIsFoundOnEachOfItsLines() throws {
        let (regions, lines) = try linkRegions("Go [one two three four five six seven eight](a.swift) now", width: 90)
        let covered = lines.filter { line in regions.contains { line.minY <= $0.rect.midY && $0.rect.midY <= line.maxY } }
        #expect(covered.count > 1)
    }

    @Test func aLinkAfterAnEmptyParagraphIsOnItsOwnLine() throws {
        let (regions, lines) = try linkRegions("Above\n\n[b](b.swift) after", width: 400)
        let line = try #require(lines.count == 3 ? lines.last : nil)
        let region = try #require(regions.count == 1 ? regions.first : nil)
        #expect(line.minY <= region.rect.midY && region.rect.midY <= line.maxY)
        #expect(region.rect.minX <= line.minX + 1)
    }

    /// SwiftUI has to publish a selectable `Text`'s layout for the menu to
    /// have anywhere to sit, as in a side answer.
    @Test func aSelectableAnswersFileLinkGetsAHitArea() async throws {
        let answer = MarkdownView("See [a](a.swift).", isAgentVoice: true)
            .textSelection(.enabled)
            .environment(\.markdownSourceTrust, .local)
            .environment(\.chatLinkDirectory, URL(fileURLWithPath: "/tmp"))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: answer)

        var regions: [FileLinkRegion] = []
        for _ in 0..<200 where regions.isEmpty {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            regions = hitViews(in: window.contentView).flatMap(\.regions)
        }
        #expect(regions.map(\.url.relativeString) == ["a.swift"])
    }

    private func hitViews(in view: NSView?) -> [FileLinkHitArea.HitView] {
        guard let view else { return [] }
        return ((view as? FileLinkHitArea.HitView).map { [$0] } ?? []) + view.subviews.flatMap(hitViews)
    }

    private func linkRegions(_ markdown: String, width: CGFloat) throws -> ([FileLinkRegion], [CGRect]) {
        let text = try AttributedString(
            markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
        let spans = FileLinkSpan.spans(in: text, relativeTo: URL(fileURLWithPath: "/tmp"), trust: .local)
        let recorder = LayoutRecorder()
        let renderer = ImageRenderer(content: Text(text).textRenderer(recorder).frame(width: width))
        _ = renderer.cgImage
        let layout = try #require(recorder.box.layout)
        let regions = FileLinkSpan.regions(of: spans, in: layout, text: String(text.characters))
        return (regions, layout.map(\.typographicBounds.rect))
    }

    @Test func aSwallowedClickStillMakesAnEarlierOneStale() throws {
        let later = FileLinkMenu.latestMouseDown + 100
        FileLinkMenu.noteMouseDown(try mouseEvent(.leftMouseDown, at: later))
        #expect(!FileLinkMenu.isStillWanted(
            clickedAt: later - 1, latestMouseDown: FileLinkMenu.latestMouseDown, isInClickedWindow: true
        ))
    }

    @Test func onlyAMouseClickCountsAsAControlClick() throws {
        #expect(try mouseEvent(.leftMouseDown, modifiers: .control).isControlClick)
        #expect(try mouseEvent(.leftMouseUp, modifiers: .control).isControlClick)
        #expect(try !mouseEvent(.leftMouseUp).isControlClick)
        let flags = try #require(NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: [.control, .option], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 59
        ))
        #expect(!flags.isControlClick)
    }

    private func mouseEvent(
        _ type: NSEvent.EventType, at timestamp: TimeInterval = 0, modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: timestamp,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
    }

    @Test func revealingAMissingFileShowsItsNearestFolder() {
        let folder = FileManager.default.temporaryDirectory.standardizedFileURL
        let missing = folder.appendingPathComponent("plume-\(UUID().uuidString)/gone.png")
        #expect(ChatLinkOpener.revealTarget(for: missing).path == folder.path)
        #expect(ChatLinkOpener.revealTarget(for: folder).path == folder.path)
    }
}

private final class LayoutBox {
    var layout: Text.Layout?
}

@MainActor
private struct LayoutRecorder: @MainActor TextRenderer {
    let box = LayoutBox()

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        box.layout = layout
    }
}
