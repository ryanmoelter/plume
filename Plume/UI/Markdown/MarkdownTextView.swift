import AppKit

/// An `NSTextView` that edits and presents markdown WYSIWYM: its text is
/// always plain markdown, `MarkdownComposerStyler` styles it, and
/// `ComposerDecorations` draws over hidden markers. Draws the placeholder
/// directly rather than via a second overlay view.
class MarkdownTextView: NSTextView {
    var placeholderText: String? {
        didSet { needsDisplay = true }
    }

    weak var markdownCoordinator: MarkdownTextCoordinator?

    /// Animates chips changing. Nil draws every change at once.
    weak var chipTransition: ComposerChipTransitioning?

    /// Slides lines an edit moved. Nil moves them at once.
    weak var lineMotion: ComposerLineMotionController?

    /// Whether the edit under way is one `apply(_:scrollsToSelection:)` makes.
    private var isApplyingMarkdownEdit = false

    /// The metrics markdown is presented with, or nil in command mode, which
    /// draws no decorations and edits as plain text.
    var markdownMetrics: ComposerMarkdownMetrics? {
        didSet { needsDisplay = true }
    }

    /// The text font. `font` reports the first character's, which is a
    /// hidden marker's 1 pt font when the text opens with a list or quote.
    var bodyFont: NSFont?

    var referenceChips: [ComposerReferenceChip] = [] {
        didSet {
            guard referenceChips != oldValue else { return }
            needsDisplay = true
            showSelectedChips()
            if textLayoutManager?.delegate == nil { textLayoutManager?.delegate = self }
        }
    }

    /// Off only while a chip transition captures what a chip draws over its wash.
    var drawsChipWashes = true

    /// Whether a drag is still changing the selection.
    private(set) var isDragSelecting = false

    private let referenceToolTips = ComposerReferenceToolTips()

    /// What the last draw spent finding decoration rects, in a debug build.
    /// Read by the keystroke benchmark.
    private(set) var lastDecorationCost: Duration = .zero

    /// Whether a width change or a restyle lays out the whole text. A long
    /// document turns it off and lays out only around what is visible.
    var laysOutWholeText = true

    /// Set when the width changed, which lays out the whole text on the next
    /// run-loop pass, at the end of a live resize, or at the next edit,
    /// whichever comes first. An animated width change then costs one
    /// layout per pass rather than one per frame change.
    private(set) var needsFullLayout = false

    /// A width change moves every line, and TextKit 2 then estimates the
    /// height of lines outside the viewport. An edit lays out only from its
    /// own line on, so it would place the caret and decorations against
    /// those estimates.
    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { chipTransition?.finish() }
        guard widthChanged, laysOutWholeText else { return }
        needsFullLayout = true
        guard !inLiveResize else { return }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(layOutAllTextIfNeeded), object: nil)
        perform(#selector(layOutAllTextIfNeeded), with: nil, afterDelay: 0)
    }

    @objc private func layOutAllTextIfNeeded() {
        if needsFullLayout { layOutAllText() }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        if needsFullLayout, laysOutWholeText { layOutAllText() }
    }

    /// Called after every whole-text layout.
    var didLayOutAllText: (() -> Void)?

    func layOutAllText() {
        needsFullLayout = false
        guard let textLayoutManager else { return }
        textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
        needsDisplay = true
        markdownCoordinator?.fitReferenceTitles(in: self, within: nil)
        didLayOutAllText?()
    }

    /// The visible rect and one more of its height below it, in text
    /// container coordinates: what a view that doesn't lay out its whole
    /// text keeps laid out.
    var visibleLayoutRect: CGRect {
        var rect = visibleRect
        rect.size.height *= 2
        return rect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
    }

    private var decorationStructure: (textVersion: Int, structure: ComposerDecorations.Structure)?
    private var editCount = 0

    /// Changes whenever the text does, so a cache keyed on it needs no
    /// compare of the whole text.
    var textVersion: Int {
        observeTextStorage()
        return editCount
    }
    private weak var observedTextStorage: NSTextStorage?

    /// What no edit has touched since the last `takeUnchangedEnds()`. Nil
    /// until the storage is observed, which asks for a full restyle.
    private var unchangedEnds: MarkdownComposerStyler.UnchangedEnds?

    /// The text's untouched ends since the last call, for an incremental
    /// restyle, and starts tracking again from here.
    func takeUnchangedEnds() -> MarkdownComposerStyler.UnchangedEnds? {
        let isObserving = observeTextStorage()
        defer { unchangedEnds = .all }
        return isObserving ? unchangedEnds : nil
    }

    /// Returns false when observing starts only now, so earlier edits went
    /// unseen.
    @discardableResult
    private func observeTextStorage() -> Bool {
        guard let textStorage else { return false }
        guard observedTextStorage !== textStorage else { return true }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(storageDidProcessEditing),
            name: NSTextStorage.didProcessEditingNotification,
            object: textStorage
        )
        observedTextStorage = textStorage
        // Edits before now went uncounted.
        editCount += 1
        decorationStructure = nil
        unchangedEnds = nil
        return false
    }

    func currentDecorationStructure() -> ComposerDecorations.Structure {
        let version = textVersion
        if let decorationStructure, decorationStructure.textVersion == version {
            return decorationStructure.structure
        }
        let structure = ComposerDecorations.Structure(text: string)
        decorationStructure = (version, structure)
        return structure
    }

    @objc private func storageDidProcessEditing(_ notification: Notification) {
        guard let textStorage, textStorage.editedMask.contains(.editedCharacters) else { return }
        editCount += 1
        unchangedEnds?.exclude(textStorage.editedRange, length: textStorage.length)
        let edited = textStorage.editedRange
        lineMotion?.textDidChange(.init(
            range: NSRange(location: edited.location, length: edited.length - textStorage.changeInLength),
            replacementLength: edited.length
        ))
    }

    private func decorations(metrics: ComposerMarkdownMetrics, in rect: NSRect) -> ComposerDecorations.Decorations {
        ComposerDecorations.rects(in: self, metrics: metrics, visibleRect: rect, structure: currentDecorationStructure())
    }

    /// Draws decorations and the placeholder here rather than in `draw(_:)`:
    /// overriding `draw(_:)` drops an `NSTextView` to TextKit 1, and the
    /// decorations read TextKit 2 layout. AppKit calls this before the glyphs
    /// even with `drawsBackground` off.
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        var decorations: ComposerDecorations.Decorations?
        lastDecorationCost = debugDuration {
            decorations = markdownMetrics.map { self.decorations(metrics: $0, in: withVisibleLines(rect)) }
        }
        if var decorations, let markdownMetrics {
            decorations.referenceChips.removeAll { isSelected($0.range) }
            if let lineMotion { decorations = lineMotion.still(decorations) }
            ComposerDecorations.draw(decorations, in: rect, metrics: markdownMetrics, drawsChipWashes: drawsChipWashes)
        }
        selectedChips.needsDisplay = true
        referenceToolTips.update(decorations?.referenceChips ?? [], in: self)
        guard let placeholderText, let font = self.font else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.placeholderTextColor,
        ]
        let origin = NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height)
        placeholderText.draw(at: origin, withAttributes: attributes)
    }

    /// The decorations of the lines `rect` shows.
    func decorations(in rect: NSRect) -> ComposerDecorations.Decorations {
        markdownMetrics.map { decorations(metrics: $0, in: rect) } ?? .init()
    }

    func drawMovingDecorations(in band: NSRect) {
        guard let markdownMetrics else { return }
        var decorations = decorations(metrics: markdownMetrics, in: withVisibleLines(band)).moving(in: band)
        if let lineMotion { decorations = lineMotion.withoutFadingMarks(decorations) }
        decorations.referenceChips.removeAll { isSelected($0.range) }
        ComposerDecorations.draw(decorations, in: band, metrics: markdownMetrics, drawsChipWashes: drawsChipWashes)
    }

    /// What the scroll view shows. `visibleRect` grows while sliding lines
    /// may draw past the text view.
    var scrolledRect: CGRect { enclosingScrollView?.documentVisibleRect ?? visibleRect }

    /// The top of the text TextKit has laid out for the viewport, or of what
    /// shows if the viewport hasn't followed a scroll up yet. Reading anything
    /// above it replaces estimated heights with real ones, which moves the
    /// visible lines.
    var laidOutTop: CGFloat {
        let shown = scrolledRect.minY
        guard let layoutManager = textLayoutManager, let start = layoutManager.textViewportLayoutController.viewportRange?.location,
              let fragment = layoutManager.textLayoutFragment(for: start)
        else { return shown }
        // A rect that starts right at its edge takes in the paragraph above.
        let top = fragment.layoutFragmentFrame.minY + textContainerOrigin.y + 1
        // An estimated height can leave a gap above the first paragraph.
        return top < shown + fragment.layoutFragmentFrame.height ? top : shown
    }

    /// In the text container's coordinates. Reaches past the bottom while
    /// lines slide, so the ones an edit pushed out of view are still drawn.
    override func viewportBounds(for textViewportLayoutController: NSTextViewportLayoutController) -> CGRect {
        let bounds = super.viewportBounds(for: textViewportLayoutController)
        guard let lineMotion, lineMotion.isRunning else { return bounds }
        let origin = textContainerOrigin.y
        var lines = belowLaidOutTop(bounds.offsetBy(dx: 0, dy: origin))
        lines.size.height += lineMotion.reachBelow
        return lines.offsetBy(dx: 0, dy: -origin)
    }

    private func withVisibleLines(_ rect: CGRect) -> CGRect {
        let union = rect.union(visibleRect)
        return lineMotion?.isRunning == true ? belowLaidOutTop(union) : union
    }

    private func belowLaidOutTop(_ rect: CGRect) -> CGRect {
        let cut = max(0, laidOutTop - rect.minY)
        return CGRect(x: rect.minX, y: rect.minY + cut, width: rect.width, height: max(0, rect.height - cut))
    }

    override func layout() {
        super.layout()
        lineMotion?.textViewDidLayout()
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else { return false }
        if isApplyingMarkdownEdit || mayMoveLines(replacing: affectedCharRange, with: replacementString) {
            lineMotion?.prepare()
        } else {
            lineMotion?.cancelPrepared()
        }
        return true
    }

    private func mayMoveLines(replacing range: NSRange, with replacement: String?) -> Bool {
        guard let replacement, editsMarkdown else { return false }
        return ComposerLineMotion.mayChangeStyle(at: range.location, replacing: range.length, with: replacement, in: string as NSString)
    }

    override func didChangeText() {
        super.didChangeText()
        lineMotion?.settle()
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        guard let lineMotion else { return super.scrollRangeToVisible(range) }
        lineMotion.whileClipping { super.scrollRangeToVisible(range) }
    }

    // MARK: - Selected chips

    private let selectedChips = SelectedChipsView()
    private var selectedChipRanges: [NSRange] = []

    private func isSelected(_ range: NSRange) -> Bool {
        selectedRanges.contains { NSIntersectionRange($0.rangeValue, range).length > 0 }
    }

    /// Moves the chips the selection covers between this view's background
    /// and `selectedChips`.
    func showSelectedChips() {
        let ranges = referenceChips.map(\.range).filter(isSelected)
        guard ranges != selectedChipRanges else { return }
        needsDisplay = true
        guard !ranges.isEmpty else {
            selectedChipRanges = []
            return selectedChips.removeFromSuperview()
        }
        // TextKit 2's lowest view paints the selection, and the ones above it the text.
        guard let selection = subviews.first(where: { $0 !== selectedChips && !($0 is ComposerMotionView) }) else { return }
        selectedChipRanges = ranges
        selectedChips.frame = bounds
        addSubview(selectedChips, positioned: .above, relativeTo: selection)
    }

    /// Gives the selected chips in each of `bands` a view that can slide.
    func slideSelectedChips(in bands: [CGRect]) {
        selectedChips.slidingBands = selectedChipRanges.isEmpty ? [] : bands
    }

    /// `isSliding` picks the chips in `rect`, a sliding band. Otherwise the
    /// chips outside every sliding band draw.
    fileprivate func drawSelectedChips(in rect: NSRect, isSliding: Bool) {
        guard let markdownMetrics else { return }
        let found = decorations(metrics: markdownMetrics, in: withVisibleLines(rect))
        let drawn = isSliding ? found.moving(in: rect) : found.still(outside: selectedChips.slidingBands)
        let chips = drawn.referenceChips.filter { isSelected($0.range) }
        ComposerDecorations.draw(.init(referenceChips: chips), in: rect, metrics: markdownMetrics, drawsChipWashes: drawsChipWashes)
    }

    // MARK: - Markdown editing

    var editsMarkdown: Bool {
        markdownMetrics != nil && !hasMarkedText()
    }

    override func insertNewline(_ sender: Any?) {
        guard editsMarkdown, let result = ComposerMarkdownEditing.newline(in: string, selection: selectedRange()) else {
            super.insertNewline(sender)
            return
        }
        apply(result)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard editsMarkdown, replacementRange.location == NSNotFound, let typed = string as? String else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        if typed == "`" || typed == "~" {
            func insertFence() {
                super.insertText(string, replacementRange: replacementRange)
                let caret = selectedRange()
                if caret.length == 0, let result = ComposerFenceClosing.closing(in: self.string, caret: caret.location) {
                    apply(result)
                }
            }
            if let lineMotion { lineMotion.group(insertFence) } else { insertFence() }
            return
        }
        guard typed == " ", let result = ComposerMarkdownEditing.insertSpace(in: self.string, selection: selectedRange()) else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        // The space goes in unrecorded, so undo takes back only the
        // conversion and leaves the typed marker as text.
        breakUndoCoalescing()
        undoManager?.disableUndoRegistration()
        super.insertText(string, replacementRange: replacementRange)
        undoManager?.enableUndoRegistration()
        apply(result)
    }

    override func insertTab(_ sender: Any?) {
        guard editsMarkdown, let result = ComposerMarkdownEditing.indent(in: string, selection: selectedRange()) else {
            super.insertTab(sender)
            return
        }
        apply(result)
    }

    override func insertBacktab(_ sender: Any?) {
        if !handleShiftTab() { super.insertBacktab(sender) }
    }

    /// Returns whether Shift-Tab was handled; false leaves it to `NSTextView`.
    func handleShiftTab() -> Bool {
        guard editsMarkdown, let result = ComposerMarkdownEditing.outdent(in: string, selection: selectedRange()) else {
            return false
        }
        apply(result)
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard editsMarkdown, window?.firstResponder === self,
              let style = ComposerInlineFormatting.Style(
                  characters: event.charactersIgnoringModifiers,
                  flags: event.modifierFlags,
                  bindings: AppSettings.shared.shortcutBindings
              ),
              let result = ComposerInlineFormatting.apply(style, in: string, selection: selectedRange())
        else { return super.performKeyEquivalent(with: event) }
        apply(result)
        return true
    }

    override func deleteBackward(_ sender: Any?) {
        guard editsMarkdown, let result = ComposerMarkdownEditing.deleteBackward(in: string, selection: selectedRange()) else {
            super.deleteBackward(sender)
            return
        }
        apply(result)
    }

    /// ⌘V routes here for every flavor. A URL pasted over selected text
    /// links it rather than replacing it.
    override func readSelection(from pasteboard: NSPasteboard) -> Bool {
        if editsMarkdown, let pasted = pasteboard.string(forType: .string),
           let result = ComposerInlineFormatting.pasteLink(pasted, in: string, selection: selectedRange(), nestsInLinks: nestsPastedLinks) {
            apply(result)
            return true
        }
        return readSelectionWithoutLinkPaste(from: pasteboard)
    }

    /// Whether a URL pasted over part of a link makes a link inside it.
    var nestsPastedLinks: Bool { true }

    /// What ⌘V does when it isn't linking selected text.
    func readSelectionWithoutLinkPaste(from pasteboard: NSPasteboard) -> Bool {
        super.readSelection(from: pasteboard)
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard editsMarkdown, type == .string, let pasted = pasteboard.string(forType: .string),
              let result = ComposerMarkdownEditing.paste(pasted, in: string, selection: selectedRange())
        else { return super.readSelection(from: pasteboard, type: type) }
        apply(result)
        return true
    }

    /// The checkboxes a click in the visible area can toggle.
    var visibleCheckboxes: [ComposerDecorations.Checkbox] {
        guard let markdownMetrics else { return [] }
        return decorations(metrics: markdownMetrics, in: scrolledRect).checkboxes
    }

    #if DEBUG
    /// The reference chips in the visible area, for the debug control server.
    var visibleReferenceChips: [ComposerDecorations.ReferenceChip] {
        guard let markdownMetrics else { return [] }
        return decorations(metrics: markdownMetrics, in: scrolledRect).referenceChips
    }
    #endif

    override func mouseDown(with event: NSEvent) {
        if editsMarkdown {
            let point = convert(event.locationInWindow, from: nil)
            if let hit = visibleCheckboxes.first(where: { $0.rect.insetBy(dx: -3, dy: -3).contains(point) }),
               let result = ComposerMarkdownEditing.toggleCheckbox(hit.box, in: string, selection: selectedRange()) {
                apply(result, scrollsToSelection: false)
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        isDragSelecting = stillSelectingFlag
        defer {
            showSelectedChips()
            chipTransition?.selectionDidChange(selectedRanges)
            if lineMotion?.isRunning == true { needsLayout = true }
            if !stillSelectingFlag { markdownCoordinator?.dragSelectionDidEnd() }
        }
        guard editsMarkdown, !stillSelectingFlag, ranges.count == 1, let proposed = ranges.first?.rangeValue else {
            super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
            return
        }
        let previous = selectedRanges.first?.rangeValue
        let snapped = ComposerReferenceChip.snappedSelection(
            ComposerMarkdownEditing.snappedSelection(proposed, previous: previous, in: MarkdownLineStructure.lines(in: string)),
            previous: previous,
            titledChips: referenceChips.filter { $0.title != nil }.map(\.range)
        )
        super.setSelectedRanges([NSValue(range: snapped)], affinity: affinity, stillSelecting: stillSelectingFlag)
    }

    /// Replaces only the span that differs, as one undoable change, so undo
    /// restores exactly what the key changed.
    func apply(_ result: ComposerMarkdownEditing.Result, scrollsToSelection: Bool = true) {
        let old = string as NSString
        let new = result.text as NSString
        var prefix = 0
        let shorter = min(old.length, new.length)
        while prefix < shorter, old.character(at: prefix) == new.character(at: prefix) {
            prefix += 1
        }
        var suffix = 0
        while suffix < shorter - prefix,
              old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) {
            suffix += 1
        }
        let range = NSRange(location: prefix, length: old.length - prefix - suffix)
        let replacement = new.substring(with: NSRange(location: prefix, length: new.length - prefix - suffix))
        if range.length > 0 || !replacement.isEmpty {
            breakUndoCoalescing()
            isApplyingMarkdownEdit = true
            defer { isApplyingMarkdownEdit = false }
            guard shouldChangeText(in: range, replacementString: replacement) else { return }
            textStorage?.replaceCharacters(in: range, with: replacement)
            didChangeText()
        }
        setSelectedRange(result.selection)
        // Typing scrolls to the caret inside `insertText`; an edit made
        // through the text storage has to ask.
        if scrollsToSelection {
            scrollRangeToVisible(result.selection)
        }
        breakUndoCoalescing()
    }
}

/// Draws the chips the selection covers. The selection paints over what
/// `drawBackground` draws, in an opaque gray while the window isn't key.
private final class SelectedChipsView: NSView {
    init() {
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Where lines slide. Each has a subview that slides with them and
    /// draws their chips.
    var slidingBands: [CGRect] = [] {
        didSet {
            if slidingBands != oldValue {
                while subviews.count > slidingBands.count { subviews.last?.removeFromSuperview() }
                while subviews.count < slidingBands.count { addSubview(SlidingChipsView()) }
                needsDisplay = true
            }
            for (view, band) in zip(subviews, slidingBands) {
                view.frame = band
                view.needsDisplay = true
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        (superview as? MarkdownTextView)?.drawSelectedChips(in: dirtyRect, isSliding: false)
    }
}

private final class SlidingChipsView: NSView {
    init() {
        super.init(frame: .zero)
        // Its slide goes on before the window would give it a layer.
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let textView = superview?.superview as? MarkdownTextView, let context = NSGraphicsContext.current?.cgContext else { return }
        context.translateBy(x: -frame.minX, y: -frame.minY)
        textView.drawSelectedChips(in: frame, isSliding: true)
    }
}

/// A titled chip's token is hidden, and still has characters a line can break
/// at. The end of a chip that almost fits would wrap alone.
extension MarkdownTextView: NSTextLayoutManagerDelegate {
    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        shouldBreakLineBefore location: any NSTextLocation,
        hyphenating: Bool
    ) -> Bool {
        guard !referenceChips.isEmpty, let contentManager = textLayoutManager.textContentManager else { return true }
        return mayBreakLine(before: contentManager.offset(from: textLayoutManager.documentRange.location, to: location))
    }

    func mayBreakLine(before location: Int) -> Bool {
        !referenceChips.contains {
            $0.title != nil && location > $0.range.location && location < NSMaxRange($0.range)
        }
    }
}

/// How long `body` took in a debug build, and zero in a release build, so
/// both builds run the same code around it.
func debugDuration(_ body: () -> Void) -> Duration {
    #if DEBUG
    ContinuousClock().measure(body)
    #else
    body()
    return .zero
    #endif
}
