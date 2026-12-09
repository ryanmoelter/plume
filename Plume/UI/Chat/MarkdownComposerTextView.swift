import AppKit
import SwiftUI

/// A WYSIWYM-styled multiline text editor for the chat composer.
///
/// Wraps `NSTextView` because `TextField` cannot style ranges of its own
/// text. `MarkdownHighlighter` finds the spans; this view only applies them
/// as attributes on `NSTextStorage` — the bound `String` is always exactly
/// what the user typed. Hidden markers keep their characters, and
/// `ComposerDecorations` draws over them.
///
/// Grows with its content from `minLines` up to `maxLines` or a third of
/// the window, whichever is taller, scrolling internally beyond that.
struct MarkdownComposerTextView: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var fontSize: CGFloat
    /// Mirrors first-responder status, and claims it when it turns true.
    ///
    /// Only the change to true claims, never a value that stays true. On
    /// macOS 27 an update can still read `true` after the composer resigned
    /// and wrote `false`, and a claim then would take focus back from the
    /// field the user just clicked.
    ///
    /// A plain binding rather than `FocusState`, on purpose. SwiftUI answers a
    /// programmatic `false` on a `.focused` binding by resigning whatever is
    /// first responder at that moment. During a click on selectable text that
    /// is the field editor whose mouse-tracking loop is still running, and
    /// detaching it mid-loop spins the main thread forever (PLUME-106).
    var isFocused: Binding<Bool>
    var sendKey: ComposerSendKey
    var onSend: () -> Void
    /// Called on ⌥↩, when the caller has a third action for it. Nil (the
    /// default) leaves ⌥↩ inserting a newline as it otherwise would.
    var onOptionReturn: (() -> Void)?
    /// Called on every keystroke, so the composer can react to the text
    /// without the text itself flowing through SwiftUI state per character.
    var onTextChange: (String) -> Void = { _ in }
    /// Called whenever the caret moves, from typing or arrow-key navigation
    /// alike — the slash-command autocomplete needs the caret's position,
    /// not just the text.
    var onCaretChange: (Int) -> Void = { _ in }
    /// Set by the caller to move the caret to a specific UTF-16 offset (e.g.
    /// after accepting a slash command); cleared once applied. Ordinary
    /// typing and arrow-key navigation never touch this — `apply(text:...)`
    /// otherwise preserves the existing selection across an external text
    /// change, which is the behavior this binding overrides.
    var pendingCaretLocation: Binding<Int?> = .constant(nil)
    /// Set to steer arrow/Tab/Escape/Return into the slash-command list
    /// while it's showing; nil (the default) leaves every key as-is.
    var autocompleteHandler: ComposerAutocompleteHandler?
    /// Called on Up when the composer is empty, to recall a queued message
    /// for editing. Nil when there's nothing queued.
    var onEditQueuedMessage: (() -> Void)?
    /// Called on Page Up (true) and Page Down (false), to page the transcript
    /// above the composer. Nil leaves the keys scrolling the composer.
    var onPageScroll: ((_ up: Bool) -> Void)?
    /// Called on Esc the slash-command list didn't take, with its modifiers.
    /// Returns whether it consumed the key; false leaves Esc to `NSTextView`.
    var onEscape: ((NSEvent.ModifierFlags) -> Bool)?
    /// Called on Shift-Tab when nothing else claims it. Nil leaves the key to
    /// `NSTextView`.
    var onTogglePlanMode: (() -> Void)?
    /// Names of the session's known slash commands, so a recognized leading
    /// `/name` token can be tinted as the user types it.
    var recognizedSlashCommandNames: Set<String> = []
    var recognizedSkillNames: Set<String> = []
    /// Called with images dropped on or pasted into the composer. Nil leaves
    /// both gestures to `NSTextView`.
    var onAttachImages: (([ChatImage]) -> Void)?
    /// Whether the draft is a shell command rather than a message: the whole
    /// field turns monospaced and no markdown is styled.
    var isCommandMode = false
    /// Called on Delete in an empty composer, so command mode can be left the
    /// way it was entered.
    var onDeleteBackwardWhenEmpty: (() -> Void)?
    var verticalInset: CGFloat = MarkdownComposerTextView.defaultVerticalInset
    /// Read in the caller's body so a change in settings re-runs
    /// `updateNSView`, which an `NSTextStorage` attribute would not.
    var accentTint: SidebarTint? = AppSettings.shared.accentTint
    /// Where references in the draft are looked up. Nil draws no chips.
    var referenceResolver: ComposerReferenceResolver?
    var referencePalette: ReferenceChipPalette?
    /// The mention token being searched, drawn in the accent color. Nil
    /// while no mention menu is open.
    var activeMention: NSRange?
    /// Set on the `NSTextView` itself, which a SwiftUI identifier never reaches.
    var accessibilityIdentifier: String?

    static let minLines: CGFloat = 1
    static let maxLines: CGFloat = 8
    static let defaultVerticalInset: CGFloat = 9

    func makeNSView(context: Context) -> ScrollableComposerTextView {
        context.coordinator.isUpdatingView = true
        defer { context.coordinator.isUpdatingView = false }
        let view = ScrollableComposerTextView()
        context.coordinator.host = view
        let textView = view.composerTextView
        textView.delegate = context.coordinator
        textView.composerCoordinator = context.coordinator
        context.coordinator.textView = textView
        context.coordinator.recognizedSlashCommandNames = recognizedSlashCommandNames
        context.coordinator.recognizedSkillNames = recognizedSkillNames
        context.coordinator.isCommandMode = isCommandMode
        context.coordinator.accentTint = accentTint
        context.coordinator.isActive = context.environment.appearsActive
        context.coordinator.referenceResolver = referenceResolver
        context.coordinator.referencePalette = referencePalette
        context.coordinator.activeMention = activeMention
        context.coordinator.apply(text: text, fontSize: fontSize, to: textView)
        view.setVerticalInset(verticalInset)
        textView.setAccessibilityIdentifier(accessibilityIdentifier)
        return view
    }

    func updateNSView(_ view: ScrollableComposerTextView, context: Context) {
        context.coordinator.isUpdatingView = true
        defer { context.coordinator.isUpdatingView = false }
        let textView = view.composerTextView
        context.coordinator.onSend = onSend
        context.coordinator.placeholder = placeholder
        context.coordinator.onTextChange = onTextChange
        context.coordinator.onCaretChange = onCaretChange
        textView.sendKey = sendKey
        textView.autocompleteHandler = autocompleteHandler
        textView.onEditQueuedMessage = onEditQueuedMessage
        textView.onPageScroll = onPageScroll
        textView.onEscape = onEscape
        textView.onTogglePlanMode = onTogglePlanMode
        textView.onOptionReturn = onOptionReturn
        textView.onAttachImages = onAttachImages
        textView.onDeleteBackwardWhenEmpty = onDeleteBackwardWhenEmpty
        textView.setAccessibilityIdentifier(accessibilityIdentifier)

        let commandsChanged = context.coordinator.recognizedSlashCommandNames != recognizedSlashCommandNames
            || context.coordinator.recognizedSkillNames != recognizedSkillNames
        context.coordinator.recognizedSlashCommandNames = recognizedSlashCommandNames
        context.coordinator.recognizedSkillNames = recognizedSkillNames
        let modeChanged = context.coordinator.isCommandMode != isCommandMode
        context.coordinator.isCommandMode = isCommandMode
        let accentChanged = context.coordinator.accentTint != accentTint
            || context.coordinator.isActive != context.environment.appearsActive
        context.coordinator.accentTint = accentTint
        context.coordinator.isActive = context.environment.appearsActive
        let referencesChanged = context.coordinator.referenceResolver != referenceResolver
            || context.coordinator.referencePalette != referencePalette
        context.coordinator.referenceResolver = referenceResolver
        context.coordinator.referencePalette = referencePalette
        let mentionChanged = context.coordinator.activeMention != activeMention
        context.coordinator.activeMention = activeMention

        // Only re-style and re-measure when something actually changed.
        // SwiftUI runs this on every update pass, and both the styling and
        // the height measurement are full passes over the text.
        if textView.string != text || context.coordinator.fontSize != fontSize || commandsChanged || modeChanged || accentChanged || referencesChanged || mentionChanged {
            context.coordinator.apply(text: text, fontSize: fontSize, to: textView, caret: pendingCaretLocation.wrappedValue)
            view.invalidateContentHeight()
        }
        view.setVerticalInset(verticalInset)
        if let location = pendingCaretLocation.wrappedValue {
            let clamped = min(location, (textView.string as NSString).length)
            textView.setSelectedRange(NSRange(location: clamped, length: 0))
            DispatchQueue.main.async { pendingCaretLocation.wrappedValue = nil }
        }
        context.coordinator.updatePlaceholderVisibility(textView)

        if let window = view.window {
            let claimsFocus = isFocused.wrappedValue && !context.coordinator.lastFocusRequest
            context.coordinator.lastFocusRequest = isFocused.wrappedValue
            if claimsFocus, window.firstResponder !== textView {
                window.makeFirstResponder(textView)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            isFocused: isFocused,
            onSend: onSend,
            placeholder: placeholder,
            onTextChange: onTextChange,
            onCaretChange: onCaretChange
        )
    }

    /// macOS 26's reliable seam for an `NSViewRepresentable`'s size: SwiftUI
    /// does not treat AppKit's `intrinsicContentSize` as authoritative here,
    /// so growth/shrink as content changes must come from this instead.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ScrollableComposerTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? nsView.bounds.width
        guard width > 0 else { return nil }
        return CGSize(width: width, height: nsView.contentHeight(forWidth: width))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private let textBinding: Binding<String>
        private let focusBinding: Binding<Bool>
        var onSend: () -> Void
        var placeholder: String
        var onTextChange: (String) -> Void
        var onCaretChange: (Int) -> Void
        weak var host: ScrollableComposerTextView?
        weak var textView: ComposerNSTextView?
        private(set) var fontSize: CGFloat = 0
        var recognizedSlashCommandNames: Set<String> = []
        var recognizedSkillNames: Set<String> = []
        var isCommandMode = false
        var accentTint: SidebarTint?
        var isActive = true
        var referenceResolver: ComposerReferenceResolver? {
            didSet {
                guard oldValue != referenceResolver else { return }
                referenceLookup?.cancel()
                pendingReferences = []
                attemptedReferences = []
            }
        }
        var referencePalette: ReferenceChipPalette?
        var activeMention: NSRange?
        var referenceLookupDelay: Duration = .milliseconds(150)
        private var attemptedReferences: Set<MentionReference.Kind> = []
        /// What the running lookup was started for.
        private var pendingReferences: [MentionReference.Kind] = []
        private var parsedReferences: (text: String, references: [MentionReference])?
        private var referenceLookup: Task<Void, Never>?
        /// True inside `makeNSView`/`updateNSView`. Selection and focus
        /// changes made there reach the caller on the next main-queue turn,
        /// because writing SwiftUI state during a view update is undefined.
        var isUpdatingView = false
        var lastFocusRequest = false
        /// The composer's own, so replacing the text from outside can drop
        /// steps recorded against the old text without touching the window's.
        private let undoManager = UndoManager()

        init(
            text: Binding<String>,
            isFocused: Binding<Bool>,
            onSend: @escaping () -> Void,
            placeholder: String,
            onTextChange: @escaping (String) -> Void,
            onCaretChange: @escaping (Int) -> Void = { _ in }
        ) {
            self.textBinding = text
            self.focusBinding = isFocused
            self.onSend = onSend
            self.placeholder = placeholder
            self.onTextChange = onTextChange
            self.onCaretChange = onCaretChange
        }

        /// Styles for a change from outside a keystroke. A new text, font size,
        /// body font or accent restyles every line; any other change restyles
        /// only the lines it touches. `caret` replaces the selection, and the
        /// styling reads it: a chip the caret is in stays plain text.
        func apply(text: String, fontSize: CGFloat, to textView: NSTextView, caret: Int? = nil) {
            let bodyFont = isCommandMode
                ? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
                : NSFont.composerBody(ofSize: fontSize)
            let isWholeText = textView.string != text || self.fontSize != fontSize
                || (textView as? ComposerNSTextView)?.bodyFont != bodyFont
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
            (textView as? ComposerNSTextView)?.bodyFont = bodyFont
            textView.typingAttributes = [.font: bodyFont, .foregroundColor: NSColor.labelColor]
            let accent = ThemeChrome.accentNSColor(isActive: isActive)
            textView.insertionPointColor = accent
            textView.selectedTextAttributes = [.backgroundColor: accent.withAlphaComponent(0.3)]
            style(textView, text: text, caret: selectedRanges.first?.rangeValue ?? textView.selectedRange(), accent: accent, incrementally: !isWholeText)
            (textView as? ComposerNSTextView)?.markdownMetrics = isCommandMode ? nil : ComposerMarkdownMetrics(fontSize: fontSize)
            if isWholeText {
                layOutAllText(in: textView)
            } else {
                layOutRestyledText(in: textView)
            }
            textView.selectedRanges = selectedRanges
            updatePlaceholderVisibility(textView)
        }

        /// A restyle invalidates every line's layout, and TextKit 2 then
        /// estimates the height of lines outside the viewport. Scrolling to the
        /// caret and placing decorations against those estimates lands them in
        /// the wrong place, so the whole text is laid out for real.
        private func layOutAllText(in textView: NSTextView) {
            if let composer = textView as? ComposerNSTextView { return composer.layOutAllText() }
            guard let layoutManager = textView.textLayoutManager else { return }
            layoutManager.ensureLayout(for: layoutManager.documentRange)
        }

        /// Lays out from the first line the last restyle touched to the end:
        /// lines above it kept their layout, and lines below it moved.
        private func layOutRestyledText(in textView: NSTextView) {
            if (textView as? ComposerNSTextView)?.needsFullLayout == true { return layOutAllText(in: textView) }
            guard let restyled = styleSnapshot?.restyled else {
                if styleSnapshot == nil { layOutAllText(in: textView) }
                return
            }
            guard let layoutManager = textView.textLayoutManager,
                  let contentManager = layoutManager.textContentManager,
                  let start = contentManager.location(layoutManager.documentRange.location, offsetBy: restyled.location),
                  let range = NSTextRange(location: start, end: layoutManager.documentRange.endLocation)
            else { return layOutAllText(in: textView) }
            layoutManager.ensureLayout(for: range)
            fitReferenceTitles(in: textView, within: restyled)
        }

        private let titleFitter = ComposerReferenceTitleFitter()
        /// The caret the last restyle chipped for, which a refit restyles for
        /// again.
        private var styledCaret = NSRange(location: 0, length: 0)

        /// Fits titled chips to their lines, once the text is laid out.
        func fitReferenceTitles(in textView: NSTextView, within range: NSRange?) {
            guard let composer = textView as? ComposerNSTextView, let metrics = composer.markdownMetrics else { return }
            let changed = titleFitter.fit(composer, within: range, metrics: metrics) {
                style(composer, text: composer.string, caret: styledCaret, accent: ThemeChrome.accentNSColor(isActive: isActive))
                layOutRestyledText(in: composer)
            }
            guard changed else { return }
            composer.needsDisplay = true
            host?.invalidateContentHeight()
        }

        /// What the last restyle styled from, so the next can restyle only
        /// the lines that changed.
        private var styleSnapshot: MarkdownComposerStyler.Snapshot?

        private func style(_ textView: NSTextView, text: String, caret: NSRange, accent: NSColor, incrementally: Bool = true) {
            let chips = titleFitter.applyingLimits(to: referenceChips(in: text, caret: caret))
            styledCaret = caret
            let unchanged = (textView as? ComposerNSTextView)?.takeUnchangedEnds()
            styleSnapshot = MarkdownComposerStyler.style(
                textView.textStorage!,
                text: text,
                fontSize: fontSize,
                recognizedSlashCommandNames: recognizedSlashCommandNames,
                recognizedSkillNames: recognizedSkillNames,
                isCommandMode: isCommandMode,
                accent: accent,
                references: chips,
                activeMention: activeMention,
                after: incrementally ? styleSnapshot : nil,
                unchanged: unchanged
            )
            (textView as? ComposerNSTextView)?.referenceChips = chips
        }

        private func referenceChips(in text: String, caret: NSRange) -> [ComposerReferenceChip] {
            guard !isCommandMode, let referenceResolver, let referencePalette else { return [] }
            let found = ComposerReferenceChip.chips(
                for: references(in: text),
                caret: caret,
                palette: referencePalette,
                textTint: ThemeChrome.accentNSColor(isActive: isActive),
                directory: referenceResolver.directory,
                resolution: referenceResolver.cached
            )
            lookUp(found.misses.filter { !attemptedReferences.contains($0) }, with: referenceResolver)
            return found.chips
        }

        /// Parsed once per text, since every caret move asks again.
        private func references(in text: String) -> [MentionReference] {
            if let parsedReferences, parsedReferences.text == text { return parsedReferences.references }
            let references = MentionReference.references(in: text)
            parsedReferences = (text, references)
            return references
        }

        /// Each reference is looked up once per composer, after typing
        /// pauses, so a half-typed identifier never reaches the network. The
        /// same misses asked for again leave the running lookup alone.
        private func lookUp(_ kinds: [MentionReference.Kind], with resolver: ComposerReferenceResolver) {
            guard !kinds.isEmpty, kinds != pendingReferences else { return }
            referenceLookup?.cancel()
            pendingReferences = kinds
            let delay = referenceLookupDelay
            referenceLookup = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard let self else { return }
                var found = false
                for kind in kinds where !attemptedReferences.contains(kind) {
                    guard !Task.isCancelled else { break }
                    let resolution = await resolver.resolve(kind)
                    // A cancelled lookup can answer nil for want of an answer,
                    // so only a live one marks the reference as tried.
                    guard !Task.isCancelled else { break }
                    attemptedReferences.insert(kind)
                    if resolution != nil { found = true }
                }
                if !Task.isCancelled { pendingReferences = [] }
                if found { restyle() }
            }
        }

        /// Returns once the latest reference lookup has finished. For tests.
        func referenceLookupsSettled() async {
            while let lookup = referenceLookup {
                await lookup.value
                if referenceLookup == lookup { return }
            }
        }

        /// Re-styles in place for a change that is not an edit: a lookup
        /// answering, or the caret leaving a reference.
        private func restyle() {
            guard let textView, !textView.hasMarkedText() else { return }
            let selectedRanges = textView.selectedRanges
            style(textView, text: textView.string, caret: textView.selectedRange(), accent: ThemeChrome.accentNSColor(isActive: isActive))
            layOutRestyledText(in: textView)
            textView.selectedRanges = selectedRanges
            textView.needsDisplay = true
            host?.invalidateContentHeight()
        }

        func updatePlaceholderVisibility(_ textView: NSTextView) {
            (textView as? ComposerNSTextView)?.placeholderText = textView.string.isEmpty ? placeholder : nil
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
            let newText = textView.string
            textBinding.wrappedValue = newText
            onTextChange(newText)
            lastKeystrokeCost.restyle = debugDuration {
                style(textView, text: newText, caret: textView.selectedRange(), accent: ThemeChrome.accentNSColor(isActive: isActive))
            }
            lastKeystrokeCost.layout = debugDuration {
                layOutRestyledText(in: textView)
            }
            updatePlaceholderVisibility(textView)
            // A decoration can span lines the edit didn't touch, like a quote
            // bar or a code box.
            textView.needsDisplay = true
            host?.invalidateContentHeight()
            onCaretChange(textView.selectedRange().location)
        }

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

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let location = textView.selectedRange().location
            // Mid-edit the binding still holds the old text, and a caret
            // paired with it reads the wrong token. `textDidChange` reports
            // this caret with the new text, and restyles for it.
            guard textView.string == textBinding.wrappedValue else { return }
            notifyCaller { self.onCaretChange(location) }
            if let composer = textView as? ComposerNSTextView,
               referenceChips(in: composer.string, caret: composer.selectedRange()).map(\.range) != composer.referenceChips.map(\.range) {
                restyle()
            }
        }

        /// Driven from the text view's responder overrides rather than
        /// `textDidEndEditing`, which `NSTextView` posts only after the text
        /// changed, so a focus loss without typing would leave the binding
        /// stale and `updateNSView` would steal focus back.
        func focusDidChange(_ focused: Bool) {
            notifyCaller {
                guard self.focusBinding.wrappedValue != focused else { return }
                self.focusBinding.wrappedValue = focused
            }
        }

        private func notifyCaller(_ change: @escaping @MainActor () -> Void) {
            if isUpdatingView {
                DispatchQueue.main.async(execute: change)
            } else {
                change()
            }
        }

        func handleSendShortcut() {
            onSend()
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
        private var cachedCodeRanges: (text: String, ranges: [NSRange])?

        private func codeRanges(of view: NSTextView) -> [NSRange] {
            let text = view.string
            if let cachedCodeRanges, cachedCodeRanges.text == text { return cachedCodeRanges.ranges }
            let ranges = ComposerCodeRanges.codeRanges(in: text)
            cachedCodeRanges = (text, ranges)
            return ranges
        }
    }
}

/// Draws placeholder text directly rather than via a second overlay view,
/// and routes the configured send key to the composer's send action.
/// Whichever key sends, that same key with Shift always inserts a newline,
/// continuing a list or quote the way Return does in markdown editing —
/// otherwise a multi-line message becomes impossible to type.
final class ComposerNSTextView: NSTextView {
    var placeholderText: String? {
        didSet { needsDisplay = true }
    }
    var sendKey: ComposerSendKey = .commandReturn
    weak var composerCoordinator: MarkdownComposerTextView.Coordinator?

    /// Consulted before Return/Tab/Escape/Up/Down are given their usual
    /// meaning, so the slash-command list can steer the caret and accept a
    /// selection without disturbing send-on-Return when it isn't showing.
    var autocompleteHandler: ComposerAutocompleteHandler?

    /// Called on Up in an empty composer (and the autocomplete list isn't
    /// showing) so a queued message can be pulled back for editing —
    /// shell-history-style recall of the most recently queued send.
    var onEditQueuedMessage: (() -> Void)?

    var onPageScroll: ((_ up: Bool) -> Void)?

    override func scrollPageUp(_ sender: Any?) {
        if let onPageScroll { onPageScroll(true) } else { super.scrollPageUp(sender) }
    }

    override func scrollPageDown(_ sender: Any?) {
        if let onPageScroll { onPageScroll(false) } else { super.scrollPageDown(sender) }
    }

    var onEscape: ((NSEvent.ModifierFlags) -> Bool)?

    var onTogglePlanMode: (() -> Void)?

    /// Called on ⌥↩ instead of inserting a newline, for a caller with a third
    /// action on that key — the plan field's approve-with-feedback.
    var onOptionReturn: (() -> Void)?

    /// Called with images dropped on or pasted into the composer. Nil leaves
    /// both gestures to `NSTextView`'s own handling.
    var onAttachImages: (([ChatImage]) -> Void)?

    // MARK: - Image attachment

    /// Claims a drag only when it actually carries images, so a text drag
    /// still lands as an insertion.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        carriesAttachableImages(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        carriesAttachableImages(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let images = attachableImages(on: sender.draggingPasteboard)
        guard !images.isEmpty else { return super.performDragOperation(sender) }
        onAttachImages?(images)
        return true
    }

    /// ⌘V routes here for every flavor, so images are intercepted before
    /// `NSTextView` turns them into an attachment inside the text storage —
    /// the composer's `String` binding has no way to carry one.
    override func readSelection(from pasteboard: NSPasteboard) -> Bool {
        if editsMarkdown, let pasted = pasteboard.string(forType: .string),
           let result = ComposerInlineFormatting.pasteLink(pasted, in: string, selection: selectedRange()) {
            apply(result)
            return true
        }
        let images = attachableImages(on: pasteboard)
        guard !images.isEmpty else { return super.readSelection(from: pasteboard) }
        onAttachImages?(images)
        return true
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard editsMarkdown, type == .string, let pasted = pasteboard.string(forType: .string),
              let result = ComposerMarkdownEditing.paste(pasted, in: string, selection: selectedRange())
        else { return super.readSelection(from: pasteboard, type: type) }
        apply(result)
        return true
    }

    private func attachableImages(on pasteboard: NSPasteboard) -> [ChatImage] {
        guard onAttachImages != nil else { return [] }
        return ComposerImageAttachment.images(from: pasteboard)
    }

    private func carriesAttachableImages(_ pasteboard: NSPasteboard) -> Bool {
        onAttachImages != nil && ComposerImageAttachment.hasImages(on: pasteboard)
    }

    /// Called on Delete with nothing left to delete, so command mode can be
    /// backspaced out of the way the `!` that started it was typed.
    var onDeleteBackwardWhenEmpty: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { composerCoordinator?.focusDidChange(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { composerCoordinator?.focusDidChange(false) }
        return resigned
    }

    /// The metrics markdown is presented with, or nil in command mode, which
    /// draws no decorations and edits as plain text.
    var markdownMetrics: ComposerMarkdownMetrics? {
        didSet { needsDisplay = true }
    }

    /// The composer's text font. `font` reports the first character's,
    /// which is a hidden marker's 1 pt font when the text opens with a list
    /// or quote.
    var bodyFont: NSFont?

    var referenceChips: [ComposerReferenceChip] = [] {
        didSet { if referenceChips != oldValue { needsDisplay = true } }
    }

    private let referenceToolTips = ComposerReferenceToolTips()

    /// What the last draw spent finding decoration rects, in a debug build.
    /// Read by the keystroke benchmark.
    private(set) var lastDecorationCost: Duration = .zero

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
        guard widthChanged else { return }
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
        if needsFullLayout { layOutAllText() }
    }

    /// Called after every whole-text layout.
    var didLayOutAllText: (() -> Void)?

    func layOutAllText() {
        needsFullLayout = false
        guard let textLayoutManager else { return }
        textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
        needsDisplay = true
        composerCoordinator?.fitReferenceTitles(in: self, within: nil)
        didLayOutAllText?()
    }

    private var decorationStructure: (textVersion: Int, structure: ComposerDecorations.Structure)?
    private var textVersion = 0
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
        decorationStructure = nil
        unchangedEnds = nil
        return false
    }

    private func currentDecorationStructure() -> ComposerDecorations.Structure {
        observeTextStorage()
        if let decorationStructure, decorationStructure.textVersion == textVersion {
            return decorationStructure.structure
        }
        let structure = ComposerDecorations.Structure(text: string)
        decorationStructure = (textVersion, structure)
        return structure
    }

    @objc private func storageDidProcessEditing(_ notification: Notification) {
        guard let textStorage, textStorage.editedMask.contains(.editedCharacters) else { return }
        textVersion += 1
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
        if let decorations, let markdownMetrics {
            ComposerDecorations.draw(decorations, in: rect, metrics: markdownMetrics)
        }
        referenceToolTips.update(decorations?.referenceChips ?? [], in: self)
        guard let placeholderText, let font = self.font else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.placeholderTextColor,
        ]
        let origin = NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height)
        placeholderText.draw(at: origin, withAttributes: attributes)
    }

    // MARK: - Markdown editing

    private var editsMarkdown: Bool {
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

    private func handleShiftTab() -> Bool {
        let outdent = editsMarkdown ? ComposerMarkdownEditing.outdent(in: string, selection: selectedRange()) : nil
        switch ComposerShiftTab.decide(
            autocompleteShowing: autocompleteHandler?.isShowing == true,
            outdent: outdent,
            canTogglePlanMode: onTogglePlanMode != nil && !hasMarkedText()
        ) {
        case .outdent(let result):
            apply(result)
            return true
        case .togglePlanMode:
            onTogglePlanMode?()
            return true
        case .autocomplete, .ordinary:
            return false
        }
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
    private func apply(_ result: ComposerMarkdownEditing.Result, scrollsToSelection: Bool = true) {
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

    override func keyDown(with event: NSEvent) {
        if let autocompleteHandler, event.keyCode == 53 /* Escape */, autocompleteHandler.claimsEscape,
           !event.modifierFlags.contains(.command) {
            autocompleteHandler.dismiss()
            return
        }
        if let autocompleteHandler, autocompleteHandler.isShowing, !event.modifierFlags.contains(.command) {
            switch event.keyCode {
            case 125 /* Down */:
                autocompleteHandler.moveSelection(by: 1)
                return
            case 126 /* Up */:
                autocompleteHandler.moveSelection(by: -1)
                return
            case 48 /* Tab */:
                autocompleteHandler.acceptSelection()
                return
            case 36 /* Return */:
                autocompleteHandler.acceptSelection()
                return
            default:
                break
            }
        }
        if event.keyCode == 48 /* Tab */,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .shift,
           !hasMarkedText(), handleShiftTab() {
            return
        }
        if let autocompleteHandler, event.keyCode == 36 /* Return */, autocompleteHandler.claimsReturn,
           !event.modifierFlags.contains(.command) {
            autocompleteHandler.dismiss()
            insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))
            return
        }

        if event.keyCode == 53 /* Escape */, let onEscape, onEscape(event.modifierFlags) {
            return
        }

        if event.keyCode == 51 /* Delete */, string.isEmpty, let onDeleteBackwardWhenEmpty {
            onDeleteBackwardWhenEmpty()
            return
        }

        if event.keyCode == 126 /* Up */, string.isEmpty, let onEditQueuedMessage {
            onEditQueuedMessage()
            return
        }

        guard event.keyCode == 36 /* Return */ else {
            super.keyDown(with: event)
            return
        }

        if event.modifierFlags.contains(.option), let onOptionReturn {
            onOptionReturn()
            return
        }

        let isCommand = event.modifierFlags.contains(.command)
        let isShift = event.modifierFlags.contains(.shift)

        switch sendKey {
        case .commandReturn:
            if isCommand {
                composerCoordinator?.handleSendShortcut()
                return
            }
        case .returnKey:
            if !isCommand, !isShift {
                composerCoordinator?.handleSendShortcut()
                return
            }
            if isShift, !isCommand {
                insertNewline(self)
                return
            }
        }
        super.keyDown(with: event)
    }
}

/// Steers the slash-command list from key events the text view intercepts.
/// `isShowing` gates interception itself — false means every key falls
/// through to the text view's normal behavior, send-on-Return included.
protocol ComposerAutocompleteHandler: AnyObject {
    var isShowing: Bool { get }
    /// Esc closes the list rather than reaching `onEscape`. A list can claim
    /// it while it has no rows yet, so Esc never interrupts a turn by surprise.
    var claimsEscape: Bool { get }
    /// With no row to accept, Return closes the list and types a space,
    /// rather than sending a message the user was still composing a
    /// reference in.
    var claimsReturn: Bool { get }
    func moveSelection(by delta: Int)
    func acceptSelection()
    func dismiss()
}

extension ComposerAutocompleteHandler {
    var claimsEscape: Bool { isShowing }
    var claimsReturn: Bool { false }
}

/// Hosts the text view in a scroll view sized to its content, between
/// `MarkdownComposerTextView.minLines` and `maxHeight`.
final class ScrollableComposerTextView: NSView {
    let composerTextView = ComposerNSTextView()
    private let scrollView = NSScrollView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        composerTextView.isRichText = false
        composerTextView.allowsUndo = true
        // Nothing may rewrite what the user typed: a message is full of
        // identifiers, paths and shell commands that every substitution gets
        // wrong. Misspellings are marked and left alone.
        composerTextView.isAutomaticQuoteSubstitutionEnabled = false
        composerTextView.isAutomaticDashSubstitutionEnabled = false
        composerTextView.isAutomaticTextReplacementEnabled = false
        composerTextView.isAutomaticSpellingCorrectionEnabled = false
        composerTextView.isAutomaticLinkDetectionEnabled = false
        composerTextView.isAutomaticDataDetectionEnabled = false
        composerTextView.isGrammarCheckingEnabled = false
        // Marks live as text layout manager rendering attributes, so
        // `MarkdownComposerStyler`'s per-keystroke pass over the text storage
        // neither carries nor erases them.
        composerTextView.isContinuousSpellCheckingEnabled = true
        composerTextView.textContainerInset = NSSize(width: 0, height: MarkdownComposerTextView.defaultVerticalInset)
        composerTextView.drawsBackground = false
        composerTextView.textContainer?.widthTracksTextView = true
        composerTextView.isVerticallyResizable = true
        composerTextView.isHorizontallyResizable = false
        composerTextView.autoresizingMask = [.width]
        // A plain-text view accepts only string drags, so image types have to
        // be asked for by name before a dropped file reaches the overrides.
        composerTextView.registerForDraggedTypes([.fileURL, .png, .tiff, .string])

        scrollView.documentView = composerTextView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true
        // Scrolling copies the drawn pixels and redraws only the exposed
        // strip, which leaves the markdown decorations behind while TextKit 2
        // moves the text itself.
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipViewDidScroll),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        addSubview(scrollView)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResize),
            name: NSWindow.didResizeNotification,
            object: window
        )
    }

    @objc private func windowDidResize(_ notification: Notification) {
        invalidateContentHeight()
    }

    @objc private func clipViewDidScroll(_ notification: Notification) {
        guard composerTextView.markdownMetrics != nil else { return }
        composerTextView.setNeedsDisplay(composerTextView.visibleRect)
    }

    func setVerticalInset(_ inset: CGFloat) {
        guard composerTextView.textContainerInset.height != inset else { return }
        composerTextView.textContainerInset.height = inset
        invalidateContentHeight()
    }

    /// Called when the text changes, since SwiftUI only re-asks
    /// `sizeThatFits` when something invalidates layout.
    func invalidateContentHeight() {
        cachedHeight = nil
        cachedKey = nil
        needsLayout = true
    }

    /// The measuring stack, built once and re-measured in place.
    ///
    /// SwiftUI asks `sizeThatFits` on every layout pass, not only when the
    /// text changes. Building an `NSLayoutManager` and copying the whole
    /// `NSTextStorage` per call put a full TextKit layout on the keystroke
    /// path, which is what made typing lag.
    private let measuringContainer = NSTextContainer()
    private let measuringLayoutManager = NSLayoutManager()
    private let measuringStorage = NSTextStorage()

    private var cachedHeight: CGFloat?
    private var cachedKey: MeasurementKey?

    private struct MeasurementKey: Equatable {
        let width: CGFloat
        let text: String
        let fontSize: CGFloat
        let verticalInset: CGFloat
        let maxHeight: CGFloat
    }

    private static let shortestLine = NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 1))

    /// Enough whole paragraphs to stand taller than `height` even if every
    /// line were as short as the composer's smallest font allows, so the
    /// clamped height of the prefix is the clamped height of the text.
    private static func measuredPrefix(of text: NSString, toFill height: CGFloat) -> NSRange {
        var remaining = Int((height / max(shortestLine, 0.5)).rounded(.up)) + 1
        var end = 0
        while end < text.length, remaining > 0 {
            end = NSMaxRange(text.lineRange(for: NSRange(location: end, length: 0)))
            remaining -= 1
        }
        return NSRange(location: 0, length: end)
    }

    /// The height for `width`, clamped between `minLines` and `maxHeight`.
    ///
    /// `NSLayoutManager.usedRect` only reflects wrapping done at the text
    /// container's *current* width, which — before this view has been given
    /// its final SwiftUI-proposed width — can be stale or zero and reports a
    /// wildly wrong (often much taller) wrapped height. Setting the
    /// container's width explicitly before measuring is what makes this
    /// correct independent of AutoLayout's pass order.
    func contentHeight(forWidth width: CGFloat) -> CGFloat {
        let font = composerTextView.bodyFont ?? composerTextView.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let lineHeight = font.boundingRectForFont.height
        let inset = composerTextView.textContainerInset
        let insets = inset.height * 2
        let minHeight = lineHeight * MarkdownComposerTextView.minLines + insets
        let maxHeight = max(lineHeight * MarkdownComposerTextView.maxLines + insets, (window?.frame.height ?? 0) / 3)

        guard let storage = composerTextView.textStorage else { return minHeight }

        let key = MeasurementKey(width: width, text: storage.string, fontSize: font.pointSize, verticalInset: inset.height, maxHeight: maxHeight)
        if key == cachedKey, let cachedHeight { return cachedHeight }

        if measuringLayoutManager.textContainers.isEmpty {
            measuringLayoutManager.addTextContainer(measuringContainer)
            measuringStorage.addLayoutManager(measuringLayoutManager)
            measuringContainer.lineFragmentPadding =
                composerTextView.textContainer?.lineFragmentPadding ?? 0
        }
        measuringContainer.size = NSSize(
            width: max(0, width - inset.width * 2),
            height: .greatestFiniteMagnitude
        )
        measuringStorage.setAttributedString(storage.attributedSubstring(from: Self.measuredPrefix(of: storage.string as NSString, toFill: maxHeight)))
        // Past `maxHeight` the answer no longer changes, so layout stops there.
        measuringLayoutManager.ensureLayout(
            forBoundingRect: NSRect(x: 0, y: 0, width: measuringContainer.size.width, height: maxHeight),
            in: measuringContainer
        )

        let used = measuringLayoutManager.usedRect(for: measuringContainer).height + insets
        let height = min(max(used, minHeight), maxHeight)
        cachedKey = key
        cachedHeight = height
        return height
    }
}

/// How long `body` took in a debug build, and zero in a release build, so
/// both builds run the same code around it.
private func debugDuration(_ body: () -> Void) -> Duration {
    #if DEBUG
    ContinuousClock().measure(body)
    #else
    body()
    return .zero
    #endif
}
