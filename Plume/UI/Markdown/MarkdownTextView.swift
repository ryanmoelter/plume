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

    private func currentDecorationStructure() -> ComposerDecorations.Structure {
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
            decorations = markdownMetrics.map { self.decorations(metrics: $0, in: rect.union(visibleRect)) }
        }
        if var decorations, let markdownMetrics {
            decorations.referenceChips.removeAll { isSelected($0.range) }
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
        guard let selection = subviews.first(where: { $0 !== selectedChips }) else { return }
        selectedChipRanges = ranges
        selectedChips.frame = bounds
        addSubview(selectedChips, positioned: .above, relativeTo: selection)
    }

    fileprivate func drawSelectedChips(in rect: NSRect) {
        guard let markdownMetrics else { return }
        let chips = decorations(metrics: markdownMetrics, in: rect.union(visibleRect)).referenceChips.filter { isSelected($0.range) }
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
            super.insertText(string, replacementRange: replacementRange)
            let caret = selectedRange()
            if caret.length == 0, let result = ComposerFenceClosing.closing(in: self.string, caret: caret.location) {
                apply(result)
            }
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

    #if DEBUG
    /// The checkboxes a click in the visible area can toggle, for the debug
    /// control server.
    var visibleCheckboxes: [ComposerDecorations.Checkbox] {
        guard let markdownMetrics else { return [] }
        return decorations(metrics: markdownMetrics, in: visibleRect).checkboxes
    }

    /// The reference chips in the visible area, for the debug control server.
    var visibleReferenceChips: [ComposerDecorations.ReferenceChip] {
        guard let markdownMetrics else { return [] }
        return decorations(metrics: markdownMetrics, in: visibleRect).referenceChips
    }
    #endif

    override func mouseDown(with event: NSEvent) {
        if let markdownMetrics, editsMarkdown {
            let point = convert(event.locationInWindow, from: nil)
            let checkboxes = decorations(metrics: markdownMetrics, in: visibleRect).checkboxes
            if let hit = checkboxes.first(where: { $0.rect.insetBy(dx: -3, dy: -3).contains(point) }),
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

    override func draw(_ dirtyRect: NSRect) {
        (superview as? MarkdownTextView)?.drawSelectedChips(in: dirtyRect)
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
