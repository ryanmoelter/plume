import AppKit
import SwiftUI
import Testing
@testable import Plume

/// A titled chip in the composer fits its line: its title is cut with an
/// ellipsis to the room left there, or, when that is under the minimum, the
/// chip moves to the next line whole. A chip never breaks inside its token,
/// never draws past the column's end, and names its title in the tooltip
/// only when it cuts it.
@MainActor
struct ComposerReferenceTitleFitTests {
    private let metrics = ComposerMarkdownMetrics(fontSize: 13)
    private let palette = ReferenceChipPalette(
        colors: Palette(colorScheme: .dark, definitions: nil),
        colorScheme: .dark,
        linearStrategy: .themePalette
    )
    private let issue = MentionReference.Kind.linear(identifier: "PLUME-48")
    private let longTitle = "Fit reference chip titles to their line in narrow windows and deeply nested quotes"

    // MARK: - The fit

    private let room = ComposerReferenceTitleFit.Room(onLine: 120, onFreshLine: 300)

    @Test func aTitleThatFitsKeepsItsWidth() {
        #expect(ComposerReferenceTitleFit.titleWidthLimit(natural: 100, room: room, minimum: 65) == nil)
    }

    @Test func aTitleWiderThanItsRoomIsCutToIt() {
        #expect(ComposerReferenceTitleFit.titleWidthLimit(natural: 200, room: room, minimum: 65) == 120)
    }

    @Test func aRoomUnderTheMinimumWrapsTheChipWhole() {
        let tight = ComposerReferenceTitleFit.Room(onLine: 40, onFreshLine: 300)
        #expect(ComposerReferenceTitleFit.titleWidthLimit(natural: 200, room: tight, minimum: 65) == nil)
        #expect(ComposerReferenceTitleFit.titleWidthLimit(natural: 400, room: tight, minimum: 65) == 300)
    }

    @Test func aCutTitleEndsInAnEllipsisWithinItsWidth() {
        let font = metrics.body
        let cut = ComposerReferenceTitleFit.cut(longTitle, toWidth: 120, font: font)
        #expect(cut.hasSuffix("…"))
        #expect(!cut.dropLast().hasSuffix(" "))
        #expect((cut as NSString).size(withAttributes: [.font: font]).width <= 120.5)
        #expect(ComposerReferenceTitleFit.cut("Short", toWidth: 120, font: font) == "Short")
    }

    // MARK: - In a composer

    private func composer(
        _ text: String,
        width: CGFloat,
        title: String? = nil,
        identifiers: [String] = ["PLUME-48"],
        pullRequestTitles: [Int: String] = [:],
        caret: Int = 0
    ) -> (view: ComposerNSTextView, coordinator: MarkdownComposerTextView.Coordinator) {
        let tabID = UUID()
        let resolver = MentionResolver(dependencies: .init(
            linearIssue: { _ in nil },
            lookUpLinear: { _ in },
            pullRequest: { _, _ in nil },
            fileIsDirectory: { _ in nil },
            homeDirectory: "/home"
        ))
        for identifier in identifiers {
            resolver.remember(
                ResolvedMention(
                    target: "https://linear.app/p/issue/\(identifier)",
                    title: title ?? longTitle,
                    state: .linear(.started, progress: .half, colorHex: "#f2c94c")
                ),
                for: .linear(identifier: identifier),
                tabID: tabID
            )
        }
        for (number, pullRequestTitle) in pullRequestTitles {
            resolver.remember(
                ResolvedMention(
                    target: "https://github.com/o/r/pull/\(number)",
                    title: pullRequestTitle,
                    state: .pullRequest(.open, isDraft: false)
                ),
                for: .pullRequest(number: number),
                tabID: tabID
            )
        }
        let coordinator = MarkdownComposerTextView.Coordinator(
            text: .constant(""),
            isFocused: .constant(false),
            onSend: {},
            placeholder: "",
            onTextChange: { _ in }
        )
        coordinator.referenceResolver = ComposerReferenceResolver(tabID: tabID, directory: nil, resolver: resolver)
        coordinator.referencePalette = palette
        let view = ComposerNSTextView()
        view.frame = NSRect(x: 0, y: 0, width: width, height: 300)
        view.composerCoordinator = coordinator
        view.delegate = coordinator
        coordinator.textView = view
        coordinator.apply(text: text, fontSize: metrics.fontSize, to: view, caret: caret)
        return (view, coordinator)
    }

    /// Shows every link in the text as a chip titled `title`.
    private final class LinkCoordinator: MarkdownTextCoordinator {
        var chips: [ComposerReferenceChip] = []
        override func referenceChips(in text: String, caret: NSRange) -> [ComposerReferenceChip] { chips }
    }

    private func linkComposer(_ text: String, title: String) -> (view: ComposerNSTextView, coordinator: LinkCoordinator) {
        let coordinator = LinkCoordinator()
        var parser = ComposerLink.Parser()
        coordinator.chips = ComposerReferenceChip.chips(
            for: parser.links(in: text, base: URL(fileURLWithPath: "/repo", isDirectory: true)),
            caret: NSRange(location: 0, length: 0),
            palette: palette,
            title: { _ in title },
            icon: { _ in nil }
        )
        let view = ComposerNSTextView()
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        view.markdownCoordinator = coordinator
        view.delegate = coordinator
        coordinator.textView = view
        coordinator.apply(text: text, fontSize: metrics.fontSize, to: view, caret: 0)
        return (view, coordinator)
    }

    private func columnEnd(of view: NSTextView) -> CGFloat {
        let container = view.textContainer!
        return view.textContainerOrigin.x + container.size.width - container.lineFragmentPadding
    }

    private func chip(in view: ComposerNSTextView) throws -> ComposerDecorations.ReferenceChip {
        try #require(ComposerDecorations.rects(in: view, metrics: metrics).referenceChips.first)
    }

    /// The token's characters, each on the line of its first one.
    private func tokenLines(_ range: NSRange, in view: NSTextView) -> Set<CGFloat> {
        let layoutManager = view.textLayoutManager!
        let content = layoutManager.textContentManager!
        var lines: Set<CGFloat> = []
        for offset in range.location..<NSMaxRange(range) {
            let location = content.location(layoutManager.documentRange.location, offsetBy: offset)!
            let fragment = layoutManager.textLayoutFragment(for: location)!
            let start = content.offset(from: layoutManager.documentRange.location, to: fragment.rangeInElement.location)
            let line = fragment.textLineFragments.first { NSLocationInRange(offset - start, $0.characterRange) }!
            lines.insert(fragment.layoutFragmentFrame.minY + line.typographicBounds.minY)
        }
        return lines
    }

    private func segmentMaxX(_ range: NSRange, in view: NSTextView) throws -> CGFloat {
        let layoutManager = try #require(view.textLayoutManager)
        let content = try #require(layoutManager.textContentManager)
        let start = try #require(content.location(layoutManager.documentRange.location, offsetBy: range.location))
        let end = try #require(content.location(start, offsetBy: range.length))
        var maxX: CGFloat = 0
        layoutManager.enumerateTextSegments(in: try #require(NSTextRange(location: start, end: end)), type: .standard, options: []) { _, frame, _, _ in
            maxX = max(maxX, frame.maxX + view.textContainerOrigin.x)
            return true
        }
        return maxX
    }

    @Test func aLongTitleInANarrowComposerFitsOnOneLine() throws {
        let (view, _) = composer("See @PLUME-48 now", width: 260)
        let chip = try chip(in: view)
        let title = try #require(chip.title)
        #expect(chip.rects.count == 1)
        #expect(chip.rects.allSatisfy { $0.maxX <= columnEnd(of: view) + 0.5 })
        #expect(title.isCut)
        #expect(title.text.hasSuffix("…"))
        #expect(title.baselineOrigin.x + title.width <= columnEnd(of: view) + 0.5)
        #expect(tokenLines(chip.range, in: view).count == 1)
    }

    @Test func aChipWithTooLittleRoomWrapsWhole() throws {
        let font = metrics.body
        var filler = ""
        let lineWidth: CGFloat = 300 - 10
        while (filler + "word " as NSString).size(withAttributes: [.font: font]).width < lineWidth - 2 * font.pointSize {
            filler += "word "
        }
        let text = filler + "@PLUME-48"
        let (view, _) = composer(text, width: 300, title: "Short title")
        let chip = try chip(in: view)
        let title = try #require(chip.title)
        #expect(!title.isCut)
        #expect(chip.rects.count == 1)
        #expect(tokenLines(chip.range, in: view).count == 1)
        let firstLine = try #require(view.textLayoutManager?.textLayoutFragment(for: view.textLayoutManager!.documentRange.location)?.textLineFragments.first)
        #expect(chip.rects[0].minY > view.textContainerOrigin.y + firstLine.typographicBounds.maxY - 1)
    }

    @Test(arguments: ["See @PLUME-48 now", "> > > Nested (@PLUME-48).", "- item with words before @PLUME-48, then more"])
    func noWidthBreaksTheTokenOrDrawsPastTheColumn(_ text: String) throws {
        let (view, _) = composer(text, width: 420)
        for width in stride(from: CGFloat(120), through: 420, by: 9) {
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
            view.layOutAllText()
            let chip = try chip(in: view)
            let end = columnEnd(of: view)
            #expect(tokenLines(chip.range, in: view).count == 1, "width \(width)")
            #expect(chip.rects.allSatisfy { $0.maxX <= end + 0.5 }, "width \(width)")
            #expect(chip.iconRect.maxX <= end + 0.5, "width \(width)")
            if let title = chip.title {
                #expect(title.baselineOrigin.x + title.width <= end + 0.5, "width \(width)")
            }
        }
    }

    @Test(arguments: [
        "See [my notes](Notes.md), then",
        "See https://github.com/o/r/pull/7. Then",
        "See (https://github.com/o/r/pull/7), then",
        "See [a b c d](Notes.md)",
    ], ["Notes.md", "A fix", "A somewhat longer title"])
    func noWidthBreaksALinksToken(_ text: String, title: String) throws {
        var parser = ComposerLink.Parser()
        let links = parser.links(in: text, base: URL(fileURLWithPath: "/repo", isDirectory: true))
        let (view, coordinator) = linkComposer(text, title: title)
        defer { _ = coordinator }
        for width in stride(from: CGFloat(80), through: 260, by: 0.5) {
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
            view.layOutAllText()
            let chip = try chip(in: view)
            try #require(chip.range == links.first?.range)
            #expect(tokenLines(chip.range, in: view).count == 1, "width \(width)")
            #expect(chip.rects.count == 1, "width \(width)")
            #expect(chip.rects.allSatisfy { $0.maxX <= columnEnd(of: view) + 0.5 }, "width \(width)")
        }
    }

    @Test func theComposersHeightMatchesTheLinesAroundAWrappedChip() throws {
        let text = "See [my notes](Notes.md), then"
        let host = ScrollableComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let (laidOut, coordinator) = linkComposer(text, title: "Notes.md")
        defer { _ = coordinator }
        let view = host.composerTextView
        view.markdownCoordinator = coordinator
        coordinator.textView = view
        coordinator.apply(text: text, fontSize: metrics.fontSize, to: view, caret: 0)
        let lineHeight = try chip(in: laidOut).rects[0].height
        for width in stride(from: CGFloat(80), through: 260, by: 0.5) {
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
            view.layOutAllText()
            let lines = (try #require(view.textLayoutManager).usageBoundsForTextContainer.height / lineHeight).rounded()
            let insets = view.textContainerInset.height * 2
            host.invalidateContentHeight()
            let measured = ((host.contentHeight(forWidth: width) - insets) / lineHeight).rounded()
            #expect(measured == lines, "width \(width)")
        }
    }

    @Test func widerAgainShowsTheWholeTitle() throws {
        let (view, _) = composer("See @PLUME-48 now", width: 260)
        #expect(try chip(in: view).title?.isCut == true)
        view.setFrameSize(NSSize(width: 1200, height: view.frame.height))
        view.layOutAllText()
        let title = try #require(try chip(in: view).title)
        #expect(!title.isCut)
        #expect(title.text == longTitle)
    }

    @Test func anUnfittedChipIsStillClampedToTheColumn() throws {
        let text = "See @PLUME-48 now"
        let view = ComposerNSTextView()
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 300)
        view.string = text
        let chips = ComposerReferenceChip.chips(
            in: text,
            caret: NSRange(location: 0, length: 0),
            palette: palette,
            resolution: { _ in ResolvedMention(target: "x", title: longTitle, state: .linear(.started, progress: .half, colorHex: "#000000")) }
        ).chips
        MarkdownComposerStyler.style(view.textStorage!, text: text, fontSize: metrics.fontSize, references: chips)
        view.referenceChips = chips
        let chip = try #require(ComposerDecorations.rects(in: view, metrics: metrics, references: chips).referenceChips.first)
        let end = columnEnd(of: view)
        #expect(chip.rects.allSatisfy { $0.maxX <= end + 0.5 })
        #expect(chip.iconRect.maxX <= end + 0.5)
        let title = try #require(chip.title)
        #expect(title.baselineOrigin.x + title.width <= end + 0.5)
    }

    @Test func theTooltipNamesTheTitleOnlyWhenTheChipCutsIt() throws {
        let narrow = try chip(in: composer("See @PLUME-48 now", width: 260).view)
        #expect(narrow.title?.isCut == true)
        #expect(narrow.toolTip?.shownTitle == nil)
        let wide = try chip(in: composer("See @PLUME-48 now", width: 1200).view)
        #expect(wide.title?.isCut == false)
        #expect(wide.toolTip?.shownTitle == longTitle)
    }

    @Test func typingBeforeAFittedChipKeepsItOnOneLine() throws {
        let (view, coordinator) = composer("See @PLUME-48 now", width: 260)
        view.setSelectedRange(NSRange(location: 3, length: 0))
        view.insertText(" more words", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.string == "See more words @PLUME-48 now")
        _ = coordinator
        let chip = try chip(in: view)
        #expect(tokenLines(chip.range, in: view).count == 1)
        #expect(chip.rects.count == 1)
        #expect(chip.rects.allSatisfy { $0.maxX <= columnEnd(of: view) + 0.5 })
    }

    @Test func everyChipInAParagraphOfManyFits() throws {
        let text = (0..<12).map { "word @PLUME-\($0 + 1)" }.joined(separator: " ")
        let (view, _) = composer(text, width: 300, identifiers: (1...12).map { "PLUME-\($0)" })
        let chips = ComposerDecorations.rects(in: view, metrics: metrics).referenceChips
        #expect(chips.count == 12)
        let end = columnEnd(of: view)
        for chip in chips {
            #expect(tokenLines(chip.range, in: view).count == 1, "chip at \(chip.range.location)")
            #expect(chip.rects.allSatisfy { $0.maxX <= end + 0.5 }, "chip at \(chip.range.location)")
        }
    }

    /// The wrapped lines' start in a paragraph like `prefix`'s, read from a
    /// paragraph that wraps, in text container coordinates.
    private func wrappedLineStart(_ prefix: String, width: CGFloat) throws -> CGFloat {
        let (probe, _) = composer(prefix + String(repeating: "word ", count: 30), width: width)
        let layoutManager = try #require(probe.textLayoutManager)
        let fragment = try #require(layoutManager.textLayoutFragment(for: layoutManager.documentRange.location))
        try #require(fragment.textLineFragments.count > 1)
        return fragment.layoutFragmentFrame.minX + fragment.textLineFragments[1].typographicBounds.minX
    }

    private func freshLineRoom(_ prefix: String, width: CGFloat, brand: ReferenceChipBrand?) throws -> CGFloat {
        let (probe, _) = composer(prefix, width: width)
        let container = try #require(probe.textContainer)
        let lineEnd = container.size.width - container.lineFragmentPadding
        let taken = ReferenceChipMetrics(fontSize: metrics.fontSize).triggerKern(brand: brand) + metrics.chipPadding + 1
        return lineEnd - (try wrappedLineStart(prefix, width: width)) - taken
    }

    @Test(arguments: ["- ", "> > ", "- > "])
    func aOneLineParagraphsFreshLineRoomMatchesItsWrappedLines(prefix: String) throws {
        let (view, _) = composer(prefix + "See @PLUME-48 now", width: 320, title: "Short")
        let chip = try #require(view.referenceChips.first)
        let room = try #require(ComposerReferenceTitleFit.room(for: chip, in: view, metrics: metrics))
        let real = try freshLineRoom(prefix, width: 320, brand: chip.brand)
        #expect(abs(room.onFreshLine - floor(real)) <= 1)
    }

    @Test(arguments: ["- ", "> > ", "- > "])
    func aChipThatWrapsInAListOrQuoteTakesTheWrappedLinesRoom(prefix: String) throws {
        let width: CGFloat = 320
        let brand = try #require(composer("@PLUME-48 x", width: width).view.referenceChips.first).brand
        let room = try freshLineRoom(prefix, width: width, brand: brand)
        var title = "T"
        while MarkdownComposerStyler.titleWidth(title + "x", font: metrics.body) < room - 3 { title += "x" }

        let (probe, _) = composer(prefix + String(repeating: "word ", count: 30), width: width)
        let layoutManager = try #require(probe.textLayoutManager)
        let firstLine = try #require(layoutManager.textLayoutFragment(for: layoutManager.documentRange.location)?.textLineFragments.first)
        let filled = (probe.string as NSString).substring(with: firstLine.characterRange)

        let (view, _) = composer(filled + "@PLUME-48 end", width: width, title: title)
        let chip = try chip(in: view)
        #expect(chip.title?.isCut == false)
        #expect(tokenLines(chip.range, in: view).count == 1)
        #expect(chip.rects.count == 1)
        #expect(chip.rects.allSatisfy { $0.maxX <= columnEnd(of: view) + 0.5 })
    }

    @Test func textAfterAChipCountsCharactersOutsideTheBasicPlane() {
        func width(_ text: String) -> CGFloat {
            let storage = NSTextStorage(string: text, attributes: [.font: metrics.body])
            return ComposerReferenceTitleFit.gluedWidth(after: NSRange(location: 0, length: 2), upTo: storage.length, in: storage)
        }
        #expect(width("@A. b") > 0)
        #expect(width("@A.😀😀😀 b") - width("@A. b") > 20)
        #expect(width("@A b") == 0)
    }

    @Test func aChipLeavingKeepsTheOtherChipsLimits() throws {
        let text = "See @PLUME-7 here\n\nSee @PLUME-48 now"
        let (view, _) = composer(text, width: 260, identifiers: ["PLUME-7", "PLUME-48"])
        let fitted = view.referenceChips
        #expect(fitted.count == 2)
        #expect(fitted.allSatisfy { $0.titleWidthLimit != nil })

        let fitter = ComposerReferenceTitleFitter()
        view.referenceChips = fitted.map { chip in
            var chip = chip
            chip.titleWidthLimit = nil
            return chip
        }
        #expect(fitter.fit(view, within: nil, metrics: metrics) != nil)
        let withoutFirst = fitter.applyingLimits(to: [fitted[1]].map { chip in
            var chip = chip
            chip.titleWidthLimit = nil
            return chip
        }, in: text)
        #expect(withoutFirst.first?.titleWidthLimit == fitted[1].titleWidthLimit)
    }

    @Test func textAfterAChipStopsAtTheNextChip() {
        let storage = NSTextStorage(string: "(@A)(@B) x", attributes: [.font: metrics.body])
        storage.addAttribute(.kern, value: 100, range: NSRange(location: 5, length: 1))
        let width = ComposerReferenceTitleFit.gluedWidth(after: NSRange(location: 1, length: 2), upTo: 5, in: storage)
        #expect(width > 0)
        #expect(width < 20)
    }

    @Test func textGluedBeforeAChipCountsItsKern() {
        let storage = NSTextStorage(string: "a (@A", attributes: [.font: metrics.body])
        let plain = ComposerReferenceTitleFit.gluedWidth(before: NSRange(location: 3, length: 2), downTo: 0, in: storage)
        storage.addAttribute(.kern, value: 10, range: NSRange(location: 2, length: 1))
        let kerned = ComposerReferenceTitleFit.gluedWidth(before: NSRange(location: 3, length: 2), downTo: 0, in: storage)
        #expect(plain > 0)
        #expect(abs(kerned - plain - 10) < 0.5)
    }

    @Test func aChipMountedBeforeItsFirstFrameShowsItsWholeTitle() throws {
        let (view, _) = composer("See @PLUME-48 now", width: 0, title: "Short title")
        #expect(view.referenceChips.first?.titleWidthLimit == nil)
        view.setFrameSize(NSSize(width: 600, height: 300))
        let title = try #require(try chip(in: view).title)
        #expect(!title.isCut)
        #expect(title.text == "Short title")
    }

    @Test func anOpeningParenthesisWrapsWithItsChip() throws {
        let width: CGFloat = 320
        let brand = try #require(composer("@PLUME-48 x", width: width).view.referenceChips.first).brand
        let closer = MarkdownComposerStyler.titleWidth(")", font: metrics.body)
        let room = try freshLineRoom("", width: width, brand: brand) - closer
        let glue = MarkdownComposerStyler.titleWidth("(", font: metrics.body) + metrics.chipPadding
        // Narrower than the line would hold without the parenthesis, wider
        // than it holds with it.
        var title = "T"
        while MarkdownComposerStyler.titleWidth(title + "x", font: metrics.body) < room - 10 { title += "x" }
        while MarkdownComposerStyler.titleWidth(title + "i", font: metrics.body) < room - 1 { title += "i" }
        try #require(MarkdownComposerStyler.titleWidth(title, font: metrics.body) > room - glue + 1)

        let (probe, _) = composer(String(repeating: "word ", count: 30), width: width)
        let layoutManager = try #require(probe.textLayoutManager)
        let firstLine = try #require(layoutManager.textLayoutFragment(for: layoutManager.documentRange.location)?.textLineFragments.first)
        let filled = (probe.string as NSString).substring(with: firstLine.characterRange)

        let (view, _) = composer(filled + "(@PLUME-48) end", width: width, title: title)
        let chip = try chip(in: view)
        let closing = NSRange(location: NSMaxRange(chip.range), length: 1)
        #expect(tokenLines(NSRange(location: chip.range.location - 1, length: chip.range.length + 2), in: view).count == 1)
        #expect(try segmentMaxX(closing, in: view) <= columnEnd(of: view) + 0.5)
        #expect(chip.rects.count == 1)
        #expect(chip.rects.allSatisfy { $0.maxX <= columnEnd(of: view) + 0.5 })
    }

    @Test func textGluedBeforeAChipComesOffItsFreshLineRoom() throws {
        func room(_ text: String) throws -> ComposerReferenceTitleFit.Room {
            let (view, _) = composer(text, width: 600, title: "Short")
            let chip = try #require(view.referenceChips.first)
            return try #require(ComposerReferenceTitleFit.room(for: chip, in: view, metrics: metrics))
        }
        let spaced = try room("See x @PLUME-48 now")
        let glued = try room("See x (@PLUME-48) now")
        let parenthesis = MarkdownComposerStyler.titleWidth("(", font: metrics.body)
        let closer = MarkdownComposerStyler.titleWidth(")", font: metrics.body)
        #expect(abs((spaced.onFreshLine - glued.onFreshLine) - (parenthesis + metrics.chipPadding + closer)) <= 2)
    }

    @Test func aTabBeforeAChipLeavesTheRoomLayoutGivesIt() throws {
        let (view, _) = composer("a\t@PLUME-48 now", width: 1200, title: "Short")
        let chip = try chip(in: view)
        let fitted = try #require(view.referenceChips.first)
        let room = try #require(ComposerReferenceTitleFit.room(for: fitted, in: view, metrics: metrics))
        let leading = chip.brandRect?.minX ?? chip.iconRect.minX
        let expected = columnEnd(of: view) - leading
            - ReferenceChipMetrics(fontSize: metrics.fontSize).triggerKern(brand: fitted.brand) - metrics.chipPadding - 1
        #expect(abs(room.onLine - floor(expected)) <= 1)
    }

    private func touchingPullRequestRooms(first: String, second: String) throws -> (first: ComposerReferenceTitleFit.Room, second: ComposerReferenceTitleFit.Room, view: ComposerNSTextView) {
        let (view, _) = composer("See (#1)(#2) now", width: 300, identifiers: [], pullRequestTitles: [1: first, 2: second])
        try #require(view.referenceChips.count == 2)
        try #require(view.referenceChips.allSatisfy { $0.title != nil })
        let rooms = try view.referenceChips.map { try #require(ComposerReferenceTitleFit.room(for: $0, in: view, metrics: metrics)) }
        return (rooms[0], rooms[1], view)
    }

    @Test func aNeighboringChipsTitleLeavesTheRoomBeforeItAlone() throws {
        let short = try touchingPullRequestRooms(first: "Short", second: "Short")
        let long = try touchingPullRequestRooms(first: "Short", second: longTitle + " " + longTitle)
        #expect(long.first == short.first)
        #expect(long.first.onLine > 0)
        let drawn = try #require(ComposerDecorations.rects(in: long.view, metrics: metrics).referenceChips.first?.title)
        #expect(!drawn.text.isEmpty)
    }

    @Test func aNeighboringChipsTitleLeavesTheFreshLineRoomAfterItAlone() throws {
        let short = try touchingPullRequestRooms(first: "Short", second: "Short")
        let long = try touchingPullRequestRooms(first: longTitle + " " + longTitle, second: "Short")
        #expect(long.second.onFreshLine == short.second.onFreshLine)
        #expect(long.second.onFreshLine > 0)
    }

    @Test func aZeroWidthContainerEndsTheColumnAtTheViewsWidth() {
        let view = NSTextView(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        view.textContainerInset = NSSize(width: 7, height: 4)
        view.textContainer?.size = .zero
        let padding = view.textContainer?.lineFragmentPadding ?? 0
        #expect(ComposerDecorations.columnEnd(of: view) == view.textContainerOrigin.x + 300 - padding)
    }
}
