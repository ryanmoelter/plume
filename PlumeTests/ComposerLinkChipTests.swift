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

    private func chips(
        _ text: String,
        caret: Int = 0,
        titled: Bool = true,
        failed: Bool = false,
        teamKeys: Set<String> = []
    ) -> [ComposerReferenceChip] {
        var parser = ComposerLink.Parser()
        let markup = MentionMarkup.whole(text)
        let base = URL(fileURLWithPath: "/repo", isDirectory: true)
        let links = ComposerLink.outsideCode(parser.links(in: text, base: base, teamKeys: teamKeys), markup: markup)
        return ComposerReferenceChip.chips(
            for: links,
            excluding: MentionReference.references(in: text, markup: markup),
            caret: NSRange(location: caret, length: 0),
            palette: palette,
            title: { titled ? titles[$0] : nil },
            hasNoResult: { _ in failed },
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

    @Test func aPendingLinkShowsItsOwnText() {
        let text = "\(issueURL) <\(pullURL)> [the   notes](Notes.md) PLUME-2"
        let pending = chips(text, titled: false, teamKeys: ["PLUME"])
        #expect(pending.map(\.title) == [issueURL, pullURL, "the notes", "PLUME-2"])
        #expect(pending.map(\.glyph) == [
            .symbol("circle.dashed"), .symbol("arrow.triangle.pull"), .symbol("doc"), .symbol("circle.dashed"),
        ])
    }

    @Test func aPendingIssuesTooltipNamesItOnce() throws {
        let toolTip = try #require(chips("PLUME-2", titled: false, teamKeys: ["PLUME"]).first?.toolTip)
        #expect(toolTip.title == nil)
    }

    @Test func aLinkWhoseLookupFailedStaysText() {
        let text = "\(issueURL) \(pullURL) [n](Notes.md) PLUME-2"
        #expect(chips(text, titled: false, failed: true, teamKeys: ["PLUME"]).isEmpty)
    }

    // MARK: - Bare issue IDs

    @Test func aBareIDWithAKnownTeamKeyIsAChip() {
        let text = "Fix PLUME-1 and OTHER-2"
        let found = chips(text, teamKeys: ["PLUME"])
        #expect(found.map(\.range) == [NSRange(location: 4, length: 7)])
        #expect(found.map(\.title) == ["Add chips"])
    }

    @Test func aBareIDNeedsTeamKeys() {
        #expect(chips("Fix PLUME-1 now").isEmpty)
    }

    @Test(arguments: ["`PLUME-1`", "```\nPLUME-1\n```", "[PLUME-1](https://example.com)", "https://example.com/PLUME-1"])
    func aBareIDInCodeOrALinkIsLeftAlone(_ text: String) {
        #expect(chips(text, teamKeys: ["PLUME"]).isEmpty)
    }

    @Test func aBareIDUnderAReferenceIsLeftToIt() {
        #expect(chips("see @PLUME-1 now", teamKeys: ["PLUME"]).isEmpty)
    }

    @Test func aBareIDTheCaretIsInStaysText() {
        #expect(chips("PLUME-1 next", caret: 7, teamKeys: ["PLUME"]).isEmpty)
    }

    @Test func turningBareIDsOffStopsChippingThemInDraftsAndMessages() {
        let settings = AppSettings(defaults: ScratchDefaults.make(suiteName: "ComposerLinkChipTests-\(UUID().uuidString)")!)
        #expect(settings.bareIssueTeamKeys(["PLUME"]) == ["PLUME"])
        settings.showsBareIssueIDsAsChips = false

        #expect(chips("PLUME-1 now", teamKeys: settings.bareIssueTeamKeys(["PLUME"])).isEmpty)
        let cache = ChatPieceCache()
        _ = cache.pieces(
            for: [ChatMessage(id: "a", role: .assistant, blocks: [.markdown("PLUME-1 [x](\(pullURL))")], timestamp: nil, isLive: false)],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            dimensions: Dimensions(bodySize: 13),
            teamKeys: settings.bareIssueTeamKeys(["PLUME"])
        )
        #expect(cache.referenceTargets == [.pullRequest(owner: "o", repo: "r", number: 7)])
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

    // MARK: - Selecting inside a link

    private let labeled = "See [teh plan](Notes.md) now"
    private var labeledRange: NSRange { NSRange(location: 4, length: 20) }

    /// A focused composer whose link is titled, in a window so key commands
    /// move the selection.
    private func labeledComposer(caret: Int) async -> (NSWindow, MarkdownComposerTextView.Coordinator, ComposerNSTextView) {
        let fake = Fake()
        fake.fileExists = true
        let (coordinator, view, _) = composer(fake, text: labeled)
        view.delegate = coordinator
        view.composerCoordinator = coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeFirstResponder(view)
        coordinator.apply(text: labeled, fontSize: 13, to: view, caret: 0)
        await coordinator.linkSource.settled()
        view.setSelectedRange(NSRange(location: caret, length: 0))
        return (window, coordinator, view)
    }

    @Test func extendingASelectionInsideALinkKeepsItText() async {
        let (window, coordinator, view) = await labeledComposer(caret: 5)
        defer { window.close(); _ = coordinator }
        #expect(view.referenceChips.isEmpty)
        view.moveRightAndModifySelection(nil)
        #expect(view.selectedRange() == NSRange(location: 5, length: 1))
        view.moveRightAndModifySelection(nil)
        view.moveRightAndModifySelection(nil)
        #expect(view.selectedRange() == NSRange(location: 5, length: 3))
        #expect(view.referenceChips.isEmpty)
        view.insertText("the", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.string == "See [the plan](Notes.md) now")
    }

    @Test func selectingAWordInsideALinkKeepsItText() async {
        let (window, coordinator, view) = await labeledComposer(caret: 6)
        defer { window.close(); _ = coordinator }
        view.selectWord(nil)
        #expect(view.selectedRange() == NSRange(location: 5, length: 3))
        #expect(view.referenceChips.isEmpty)
    }

    @Test func aSelectionFromInsideALinkKeepsItsAnchorPastTheEdge() async {
        let (window, coordinator, view) = await labeledComposer(caret: 22)
        defer { window.close(); _ = coordinator }
        for length in 1...5 {
            view.moveRightAndModifySelection(nil)
            #expect(view.selectedRange() == NSRange(location: 22, length: length))
            #expect(view.referenceChips.isEmpty)
        }
        for length in (1...4).reversed() {
            view.moveLeftAndModifySelection(nil)
            #expect(view.selectedRange() == NSRange(location: 22, length: length))
        }
        view.moveLeftAndModifySelection(nil)
        view.moveLeftAndModifySelection(nil)
        #expect(view.selectedRange() == NSRange(location: 21, length: 1))
        #expect(view.referenceChips.isEmpty)
    }

    @Test func aSelectionReachingALinksEdgesTakesItWholeAndShrinksBack() async {
        let (window, coordinator, view) = await labeledComposer(caret: 24)
        defer { window.close(); _ = coordinator }
        for _ in 0..<19 { view.moveLeftAndModifySelection(nil) }
        #expect(view.selectedRange() == NSRange(location: 5, length: 19))
        #expect(view.referenceChips.isEmpty)
        view.moveLeftAndModifySelection(nil)
        #expect(view.selectedRange() == labeledRange)
        #expect(view.referenceChips.map(\.range) == [labeledRange])
        view.moveLeftAndModifySelection(nil)
        #expect(view.selectedRange() == NSRange(location: 3, length: 21))
        view.moveRightAndModifySelection(nil)
        #expect(view.selectedRange() == labeledRange)
        view.moveRightAndModifySelection(nil)
        #expect(view.selectedRange() == NSRange(location: 24, length: 0))
        #expect(view.referenceChips.isEmpty)
    }

    @Test func aSelectionFromOutsideStillTakesALinkWhole() async {
        let (window, coordinator, view) = await labeledComposer(caret: 3)
        defer { window.close(); _ = coordinator }
        view.moveRightAndModifySelection(nil)
        view.moveRightAndModifySelection(nil)
        #expect(view.selectedRange() == NSRange(location: 3, length: 21))
        #expect(view.referenceChips.count == 1)
    }

    /// A drag reports each step as still selecting, then its last range again.
    @Test func aDragStartingInsideALinkKeepsItsRange() async {
        let (window, coordinator, view) = await labeledComposer(caret: 6)
        defer { window.close(); _ = coordinator }
        for end in [8, 14, 26, 10] {
            view.setSelectedRange(NSRange(location: 6, length: end - 6), affinity: .downstream, stillSelecting: true)
            #expect(view.referenceChips.isEmpty)
        }
        view.setSelectedRange(NSRange(location: 6, length: 4), affinity: .downstream, stillSelecting: false)
        #expect(view.selectedRange() == NSRange(location: 6, length: 4))
        #expect(view.referenceChips.isEmpty)
    }

    /// A lookup answering mid-drag restyles, and the live selection can end
    /// inside a chip then.
    @Test func aTitleArrivingMidDragLeavesTheChipsUntilTheDragEnds() async {
        let (window, coordinator, view) = await labeledComposer(caret: 0)
        defer { window.close(); _ = coordinator }
        view.setSelectedRange(NSRange(location: 0, length: 10), affinity: .downstream, stillSelecting: true)
        coordinator.restyle()
        coordinator.apply(text: labeled, fontSize: 13, to: view)
        #expect(view.referenceChips.map(\.range) == [labeledRange])
        #expect(view.selectedRange() == NSRange(location: 0, length: 10))

        view.setSelectedRange(NSRange(location: 0, length: 10), affinity: .downstream, stillSelecting: false)
        #expect(view.referenceChips.map(\.range) == [labeledRange])
        #expect(view.selectedRange() == NSRange(location: 0, length: 24))
    }

    @Test func aTitleArrivingMidDragShowsOnceTheDragEnds() async {
        let fake = Fake()
        fake.fileExists = true
        let (coordinator, view, _) = composer(fake)
        view.delegate = coordinator
        view.composerCoordinator = coordinator
        coordinator.apply(text: "a b [notes](Notes.md)", fontSize: 13, to: view, caret: 0)
        view.setSelectedRange(NSRange(location: 0, length: 1), affinity: .downstream, stillSelecting: true)
        await coordinator.linkSource.settled()
        #expect(view.referenceChips.map(\.title) == ["notes"])

        view.setSelectedRange(NSRange(location: 0, length: 1), affinity: .downstream, stillSelecting: false)
        #expect(view.referenceChips.map(\.title) == ["Notes.md"])
        #expect(view.selectedRange() == NSRange(location: 0, length: 1))
    }

    @Test func aRestyleMidDragInsideALinkKeepsItText() async {
        let (window, coordinator, view) = await labeledComposer(caret: 6)
        defer { window.close(); _ = coordinator }
        view.setSelectedRange(NSRange(location: 6, length: 10), affinity: .downstream, stillSelecting: true)
        coordinator.restyle()
        view.setSelectedRange(NSRange(location: 6, length: 20), affinity: .downstream, stillSelecting: true)
        view.setSelectedRange(NSRange(location: 6, length: 20), affinity: .downstream, stillSelecting: false)
        #expect(view.selectedRange() == NSRange(location: 6, length: 20))
        #expect(view.referenceChips.isEmpty)
    }

    @Test func aPartlySelectedLinkIsNotLookedUp() async {
        let fake = Fake()
        let (coordinator, view, _) = composer(fake)
        view.string = pullURL
        _ = coordinator.referenceChips(in: pullURL, caret: NSRange(location: 3, length: 4))
        await coordinator.linkSource.settled()
        #expect(fake.askedPulls.isEmpty)
    }

    // MARK: - Lookups

    /// What the fake store's lookups answer, and its clock.
    private final class Fake: @unchecked Sendable {
        var now = Date()
        var fileExists = false
        var pullState = PullRequestState.open
        var askedPulls: [Int] = []
        var pullMissing = false
    }

    private func composer(_ fake: Fake, text: String = "") -> (MarkdownComposerTextView.Coordinator, ComposerNSTextView, ReferenceChipStore) {
        let store = ReferenceChipStore(dependencies: .init(
            linearIssue: { _ in nil },
            wantLinear: { _, _ in },
            pullRequests: { keys in
                fake.askedPulls += keys.map(\.number)
                return Dictionary(uniqueKeysWithValues: keys.map {
                    ($0, fake.pullMissing
                        ? .missing
                        : .found(.init(number: $0.number, title: "Fix layout", state: fake.pullState, isDraft: false)))
                })
            },
            fileKinds: { paths in fake.fileExists ? Dictionary(uniqueKeysWithValues: paths.map { ($0, false) }) : [:] },
            sleep: { _ in },
            now: { fake.now }
        ))
        let coordinator = MarkdownComposerTextView.Coordinator(
            text: .constant(text),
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
        #expect(view.referenceChips.map(\.title) == ["notes"])
        await coordinator.linkSource.settled()

        #expect(view.referenceChips.map(\.title) == ["Notes.md"])
    }

    @Test func aPendingChipReturnsToTextWhenItsLookupFails() async {
        let fake = Fake()
        fake.pullMissing = true
        let (coordinator, view, _) = composer(fake)

        coordinator.apply(text: "\(pullURL) now", fontSize: 13, to: view, caret: 0)
        #expect(view.referenceChips.map(\.title) == [pullURL])
        await coordinator.linkSource.settled()

        #expect(view.referenceChips.isEmpty)
    }

    @Test func aBareIDChipsOnceItsTeamKeyIsSet() async {
        let fake = Fake()
        let (coordinator, view, _) = composer(fake)
        coordinator.apply(text: "PLUME-1 now", fontSize: 13, to: view, caret: 0)
        #expect(view.referenceChips.isEmpty)

        coordinator.bareIssueTeamKeys = ["PLUME"]
        coordinator.apply(text: "PLUME-1 now", fontSize: 13, to: view, caret: 0)
        await coordinator.linkSource.settled()

        #expect(view.referenceChips.map(\.title) == ["PLUME-1"])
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

    @Test func aPendingLinkKeepsItsPlaceholderIconUntilItsTitle() {
        var parser = ComposerLink.Parser()
        let merged = ReferenceChipIcon.pullRequest(number: 7, state: .merged, isDraft: false)
        func glyph(title: String?) -> StatusGlyph? {
            ComposerReferenceChip.chips(
                for: parser.links(in: pullURL, base: nil),
                caret: NSRange(location: 0, length: 0),
                palette: palette,
                title: { _ in title },
                icon: { _ in merged }
            ).first?.glyph
        }
        #expect(glyph(title: nil) == ReferenceChipIcon.placeholder(for: .pullRequest(owner: "o", repo: "r", number: 7)).glyph)
        #expect(glyph(title: "Fix layout") == merged.glyph)
    }

    /// `ChatPieceCache` keeps only the most recent tabs' caches.
    @Test func anArtifactTitleSurvivesItsTabsCacheBeingDropped() async throws {
        let (coordinator, view, _) = composer(Fake())
        let tabID = try #require(coordinator.referenceResolver?.tabID)
        defer { ChatPieceCache.forget(tabID: tabID) }
        func dropCache() {
            let others = (0..<8).map { _ in UUID() }
            for other in others { _ = ChatPieceCache.forTab(other) }
            for other in others { ChatPieceCache.forget(tabID: other) }
        }
        let text = "[mine](\(artifactURL)) now"
        coordinator.apply(text: text, fontSize: 13, to: view, caret: 0)
        await coordinator.linkSource.settled()
        dropCache()

        buildPieces(.forTab(tabID), publishing: "Release plan")
        try await settleArtifactTitles { view.referenceChips.first?.title == "Release plan" }
        #expect(view.referenceChips.map(\.title) == ["Release plan"])

        dropCache()
        coordinator.apply(text: text + "!", fontSize: 13, to: view, caret: 0)
        #expect(view.referenceChips.map(\.title) == ["Release plan"])
    }

    private func buildPieces(_ cache: ChatPieceCache, publishing title: String, status: TaskStatus = .awaitingReply) {
        let publish = ToolCall(
            id: "t",
            name: "Artifact",
            summary: ToolCallSummary(name: "Artifact"),
            input: .json("{}"),
            result: "Published \(artifactURL)",
            artifact: ArtifactToolCall(name: "Artifact", input: ["file_path": .string("/tmp/a.html")], readsPageTitle: { _ in title })
        )
        _ = cache.pieces(
            for: [ChatMessage(id: "m", role: .assistant, blocks: [.toolCall(publish)], timestamp: nil)],
            status: status,
            hiddenToolUseIDs: [],
            dimensions: Dimensions(bodySize: 13)
        )
    }

    private func settleArtifactTitles(until condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(2)) }
    }

    @Test(arguments: [false, true])
    func anArtifactChipTakesATitleThatArrivesOrChangesLater(beforeTheWaitEnds: Bool) async throws {
        let (coordinator, view, _) = composer(Fake())
        let tabID = try #require(coordinator.referenceResolver?.tabID)
        defer { ChatPieceCache.forget(tabID: tabID) }
        coordinator.apply(text: "[mine](\(artifactURL)) now", fontSize: 13, to: view, caret: 0)
        #expect(view.referenceChips.map(\.title) == ["mine"])
        if !beforeTheWaitEnds { await coordinator.linkSource.settled() }

        buildPieces(.forTab(tabID), publishing: "Release plan")
        try await settleArtifactTitles { view.referenceChips.first?.title == "Release plan" }
        #expect(view.referenceChips.map(\.title) == ["Release plan"])

        buildPieces(.forTab(tabID), publishing: "Final plan")
        try await settleArtifactTitles { view.referenceChips.first?.title == "Final plan" }
        #expect(view.referenceChips.map(\.title) == ["Final plan"])
    }

    @Test func anIconChangingUnderTheSameTitleRedraws() async throws {
        let fake = Fake()
        let (coordinator, view, store) = composer(fake)
        coordinator.apply(text: "\(pullURL) now", fontSize: 13, to: view, caret: 0)
        await coordinator.linkSource.settled()
        let open = try #require(view.referenceChips.first?.glyph)

        fake.pullState = .merged
        fake.now += PullRequestLinkSource.openLifetime
        store.lookUpDetail(of: .pullRequest(owner: "o", repo: "r", number: 7))
        await coordinator.linkSource.settled()

        let merged = try #require(view.referenceChips.first?.glyph)
        #expect(merged != open)
    }
}
