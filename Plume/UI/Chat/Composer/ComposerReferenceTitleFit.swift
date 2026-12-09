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
        /// padding and the text that sticks to the chip's end.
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

    /// The room `chip`'s title has, measured from the current layout. The
    /// chip's own width never moves where it starts: that is the end of the
    /// character before it, even when the chip has wrapped past it.
    static func room(for chip: ComposerReferenceChip, in textView: NSTextView, metrics: ComposerMarkdownMetrics) -> Room? {
        guard let layoutManager = textView.textLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let storage = textView.textStorage,
              let container = textView.textContainer,
              chip.range.length > 1, NSMaxRange(chip.range) <= storage.length
        else { return nil }
        let ns = storage.string as NSString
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
            guard let line = fragment.textLineFragments.first(where: { NSLocationInRange(offset, $0.characterRange) }) else { return nil }
            start = frame.minX + line.typographicBounds.minX + line.locationForCharacter(at: offset).x
                + typographicWidth(of: previous, in: storage)
        } else {
            start = frame.minX + (fragment.textLineFragments.first?.typographicBounds.minX ?? 0)
        }
        let style = storage.attribute(.paragraphStyle, at: trigger, effectiveRange: nil) as? NSParagraphStyle
        let freshStart = frame.minX - (style?.firstLineHeadIndent ?? 0) + (style?.headIndent ?? 0)

        let containerWidth = container.size.width > 0 ? container.size.width : textView.bounds.width
        let lineEnd = containerWidth - container.lineFragmentPadding
        // One point of slack, since the layout's advances aren't whole points.
        let taken = ReferenceChipMetrics(fontSize: metrics.fontSize).triggerKern(brand: chip.brand)
            + metrics.chipPadding + stickingWidth(after: chip.range, in: storage) + 1
        return Room(
            onLine: floor(lineEnd - start - taken),
            onFreshLine: floor(lineEnd - freshStart - taken)
        )
    }

    /// The width of the text right after a chip, up to the next space, which
    /// no line can break from it.
    private static func stickingWidth(after range: NSRange, in storage: NSTextStorage) -> CGFloat {
        let ns = storage.string as NSString
        let start = NSMaxRange(range)
        var end = start
        while end < ns.length, end - start < 40,
              let scalar = Unicode.Scalar(ns.character(at: end)),
              !CharacterSet.whitespacesAndNewlines.contains(scalar) {
            end += 1
        }
        return end > start ? typographicWidth(of: NSRange(location: start, length: end - start), in: storage) : 0
    }

    private static func typographicWidth(of range: NSRange, in storage: NSTextStorage) -> CGFloat {
        let line = CTLineCreateWithAttributedString(storage.attributedSubstring(from: range))
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }
}

/// Keeps each titled chip's width limit between restyles, so a chip keeps
/// its fit until its line changes, and refits chips after layout.
@MainActor
final class ComposerReferenceTitleFitter {
    /// A chip is known by its place among the titled chips and its title,
    /// which an edit elsewhere leaves alone where a range would shift.
    private struct Key: Hashable {
        var ordinal: Int
        var title: String
    }

    private var limits: [Key: CGFloat] = [:]
    private var isFitting = false
    private static let maxPasses = 8

    /// `chips` with the limits last fitted to them. Forgets the limits of
    /// chips no longer there.
    func applyingLimits(to chips: [ComposerReferenceChip]) -> [ComposerReferenceChip] {
        var ordinal = 0
        var kept: [Key: CGFloat] = [:]
        let limited = chips.map { chip in
            guard let title = chip.title else { return chip }
            let key = Key(ordinal: ordinal, title: title)
            ordinal += 1
            var chip = chip
            chip.titleWidthLimit = limits[key]
            kept[key] = limits[key]
            return chip
        }
        limits = kept
        return limited
    }

    /// Fits the titled chips in the paragraphs `range` touches, or in every
    /// paragraph when it is nil, and returns whether any limit changed.
    /// `restyle` applies the new limits and lays the text out again.
    ///
    /// A chip's width moves only the chips after it in its paragraph, so a
    /// pass settles the first chip that changed in each paragraph, and the
    /// next pass measures the ones after it against the new layout.
    @discardableResult
    func fit(_ textView: ComposerNSTextView, within range: NSRange?, metrics: ComposerMarkdownMetrics, restyle: () -> Void) -> Bool {
        guard !isFitting, textView.referenceChips.contains(where: { $0.title != nil }) else { return false }
        isFitting = true
        defer { isFitting = false }
        let minimum = ComposerReferenceTitleFit.minimumTitleEms * metrics.fontSize
        var changed = false
        for _ in 0..<Self.maxPasses {
            let ns = textView.string as NSString
            let scope = range.map { range in
                let location = min(range.location, ns.length)
                return ns.paragraphRange(for: NSRange(location: location, length: min(range.length, ns.length - location)))
            }
            var updates: [Key: CGFloat?] = [:]
            var settledParagraphs: Set<Int> = []
            var ordinal = 0
            for chip in textView.referenceChips {
                guard let title = chip.title else { continue }
                let key = Key(ordinal: ordinal, title: title)
                ordinal += 1
                if let scope, NSIntersectionRange(scope, chip.range).length == 0 { continue }
                let paragraph = ns.paragraphRange(for: NSRange(location: chip.range.location, length: 0)).location
                guard !settledParagraphs.contains(paragraph),
                      let room = ComposerReferenceTitleFit.room(for: chip, in: textView, metrics: metrics)
                else { continue }
                let font = textView.textStorage?.attribute(.font, at: NSMaxRange(chip.range) - 1, effectiveRange: nil) as? NSFont ?? metrics.body
                let natural = MarkdownComposerStyler.titleWidth(title, font: font)
                let limit = ComposerReferenceTitleFit.titleWidthLimit(natural: natural, room: room, minimum: minimum)
                guard limit != chip.titleWidthLimit else { continue }
                updates[key] = .some(limit)
                settledParagraphs.insert(paragraph)
            }
            guard !updates.isEmpty else { break }
            for (key, limit) in updates { limits[key] = limit }
            restyle()
            changed = true
        }
        return changed
    }
}
