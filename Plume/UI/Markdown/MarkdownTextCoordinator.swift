import AppKit

/// Styles a `MarkdownTextView` as its text changes: restyles the lines an
/// edit touched, lays them out, and keeps spell checking out of code.
/// Subclasses add what their text is bound to.
@MainActor
class MarkdownTextCoordinator: NSObject, NSTextViewDelegate {
    weak var textView: MarkdownTextView?
    private(set) var fontSize: CGFloat = 0
    var placeholder = ""
    var recognizedSlashCommandNames: Set<String> = []
    var recognizedDollarCommandNames: Set<String> = []
    var recognizedSkillNames: Set<String> = []
    var isCommandMode = false
    var accentTint: SidebarTint?
    var isActive = true
    /// The mention token being searched, drawn in the accent color.
    var activeMention: NSRange?
    /// Its own, so replacing the text from outside can drop steps recorded
    /// against the old text without touching the window's.
    private let undoManager = UndoManager()

    override init() {
        super.init()
        let center = NotificationCenter.default
        for name in [Notification.Name.NSUndoManagerWillUndoChange, .NSUndoManagerWillRedoChange] {
            center.addObserver(self, selector: #selector(undoWillChangeText), name: name, object: undoManager)
        }
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            center.addObserver(self, selector: #selector(undoDidChangeText), name: name, object: undoManager)
        }
    }

    @objc private func undoWillChangeText(_ notification: Notification) {
        settledTextVersion = textView?.textVersion
        textView?.lineMotion?.prepare()
    }

    /// NSTextView undoes a change in its text storage without calling
    /// `didChangeText()`, which would leave the text unstyled and whatever
    /// it is bound to with the text from before the undo.
    @objc private func undoDidChangeText(_ notification: Notification) {
        guard let textView, textView.textVersion != settledTextVersion else { return }
        textView.didChangeText()
    }

    /// The text version last styled by `textDidChange(_:)`, or the one an
    /// undo starts from.
    private var settledTextVersion: Int?

    /// Called when the text's laid-out height may have changed.
    func contentDidReflow() {}

    /// The reference chips to draw for `text`. Asked on every restyle.
    func referenceChips(in text: String, caret: NSRange) -> [ComposerReferenceChip] {
        []
    }

    /// Called on an edit with the new text, before it is restyled.
    func textDidChange(to newText: String, in textView: NSTextView) {}

    /// Called on an edit once the new text is styled and laid out.
    func textDidSettle(in textView: NSTextView) {}

    /// Styles for a change from outside a keystroke. A new text, font size,
    /// body font or accent restyles every line; any other change restyles
    /// only the lines it touches. `caret` replaces the selection, and the
    /// styling reads it: a chip the caret is in stays plain text.
    func apply(text: String, fontSize: CGFloat, to textView: NSTextView, caret: Int? = nil) {
        let bodyFont = isCommandMode
            ? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            : NSFont.composerBody(ofSize: fontSize)
        let isWholeText = textView.string != text || self.fontSize != fontSize
            || (textView as? MarkdownTextView)?.bodyFont != bodyFont
        if isWholeText {
            (textView as? MarkdownTextView)?.chipTransition?.finish()
            (textView as? MarkdownTextView)?.lineMotion?.finish()
        }
        self.fontSize = fontSize
        var selectedRanges = textView.selectedRanges
        if textView.string != text {
            textView.string = text
            undoManager.removeAllActions()
        }
        if let caret {
            selectedRanges = [NSValue(range: NSRange(location: min(caret, (text as NSString).length), length: 0))]
        }
        // Setting the font resets every character's font, so it happens
        // only when everything is restyled anyway.
        if isWholeText {
            textView.font = bodyFont
        }
        (textView as? MarkdownTextView)?.bodyFont = bodyFont
        textView.typingAttributes = [.font: bodyFont, .foregroundColor: NSColor.labelColor]
        let accent = ThemeChrome.accentNSColor(isActive: isActive)
        textView.insertionPointColor = accent
        textView.selectedTextAttributes = [.backgroundColor: accent.withAlphaComponent(0.3)]
        if !isWholeText, caret == nil, deferRestyleDuringDrag(of: textView) { return }
        style(textView, text: text, caret: selectedRanges.first?.rangeValue ?? textView.selectedRange(), accent: accent, incrementally: !isWholeText)
        (textView as? MarkdownTextView)?.markdownMetrics = isCommandMode ? nil : ComposerMarkdownMetrics(fontSize: fontSize)
        if isWholeText {
            layOutAllText(in: textView)
        } else {
            layOutRestyledText(in: textView)
        }
        textView.selectedRanges = selectedRanges
        updatePlaceholderVisibility(textView)
        if let markdown = textView as? MarkdownTextView { markdown.chipTransition?.chipsDidSettle(in: markdown) }
    }

    /// A restyle invalidates every line's layout, and TextKit 2 then
    /// estimates the height of lines outside the viewport. Scrolling to the
    /// caret and placing decorations against those estimates lands them in
    /// the wrong place, so the whole text is laid out for real — or, in a
    /// view that doesn't lay out its whole text, everything around what is
    /// visible.
    private func layOutAllText(in textView: NSTextView) {
        if let markdown = textView as? MarkdownTextView {
            guard markdown.laysOutWholeText else { return layOutVisibleText(in: markdown) }
            return markdown.layOutAllText()
        }
        guard let layoutManager = textView.textLayoutManager else { return }
        layoutManager.ensureLayout(for: layoutManager.documentRange)
    }

    private func layOutVisibleText(in textView: MarkdownTextView) {
        guard let layoutManager = textView.textLayoutManager else { return }
        layoutManager.ensureLayout(for: textView.visibleLayoutRect)
        textView.needsDisplay = true
        fitReferenceTitles(in: textView, within: nil)
    }

    /// Lays out from the first line the last restyle touched to the end:
    /// lines above it kept their layout, and lines below it moved. A view
    /// that doesn't lay out its whole text stops below what is visible.
    private func layOutRestyledText(in textView: NSTextView) {
        if (textView as? MarkdownTextView)?.needsFullLayout == true { return layOutAllText(in: textView) }
        guard let restyled = styleSnapshot?.restyled else {
            if styleSnapshot == nil { layOutAllText(in: textView) }
            return
        }
        guard let layoutManager = textView.textLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let start = contentManager.location(layoutManager.documentRange.location, offsetBy: restyled.location),
              let range = NSTextRange(location: start, end: restyledLayoutEnd(in: textView, layoutManager: layoutManager))
        else { return layOutAllText(in: textView) }
        layoutManager.ensureLayout(for: range)
        fitReferenceTitles(in: textView, within: restyled)
    }

    private func restyledLayoutEnd(in textView: NSTextView, layoutManager: NSTextLayoutManager) -> NSTextLocation {
        let documentEnd = layoutManager.documentRange.endLocation
        guard let markdown = textView as? MarkdownTextView, !markdown.laysOutWholeText else { return documentEnd }
        let bottom = CGPoint(x: 0, y: markdown.visibleLayoutRect.maxY)
        return layoutManager.liveFragment(at: bottom)?.rangeInElement.endLocation ?? documentEnd
    }

    private let titleFitter = ComposerReferenceTitleFitter()

    /// Fits titled chips to their lines, once the text is laid out.
    func fitReferenceTitles(in textView: NSTextView, within range: NSRange?) {
        guard let metrics = (textView as? MarkdownTextView)?.markdownMetrics,
              let chips = titleFitter.fit(textView, within: range, metrics: metrics)
        else { return }
        styleSnapshot = styleSnapshot?.replacingReferences(chips)
        textView.needsDisplay = true
        contentDidReflow()
    }

    /// What the last restyle styled from, so the next can restyle only
    /// the lines that changed.
    private var styleSnapshot: MarkdownComposerStyler.Snapshot?

    /// `animatesChips` lets a chip change animate. Otherwise a change ends
    /// any animation running.
    private func style(_ textView: NSTextView, text: String, caret: NSRange, accent: NSColor, incrementally: Bool = true, animatesChips: Bool = false) {
        let chips = titleFitter.applyingLimits(to: referenceChips(in: text, caret: caret), in: text)
        if let markdown = textView as? MarkdownTextView, let transition = markdown.chipTransition, transition.isEnabled,
           markdown.referenceChips != chips {
            // A chip transition draws the final layout, without the slides.
            if animatesChips, markdown.lineMotion?.isRunning != true {
                transition.chipsWillChange(from: markdown.referenceChips, to: chips, in: markdown)
            } else {
                transition.chipsWillChangeAtOnce(from: markdown.referenceChips, to: chips)
            }
        }
        let unchanged = (textView as? MarkdownTextView)?.takeUnchangedEnds()
        styleSnapshot = MarkdownComposerStyler.style(
            textView.textStorage!,
            text: text,
            fontSize: fontSize,
            recognizedSlashCommandNames: recognizedSlashCommandNames,
            recognizedDollarCommandNames: recognizedDollarCommandNames,
            recognizedSkillNames: recognizedSkillNames,
            isCommandMode: isCommandMode,
            accent: accent,
            references: chips,
            activeMention: activeMention,
            after: incrementally ? styleSnapshot : nil,
            unchanged: unchanged
        )
        (textView as? MarkdownTextView)?.referenceChips = chips
    }

    /// Re-styles in place for a change that is not an edit: a lookup
    /// answering, or the caret leaving a reference.
    func restyle() {
        guard let textView, !textView.hasMarkedText(), !deferRestyleDuringDrag(of: textView) else { return }
        let selectedRanges = textView.selectedRanges
        style(textView, text: textView.string, caret: textView.selectedRange(), accent: ThemeChrome.accentNSColor(isActive: isActive), animatesChips: true)
        layOutRestyledText(in: textView)
        textView.selectedRanges = selectedRanges
        textView.needsDisplay = true
        contentDidReflow()
        textView.chipTransition?.chipsDidSettle(in: textView)
    }

    /// The text version a restyle waits on until the drag ends.
    private var deferredRestyle: Int?

    /// A drag's live selection snaps to no chip until it ends, so a restyle
    /// during one would take a chip it ends inside for a link being edited.
    private func deferRestyleDuringDrag(of textView: NSTextView) -> Bool {
        guard let markdown = textView as? MarkdownTextView, markdown.isDragSelecting, !markdown.referenceChips.isEmpty else {
            return false
        }
        deferredRestyle = markdown.textVersion
        return true
    }

    func dragSelectionDidEnd() {
        guard let version = deferredRestyle else { return }
        deferredRestyle = nil
        // An edit since then restyled already.
        if (textView as? MarkdownTextView)?.textVersion == version { restyle() }
    }

    func updatePlaceholderVisibility(_ textView: NSTextView) {
        (textView as? MarkdownTextView)?.placeholderText = textView.string.isEmpty ? placeholder : nil
    }

    // MARK: NSTextViewDelegate

    func undoManager(for view: NSTextView) -> UndoManager? {
        undoManager
    }

    /// What the last keystroke's restyle and layout cost, in a debug
    /// build. Read by the keystroke benchmark.
    private(set) var lastKeystrokeCost = KeystrokeCost()

    struct KeystrokeCost {
        var restyle: Duration = .zero
        var layout: Duration = .zero
    }

    func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView else { return }
        settledTextVersion = (textView as? MarkdownTextView)?.textVersion
        let newText = textView.string
        textDidChange(to: newText, in: textView)
        lastKeystrokeCost.restyle = debugDuration {
            style(textView, text: newText, caret: textView.selectedRange(), accent: ThemeChrome.accentNSColor(isActive: isActive), animatesChips: true)
        }
        lastKeystrokeCost.layout = debugDuration {
            layOutRestyledText(in: textView)
        }
        updatePlaceholderVisibility(textView)
        // A decoration can span lines the edit didn't touch, like a quote
        // bar or a code box.
        textView.needsDisplay = true
        contentDidReflow()
        textDidSettle(in: textView)
        if let markdown = textView as? MarkdownTextView { markdown.chipTransition?.chipsDidSettle(in: markdown) }
    }

    func textViewDidChangeSelection(_ notification: Notification) {}

    /// Typing right after a hidden marker or a chip's padding would
    /// otherwise inherit its clear color or kern, which shows while marked
    /// text is composed and before the next restyle.
    func textView(
        _ textView: NSTextView,
        shouldChangeTypingAttributes oldTypingAttributes: [String: Any],
        toAttributes newTypingAttributes: [NSAttributedString.Key: Any]
    ) -> [NSAttributedString.Key: Any] {
        var attributes = newTypingAttributes
        attributes[.kern] = nil
        attributes[.strikethroughStyle] = nil
        attributes[.foregroundColor] = NSColor.labelColor
        return attributes
    }

    // MARK: Text checking

    /// Spell checking skips code. Both routes to a red underline are
    /// covered: the text-checking API, which asks before and after it
    /// runs, and the indicator itself, which the text view sets through
    /// `shouldSetSpellingState`.
    func textView(
        _ view: NSTextView,
        willCheckTextIn range: NSRange,
        options: [NSSpellChecker.OptionKey: Any],
        types checkingTypes: UnsafeMutablePointer<NSTextCheckingTypes>
    ) -> [NSSpellChecker.OptionKey: Any] {
        if ComposerCodeRanges.isEntirelyCode(range, codeRanges: codeRanges(of: view)) {
            let spellingAndGrammar = NSTextCheckingResult.CheckingType.spelling.rawValue
                | NSTextCheckingResult.CheckingType.grammar.rawValue
            checkingTypes.pointee &= ~spellingAndGrammar
        }
        return options
    }

    func textView(
        _ view: NSTextView,
        didCheckTextIn range: NSRange,
        types checkingTypes: NSTextCheckingTypes,
        options: [NSSpellChecker.OptionKey: Any],
        results: [NSTextCheckingResult],
        orthography: NSOrthography,
        wordCount: Int
    ) -> [NSTextCheckingResult] {
        ComposerCodeRanges.removingCodeResults(results, codeRanges: codeRanges(of: view))
    }

    func textView(_ textView: NSTextView, shouldSetSpellingState value: Int, range: NSRange) -> Int {
        ComposerCodeRanges.intersectsCode(range, codeRanges: codeRanges(of: textView)) ? 0 : value
    }

    /// Text checking asks range by range, so the spans are parsed once
    /// per version of the text rather than once per question.
    private var cachedCodeRanges: (view: ObjectIdentifier, version: Int, ranges: [NSRange])?

    private func codeRanges(of view: NSTextView) -> [NSRange] {
        guard let markdown = view as? MarkdownTextView else { return ComposerCodeRanges.codeRanges(in: view.string) }
        let key = (ObjectIdentifier(markdown), markdown.textVersion)
        if let cachedCodeRanges, cachedCodeRanges.view == key.0, cachedCodeRanges.version == key.1 {
            return cachedCodeRanges.ranges
        }
        let ranges = ComposerCodeRanges.codeRanges(in: view.string)
        cachedCodeRanges = (key.0, key.1, ranges)
        return ranges
    }
}
