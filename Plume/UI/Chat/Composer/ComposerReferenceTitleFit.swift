import AppKit

/// Fits a titled reference chip's title to the room left on its line.
///
/// The composer reserves a chip's width as kern on its hidden trigger, so a
/// chip wider than its line breaks inside its hidden token. Where a chip
/// lands on its line is known only after layout, so fitting runs after it:
/// the title is cut to the room left on the line, or, when that is less than
/// `minimumTitleEms`, the chip moves to the next line whole.
@MainActor
enum ComposerReferenceTitleFit {
    /// A cut title narrower than this says too little, so the chip wraps
    /// instead.
    static let minimumTitleEms: CGFloat = 5

    struct Room: Equatable {
        /// What the title has on the chip's line, after the icons, the
        /// padding and the text glued to the chip's end.
        var onLine: CGFloat
        /// What it would have at the start of a wrapped line of the same
        /// paragraph.
        var onFreshLine: CGFloat
    }

    /// The width a title of `natural` width may take, or nil for all of it.
    nonisolated static func titleWidthLimit(natural: CGFloat, room: Room, minimum: CGFloat) -> CGFloat? {
        if natural <= room.onLine { return nil }
        if room.onLine >= minimum { return room.onLine }
        return natural <= room.onFreshLine ? nil : max(0, room.onFreshLine)
    }

    /// `title` cut at its tail, with an ellipsis, to fit `width`. A title
    /// that fits is returned whole.
    static func cut(_ title: String, toWidth width: CGFloat, font: NSFont) -> String {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        func fits(_ text: String) -> Bool {
            (text as NSString).size(withAttributes: attributes).width <= width + 0.5
        }
        guard !fits(title) else { return title }
        let characters = Array(title)
        func prefix(_ count: Int) -> String {
            var kept = String(characters[..<count])
            while let last = kept.last, last.isWhitespace { kept.removeLast() }
            return kept
        }
        var low = 0
        var high = characters.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if fits(prefix(mid) + "…") { low = mid } else { high = mid - 1 }
        }
        let kept = prefix(low)
        if kept.isEmpty { return fits("…") ? "…" : "" }
        return kept + "…"
    }

    /// Where the chips on either side of a chip end and start, which bound
    /// the text glued to it.
    struct Neighbors: Equatable {
        var previousChipEnd: Int
        var nextChipStart: Int

        static func of(_ chip: ComposerReferenceChip, among chips: [ComposerReferenceChip], textLength: Int) -> Neighbors {
            let others = chips.map(\.range).filter { $0 != chip.range }
            return Neighbors(
                previousChipEnd: others.map(NSMaxRange).filter { $0 <= chip.range.location }.max() ?? 0,
                nextChipStart: others.map(\.location).filter { $0 >= NSMaxRange(chip.range) }.min() ?? textLength
            )
        }

        /// One entry per chip, in `chips` order, in a single pass over the
        /// chips sorted by location.
        static func all(for chips: [ComposerReferenceChip], textLength: Int) -> [Neighbors] {
            let order = chips.indices.sorted { chips[$0].range.location < chips[$1].range.location }
            var result = [Neighbors](repeating: Neighbors(previousChipEnd: 0, nextChipStart: textLength), count: chips.count)
            var previousEnd = 0
            for index in order {
                let range = chips[index].range
                result[index].previousChipEnd = previousEnd
                previousEnd = max(previousEnd, NSMaxRange(range))
            }
            var nextStart = textLength
            for index in order.reversed() {
                let range = chips[index].range
                result[index].nextChipStart = nextStart
                nextStart = min(nextStart, range.location)
            }
            return result
        }
    }

    /// The room `chip`'s title has, measured from the current layout. The
    /// chip's own width never moves where it starts: that is the end of the
    /// character before it, even when the chip has wrapped past it. Nil
    /// while the text view has no width to lay out in, as before its first
    /// frame, since a limit measured then would stick.
    static func room(
        for chip: ComposerReferenceChip,
        in textView: NSTextView,
        metrics: ComposerMarkdownMetrics,
        neighbors: Neighbors? = nil
    ) -> Room? {
        guard let layoutManager = textView.textLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let storage = textView.textStorage,
              let container = textView.textContainer,
              chip.range.length > 1, NSMaxRange(chip.range) <= storage.length
        else { return nil }
        let containerWidth = ComposerDecorations.containerWidth(of: textView)
        guard containerWidth > 2 * container.lineFragmentPadding + metrics.fontSize else { return nil }
        let ns = storage.string as NSString
        let neighbors = neighbors ?? Neighbors.of(
            chip, among: (textView as? ComposerNSTextView)?.referenceChips ?? [], textLength: ns.length
        )
        let previousChipEnd = neighbors.previousChipEnd
        let nextChipStart = neighbors.nextChipStart
        let documentStart = layoutManager.documentRange.location
        let trigger = chip.range.location
        guard let triggerLocation = contentManager.location(documentStart, offsetBy: trigger),
              let fragment = layoutManager.textLayoutFragment(for: triggerLocation)
        else { return nil }
        let paragraphStart = contentManager.offset(from: documentStart, to: fragment.rangeInElement.location)
        let frame = fragment.layoutFragmentFrame

        let start: CGFloat
        if trigger > paragraphStart {
            let previous = ns.rangeOfComposedCharacterSequence(at: trigger - 1)
            let offset = previous.location - paragraphStart
            let triggerOffset = trigger - paragraphStart
            guard let line = fragment.textLineFragments.first(where: { NSLocationInRange(offset, $0.characterRange) }) else { return nil }
            let lineStart = frame.minX + line.typographicBounds.minX
            if NSLocationInRange(triggerOffset, line.characterRange) {
                // The layout splits the kern before the trigger evenly
                // between the two characters' carets.
                let kern = storage.attribute(.kern, at: previous.location, effectiveRange: nil) as? CGFloat ?? 0
                start = lineStart + line.locationForCharacter(at: triggerOffset).x + kern / 2
            } else {
                // The chip has wrapped, so its own line can't say where it
                // would have started.
                start = lineStart + line.locationForCharacter(at: offset).x + MarkdownComposerStyler.typographicWidth(of: previous, in: storage)
            }
        } else {
            start = frame.minX + (fragment.textLineFragments.first?.typographicBounds.minX ?? 0)
        }
        // The fragment's frame starts at the first line's indent, and each
        // line's bounds are offset from it. A paragraph laid out on one line
        // has no wrapped line to read, so its indents give the offset.
        let freshStart: CGFloat
        if fragment.textLineFragments.count > 1 {
            freshStart = frame.minX + fragment.textLineFragments[1].typographicBounds.minX
        } else {
            let style = storage.attribute(.paragraphStyle, at: trigger, effectiveRange: nil) as? NSParagraphStyle
            freshStart = frame.minX - (style?.firstLineHeadIndent ?? 0) + (style?.headIndent ?? 0)
        }

        let lineEnd = containerWidth - container.lineFragmentPadding
        // One point of slack, since the layout's advances aren't whole points.
        let taken = ReferenceChipMetrics(fontSize: metrics.fontSize).triggerKern(brand: chip.brand)
            + metrics.chipPadding + gluedWidth(after: chip.range, upTo: nextChipStart, in: storage) + 1
        // A wrapped chip takes the text glued to its front along with it.
        let glued = gluedWidth(before: chip.range, downTo: max(previousChipEnd, paragraphStart), in: storage)
        return Room(
            onLine: floor(lineEnd - start - taken),
            onFreshLine: floor(lineEnd - freshStart - taken - glued)
        )
    }

    /// The width of the text right after a chip, up to the next space or
    /// `limit`, which no line can break from it.
    static func gluedWidth(after range: NSRange, upTo limit: Int, in storage: NSTextStorage) -> CGFloat {
        let ns = storage.string as NSString
        let start = NSMaxRange(range)
        let limit = min(limit, ns.length, start + 40)
        var end = start
        while end < limit {
            let character = ns.rangeOfComposedCharacterSequence(at: end)
            guard NSMaxRange(character) <= limit, !ns.substring(with: character).allSatisfy(\.isWhitespace) else { break }
            end = NSMaxRange(character)
        }
        return end > start ? MarkdownComposerStyler.typographicWidth(of: NSRange(location: start, length: end - start), in: storage) : 0
    }

    /// The width of the text right before a chip, back to the last space or
    /// `limit`, kern included, which no line can break from it.
    static func gluedWidth(before range: NSRange, downTo limit: Int, in storage: NSTextStorage) -> CGFloat {
        let ns = storage.string as NSString
        let end = range.location
        let limit = max(limit, 0, end - 40)
        var start = end
        while start > limit {
            let character = ns.rangeOfComposedCharacterSequence(at: start - 1)
            guard character.location >= limit, !ns.substring(with: character).allSatisfy(\.isWhitespace) else { break }
            start = character.location
        }
        return end > start ? MarkdownComposerStyler.typographicWidth(of: NSRange(location: start, length: end - start), in: storage) : 0
    }
}

/// Keeps each titled chip's width limit between restyles, so a chip keeps
/// its fit until its line changes, and refits chips after layout.
@MainActor
final class ComposerReferenceTitleFitter {
    /// A chip is known by its token, its title and which occurrence of that
    /// token it is, none of which a chip changing elsewhere moves.
    private struct Key: Hashable {
        var token: String
        var title: String
        var occurrence: Int
    }

    private var limits: [Key: CGFloat] = [:]

    private static func keys(for chips: [ComposerReferenceChip], in text: NSString) -> [Key?] {
        var occurrences: [String: Int] = [:]
        return chips.map { chip in
            guard let title = chip.title, NSMaxRange(chip.range) <= text.length else { return nil }
            let token = text.substring(with: chip.range)
            defer { occurrences[token, default: 0] += 1 }
            return Key(token: token, title: title, occurrence: occurrences[token, default: 0])
        }
    }

    /// `chips`, found in `text`, with the limits last fitted to them.
    /// Forgets the limits of chips no longer there.
    func applyingLimits(to chips: [ComposerReferenceChip], in text: String) -> [ComposerReferenceChip] {
        var kept: [Key: CGFloat] = [:]
        var limited = chips
        for (index, key) in Self.keys(for: chips, in: text as NSString).enumerated() {
            guard let key else { continue }
            limited[index].titleWidthLimit = limits[key]
            kept[key] = limits[key]
        }
        limits = kept
        return limited
    }

    /// Fits the titled chips in the paragraphs `range` touches, or in every
    /// paragraph when it is nil. Returns the chips with their new limits, or
    /// nil when none changed.
    ///
    /// A chip's width moves only the chips after it in its paragraph, so the
    /// chips are fitted left to right, each against the layout the ones
    /// before it left. A new limit changes only the trigger's kern, so it is
    /// set in place and only that paragraph is laid out again, plus the text
    /// after it when the paragraph's height changed.
    func fit(_ textView: NSTextView, within range: NSRange?, metrics: ComposerMarkdownMetrics) -> [ComposerReferenceChip]? {
        guard let composer = textView as? ComposerNSTextView,
              let storage = textView.textStorage,
              let layoutManager = textView.textLayoutManager,
              let contentManager = layoutManager.textContentManager
        else { return nil }
        var chips = composer.referenceChips
        guard chips.contains(where: { $0.title != nil }) else { return nil }
        let ns = textView.string as NSString
        let scope = range.map { range in
            let location = min(range.location, ns.length)
            return ns.paragraphRange(for: NSRange(location: location, length: min(range.length, ns.length - location)))
        }
        let minimum = ComposerReferenceTitleFit.minimumTitleEms * metrics.fontSize
        let documentStart = layoutManager.documentRange.location
        func textRange(_ range: NSRange) -> NSTextRange? {
            guard let start = contentManager.location(documentStart, offsetBy: range.location),
                  let end = contentManager.location(start, offsetBy: range.length)
            else { return nil }
            return NSTextRange(location: start, end: end)
        }
        func height(of paragraph: NSRange) -> CGFloat? {
            textRange(paragraph).flatMap { layoutManager.textLayoutFragment(for: $0.location)?.layoutFragmentFrame.height }
        }

        var changed = false
        var movedFrom: Int?
        let neighbors = ComposerReferenceTitleFit.Neighbors.all(for: chips, textLength: ns.length)
        for (index, key) in Self.keys(for: chips, in: ns).enumerated() {
            guard let key, let title = chips[index].title else { continue }
            let chip = chips[index]
            if let scope, NSIntersectionRange(scope, chip.range).length == 0 { continue }
            guard let room = ComposerReferenceTitleFit.room(for: chip, in: textView, metrics: metrics, neighbors: neighbors[index]) else { continue }
            let font = storage.attribute(.font, at: NSMaxRange(chip.range) - 1, effectiveRange: nil) as? NSFont ?? metrics.body
            let natural = MarkdownComposerStyler.titleWidth(title, font: font)
            let limit = ComposerReferenceTitleFit.titleWidthLimit(natural: natural, room: room, minimum: minimum)
            guard limit != chip.titleWidthLimit else { continue }
            chips[index].titleWidthLimit = limit
            limits[key] = limit
            changed = true

            let paragraph = ns.paragraphRange(for: NSRange(location: chip.range.location, length: 0))
            let heightBefore = height(of: paragraph)
            storage.beginEditing()
            storage.addAttribute(
                .kern,
                value: MarkdownComposerStyler.titledTriggerKern(for: chips[index], title: title, in: storage, metrics: metrics),
                range: NSRange(location: chip.range.location, length: 1)
            )
            storage.endEditing()
            if let laidOut = textRange(paragraph) { layoutManager.ensureLayout(for: laidOut) }
            if height(of: paragraph) != heightBefore, movedFrom == nil { movedFrom = NSMaxRange(paragraph) }
        }
        guard changed else { return nil }
        if let movedFrom, let rest = textRange(NSRange(location: movedFrom, length: ns.length - movedFrom)) {
            layoutManager.ensureLayout(for: rest)
        }
        composer.referenceChips = chips
        return chips
    }
}
