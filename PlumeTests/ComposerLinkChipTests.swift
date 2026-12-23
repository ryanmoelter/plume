import AppKit
import SwiftUI
import Testing
@testable import Plume

/// A link in the draft to something the sent chat shows as a chip becomes
/// one once its title is known, and an artifact right away.
@MainActor
struct ComposerLinkChipTests {
    private let palette = ReferenceChipPalette(
        colors: Palette(colorScheme: .dark, definitions: nil),
        colorScheme: .dark,
        linearStrategy: .themePalette
    )
    private let issueURL = "https://linear.app/p/issue/PLUME-1/add-chips"
    private let pullURL = "https://github.com/o/r/pull/7"
    private let artifactURL = "https://claude.ai/code/artifact/abc-123"
    private let titles: [ReferenceTarget: String] = [
        .linear(identifier: "PLUME-1"): "Add chips",
        .pullRequest(owner: "o", repo: "r", number: 7): "Fix layout",
        .file(path: "/repo/Notes.md"): "Notes.md",
    ]

    private func chips(_ text: String, caret: Int = 0, titled: Bool = true) -> [ComposerReferenceChip] {
        var parser = ComposerLink.Parser()
        let markup = MentionMarkup.whole(text)
        let links = ComposerLink.outsideCode(parser.links(in: text, base: URL(fileURLWithPath: "/repo", isDirectory: true)), markup: markup)
        return ComposerReferenceChip.chips(
            for: links,
            excluding: MentionReference.references(in: text, markup: markup),
            caret: NSRange(location: caret, length: 0),
            palette: palette,
            title: { titled ? titles[$0] : nil },
            icon: { _ in nil }
        )
    }

    private func linked(_ text: String) -> [String] {
        chips(text).map { (text as NSString).substring(with: $0.range) }
    }

    @Test func bareLinksShowTheirTitles() {
        let text = "See \(issueURL) and \(pullURL) and \(artifactURL) now"
        #expect(linked(text) == [issueURL, pullURL, artifactURL])
        #expect(chips(text).map(\.title) == ["Add chips", "Fix layout", "claude.ai/code/artifact/abc-123"])
    }

    @Test func aLinkWithNoTitleYetStaysText() {
        #expect(chips("\(issueURL) \(pullURL) [n](Notes.md)", titled: false).isEmpty)
    }

    @Test func anArtifactShowsTheAuthorsLabel() {
        #expect(chips("[The plan](\(artifactURL))", titled: false).map(\.title) == ["The plan"])
    }

    @Test func aTitleReplacesTheAuthorsLabel() {
        let text = "[this](\(issueURL)) [that](\(pullURL)) [notes](Notes.md)"
        #expect(chips(text).map(\.title) == ["Add chips", "Fix layout", "Notes.md"])
        #expect(chips(text).first?.range == NSRange(location: 0, length: ("[this](\(issueURL))" as NSString).length))
    }

    @Test func otherLinksAndImagesAreLeftAlone() {
        #expect(chips("https://example.com [x](https://example.com) ![shot](\(artifactURL))").isEmpty)
    }

    @Test(arguments: [("", "."), ("", ","), ("(", ")"), ("(", ").")])
    func punctuationAroundABareLinkIsNotPartOfIt(_ before: String, _ after: String) {
        #expect(linked("see \(before)\(issueURL)\(after)") == [issueURL])
    }

    @Test func linksInCodeStayText() {
        #expect(chips("`\(issueURL)`").isEmpty)
        #expect(chips("```\n\(issueURL)\n[a](\(artifactURL))\n```").isEmpty)
        #expect(linked("```\na ` backtick\n```\n\(issueURL) `x`") == [issueURL])
    }

    @Test func aLinkTheCaretIsInOrJustAfterStaysText() {
        let text = "\(issueURL) next"
        let end = (issueURL as NSString).length
        #expect(chips(text, caret: 5).isEmpty)
        #expect(chips(text, caret: end).isEmpty)
        #expect(chips(text, caret: end + 1).count == 1)
        #expect(chips(text, caret: 0).count == 1)
    }

    @Test func aLinkOverlappingAReferenceStaysText() {
        let text = "see \(artifactURL)"
        let overlapping = MentionReference(range: NSRange(location: 10, length: 3), kind: .pullRequest(number: 1))
        var parser = ComposerLink.Parser()
        let chips = ComposerReferenceChip.chips(
            for: parser.links(in: text, base: nil),
            excluding: [overlapping],
            caret: NSRange(location: 0, length: 0),
            palette: palette,
            title: { _ in nil },
            icon: { _ in nil }
        )
        #expect(chips.isEmpty)
    }

    @Test func aReparseMovesAnUnchangedLinesLinks() {
        var parser = ComposerLink.Parser()
        _ = parser.links(in: issueURL, base: nil)
        #expect(parser.links(in: "a\n\(issueURL)", base: nil).map(\.range.location) == [2])
    }

    @Test func aLongLinkUnderATitleTakesNoRoom() throws {
        let metrics = ComposerMarkdownMetrics(fontSize: 13)
        func width(_ url: String) throws -> CGFloat {
            let text = "\(url) x"
            let chips = chips(text, caret: (text as NSString).length)
            let view = ComposerNSTextView()
            view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            view.string = text
            MarkdownComposerStyler.style(view.textStorage!, text: text, fontSize: metrics.fontSize, references: chips)
            view.markdownMetrics = metrics
            view.referenceChips = chips
            view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
            let chip = try #require(ComposerDecorations.rects(in: view, metrics: metrics).referenceChips.first)
            #expect(chip.rects.count == 1)
            return try #require(chip.rects.first).width
        }
        let long = issueURL + "?" + String(repeating: "q=abcdefgh&", count: 80)
        #expect(abs(try width(long) - width(issueURL)) < 5)
    }

    @Test func anArtifactShowsTheConversationsTitleOverTheLabel() {
        var parser = ComposerLink.Parser()
        let chips = ComposerReferenceChip.chips(
            for: parser.links(in: "[mine](\(artifactURL))", base: nil),
            caret: NSRange(location: 0, length: 0),
            palette: palette,
            artifactTitle: { $0 == "abc-123" ? "Release plan" : nil },
            title: { _ in nil },
            icon: { _ in nil }
        )
        #expect(chips.map(\.title) == ["Release plan"])
    }

    @Test func anArtifactsTooltipNamesItsURL() {
        let toolTip = chips("[The plan](\(artifactURL))").first?.toolTip
        #expect(toolTip?.knownText == "The plan\n\(artifactURL)")
    }

    // MARK: - Lookups

    /// What the fake store's lookups answer, and its clock.
    private final class Fake: @unchecked Sendable {
        var now = Date()
        var fileExists = false
        var pullState = PullRequestState.open
        var askedPulls: [Int] = []
    }

    private func composer(_ fake: Fake) -> (MarkdownComposerTextView.Coordinator, ComposerNSTextView, ReferenceChipStore) {
        let store = ReferenceChipStore(dependencies: .init(
            linearIssue: { _ in nil },
            wantLinear: { _, _ in },
            pullRequests: { keys in
                fake.askedPulls += keys.map(\.number)
                return Dictionary(uniqueKeysWithValues: keys.map {
                    ($0, .found(.init(number: $0.number, title: "Fix layout", state: fake.pullState, isDraft: false)))
                })
            },
            fileKinds: { paths in fake.fileExists ? Dictionary(uniqueKeysWithValues: paths.map { ($0, false) }) : [:] },
            sleep: { _ in },
            now: { fake.now }
        ))
        let coordinator = MarkdownComposerTextView.Coordinator(
            text: .constant(""),
            isFocused: .constant(false),
            onSend: {},
            placeholder: "",
            onTextChange: { _ in }
        )
        coordinator.linkSource.store = store
        coordinator.linkSource.now = { fake.now }
        coordinator.referenceResolver = ComposerReferenceResolver(tabID: UUID(), directory: "/repo")
        coordinator.referencePalette = palette
        coordinator.referenceLookupDelay = .zero
        let view = ComposerNSTextView()
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        coordinator.textView = view
        return (coordinator, view, store)
    }

    @Test func aTitleArrivingLaterChipsTheLink() async {
        let fake = Fake()
        fake.fileExists = true
        let (coordinator, view, _) = composer(fake)

        coordinator.apply(text: "[notes](Notes.md) now", fontSize: 13, to: view, caret: 21)
        #expect(view.referenceChips.isEmpty)
        await coordinator.linkSource.settled()

        #expect(view.referenceChips.map(\.title) == ["Notes.md"])
    }

    @Test func aFailedLookupIsAskedAgainOnceDue() async {
        let fake = Fake()
        let (coordinator, view, _) = composer(fake)
        func type() async {
            coordinator.apply(text: "[notes](Notes.md) now", fontSize: 13, to: view, caret: 21)
            await coordinator.linkSource.settled()
        }
        await type()
        fake.fileExists = true
        await type()
        #expect(view.referenceChips.isEmpty)

        fake.now += ReferenceChipStore.retryInterval
        await type()

        #expect(view.referenceChips.map(\.title) == ["Notes.md"])
    }

    @Test func aLinkStillBeingTypedIsNotLookedUp() async {
        let fake = Fake()
        let (coordinator, view, _) = composer(fake)
        coordinator.apply(text: pullURL, fontSize: 13, to: view, caret: (pullURL as NSString).length)
        await coordinator.linkSource.settled()
        #expect(fake.askedPulls.isEmpty)

        coordinator.apply(text: pullURL, fontSize: 13, to: view, caret: 0)
        await coordinator.linkSource.settled()

        #expect(fake.askedPulls == [7])
    }

    @Test func anIconChangingUnderTheSameTitleRedraws() async {
        let fake = Fake()
        let (coordinator, view, store) = composer(fake)
        coordinator.apply(text: "\(pullURL) now", fontSize: 13, to: view, caret: 0)
        await coordinator.linkSource.settled()
        let open = view.referenceChips.first?.glyph

        fake.pullState = .merged
        fake.now += PullRequestLinkSource.openLifetime
        store.lookUpDetail(of: .pullRequest(owner: "o", repo: "r", number: 7))
        await coordinator.linkSource.settled()

        #expect(open != nil)
        #expect(view.referenceChips.first?.glyph != open)
    }
}
