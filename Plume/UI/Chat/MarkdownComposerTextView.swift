import AppKit
import SwiftUI
import os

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
    var recognizedDollarCommandNames: Set<String> = []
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
    /// Read in the caller's body, like `accentTint`.
    var bareIssueTeamKeys: Set<String> = AppSettings.shared.bareIssueTeamKeys(LinearStore.shared.teamKeys)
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
        context.coordinator.recognizedDollarCommandNames = recognizedDollarCommandNames
        context.coordinator.recognizedSkillNames = recognizedSkillNames
        context.coordinator.isCommandMode = isCommandMode
        context.coordinator.accentTint = accentTint
        context.coordinator.isActive = context.environment.appearsActive
        context.coordinator.referenceResolver = referenceResolver
        context.coordinator.referencePalette = referencePalette
        context.coordinator.bareIssueTeamKeys = bareIssueTeamKeys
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
        view.chipTransition.fieldEdge = context.environment.composerFieldEdge
        context.environment.composerFieldEdge?.lineMotion = view.lineMotion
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
            || context.coordinator.recognizedDollarCommandNames != recognizedDollarCommandNames
            || context.coordinator.recognizedSkillNames != recognizedSkillNames
        context.coordinator.recognizedSlashCommandNames = recognizedSlashCommandNames
        context.coordinator.recognizedDollarCommandNames = recognizedDollarCommandNames
        context.coordinator.recognizedSkillNames = recognizedSkillNames
        let modeChanged = context.coordinator.isCommandMode != isCommandMode
        context.coordinator.isCommandMode = isCommandMode
        let accentChanged = context.coordinator.accentTint != accentTint
            || context.coordinator.isActive != context.environment.appearsActive
        context.coordinator.accentTint = accentTint
        context.coordinator.isActive = context.environment.appearsActive
        let referencesChanged = context.coordinator.referenceResolver != referenceResolver
            || context.coordinator.referencePalette != referencePalette
            || context.coordinator.bareIssueTeamKeys != bareIssueTeamKeys
        context.coordinator.bareIssueTeamKeys = bareIssueTeamKeys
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

    static func dismantleNSView(_ view: ScrollableComposerTextView, coordinator: Coordinator) {
        coordinator.linkSource.release()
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
    final class Coordinator: MarkdownTextCoordinator {
        private let textBinding: Binding<String>
        private let focusBinding: Binding<Bool>
        var onSend: () -> Void
        var onTextChange: (String) -> Void
        var onCaretChange: (Int) -> Void
        weak var host: ScrollableComposerTextView?
        var referenceResolver: ComposerReferenceResolver? {
            didSet {
                guard oldValue != referenceResolver else { return }
                referenceLookup?.cancel()
                pendingReferences = []
                attemptedReferences = []
                parsedReferences = nil
                linkSource.release()
                linkSource.tabID = referenceResolver?.tabID
            }
        }
        var referencePalette: ReferenceChipPalette?
        var bareIssueTeamKeys: Set<String> = [] {
            didSet {
                if oldValue != bareIssueTeamKeys { parsedReferences = nil }
            }
        }
        var referenceLookupDelay: Duration = .milliseconds(150)
        private var attemptedReferences: Set<MentionReference.Kind> = []
        /// What the running lookup was started for.
        private var pendingReferences: [MentionReference.Kind] = []
        private var parsedReferences: (text: String, references: [MentionReference], links: [ComposerLink])?
        let linkSource = ComposerLinkSource()
        private var referenceLookup: Task<Void, Never>?
        /// True inside `makeNSView`/`updateNSView`. Selection and focus
        /// changes made there reach the caller on the next main-queue turn,
        /// because writing SwiftUI state during a view update is undefined.
        var isUpdatingView = false
        var lastFocusRequest = false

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
            self.onTextChange = onTextChange
            self.onCaretChange = onCaretChange
            super.init()
            self.placeholder = placeholder
            linkSource.onTitlesChange = { [weak self] in self?.restyle() }
        }

        override func contentDidReflow() {
            host?.invalidateContentHeight()
        }

        override func referenceChips(in text: String, caret: NSRange) -> [ComposerReferenceChip] {
            guard !isCommandMode, let referenceResolver, let referencePalette else { return [] }
            let parsed = parsedChipSources(in: text, directory: referenceResolver.directory)
            let textTint = ThemeChrome.accentNSColor(isActive: isActive)
            let found = ComposerReferenceChip.chips(
                for: parsed.references,
                caret: caret,
                palette: referencePalette,
                textTint: textTint,
                directory: referenceResolver.directory,
                resolution: referenceResolver.cached,
                hasFailed: attemptedReferences.contains
            )
            lookUp(found.misses.filter { !attemptedReferences.contains($0) }, with: referenceResolver)
            let finished = parsed.links.filter { !ComposerReferenceChip.isBeingEdited($0.range, selection: caret) }
            linkSource.want(Set(finished.map(\.target)), after: referenceLookupDelay)
            let linked = ComposerReferenceChip.chips(
                for: parsed.links,
                excluding: parsed.references,
                caret: caret,
                palette: referencePalette,
                textTint: textTint,
                directory: referenceResolver.directory,
                artifactTitle: ChatPieceCache.artifactTitles(forTab: referenceResolver.tabID).titles.title,
                title: linkSource.store.title,
                hasNoResult: linkSource.store.hasNoResult,
                icon: linkSource.store.icon
            )
            return (found.chips + linked).sorted { $0.range.location < $1.range.location }
        }

        /// Parsed once per text, since every caret move asks again.
        private func parsedChipSources(in text: String, directory: String?) -> (references: [MentionReference], links: [ComposerLink]) {
            if let parsedReferences, parsedReferences.text == text {
                return (parsedReferences.references, parsedReferences.links)
            }
            var links = linkSource.links(in: text, directory: directory, teamKeys: bareIssueTeamKeys)
            let mayReference = text.contains { $0 == "@" || $0 == "#" || $0 == "!" }
            let markup = mayReference || !links.isEmpty ? MentionMarkup.whole(text) : .none
            links = ComposerLink.outsideCode(links, markup: markup)
            let references = mayReference ? MentionReference.references(in: text, markup: markup) : []
            parsedReferences = (text, references, links)
            return (references, links)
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
                var answered = false
                for kind in kinds where !attemptedReferences.contains(kind) {
                    guard !Task.isCancelled else { break }
                    _ = await resolver.resolve(kind)
                    // A cancelled lookup can answer nil for want of an answer,
                    // so only a live one marks the reference as tried.
                    guard !Task.isCancelled else { break }
                    attemptedReferences.insert(kind)
                    answered = true
                }
                if !Task.isCancelled { pendingReferences = [] }
                if answered { restyle() }
            }
        }

        /// Returns once the latest reference lookup has finished. For tests.
        func referenceLookupsSettled() async {
            while let lookup = referenceLookup {
                await lookup.value
                if referenceLookup == lookup { return }
            }
        }

        // MARK: NSTextViewDelegate

        override func textDidChange(to newText: String, in textView: NSTextView) {
            textBinding.wrappedValue = newText
            onTextChange(newText)
        }

        override func textDidSettle(in textView: NSTextView) {
            onCaretChange(textView.selectedRange().location)
        }

        override func textViewDidChangeSelection(_ notification: Notification) {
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
    }
}

/// Routes the configured send key to the composer's send action. Whichever
/// key sends, that same key with Shift always inserts a newline, continuing
/// a list or quote the way Return does in markdown editing — otherwise a
/// multi-line message becomes impossible to type.
final class ComposerNSTextView: MarkdownTextView {
    var sendKey: ComposerSendKey = .commandReturn

    var composerCoordinator: MarkdownComposerTextView.Coordinator? {
        get { markdownCoordinator as? MarkdownComposerTextView.Coordinator }
        set { markdownCoordinator = newValue }
    }

    /// Consulted before Return/Tab/Escape/Up/Down are given their usual
    /// meaning, so the slash-command list can steer the caret and accept a
    /// selection without disturbing send-on-Return when it isn't showing.
    var autocompleteHandler: ComposerAutocompleteHandler?

    /// Called on Up in an empty composer (and the autocomplete list isn't
    /// showing) so a queued message can be pulled back for editing —
    /// shell-history-style recall of the most recently queued send.
    var onEditQueuedMessage: (() -> Void)?

    var onPageScroll: ((_ up: Bool) -> Void)?

    /// AppKit rounds each edge out to a whole pixel while the composer is
    /// between pixels, as it is while its height eases. The text would then
    /// scroll by the difference and flash its scroller.
    override func setFrameSize(_ newSize: NSSize) {
        var size = newSize
        if let textHeight = textLayoutManager?.usageBoundsForTextContainer.height, let clipView = enclosingScrollView?.contentView {
            let needed = max(textHeight + textContainerInset.height * 2, clipView.bounds.height)
            let roundingSlack = 2 / (window?.backingScaleFactor ?? 2)
            if size.height > needed, size.height - needed <= roundingSlack { size.height = needed }
        }
        super.setFrameSize(size)
    }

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
        if carriesSidebarItem(sender) { return [] }
        return carriesAttachableImages(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if carriesSidebarItem(sender) { return [] }
        return carriesAttachableImages(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if carriesSidebarItem(sender) { return false }
        let images = attachableImages(on: sender.draggingPasteboard)
        guard !images.isEmpty else { return super.performDragOperation(sender) }
        onAttachImages?(images)
        return true
    }

    /// A tab, task or group on its way elsewhere, whose payload is plain text
    /// `NSTextView` would insert.
    private func carriesSidebarItem(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.string(forType: .string).flatMap(SidebarDragItem.init(payload:)) != nil
    }

    override var nestsPastedLinks: Bool { false }

    /// Images are intercepted before `NSTextView` turns them into an
    /// attachment inside the text storage — the composer's `String` binding
    /// has no way to carry one.
    override func readSelectionWithoutLinkPaste(from pasteboard: NSPasteboard) -> Bool {
        let images = attachableImages(on: pasteboard)
        guard !images.isEmpty else { return super.readSelectionWithoutLinkPaste(from: pasteboard) }
        onAttachImages?(images)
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

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        chipTransition?.finish()
        guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else { return false }
        if let replacementString {
            chipTransition?.prepare(
                edit: .init(range: affectedCharRange, replacementLength: (replacementString as NSString).length),
                replacement: replacementString,
                in: self
            )
        }
        return true
    }

    // MARK: - Spelling under titled chips

    override var referenceChips: [ComposerReferenceChip] {
        didSet {
            guard referenceChips != oldValue else { return }
            clearSpellingUnderTitledChips(in: NSRange(location: 0, length: (string as NSString).length))
        }
    }

    /// A marker on a titled chip's hidden characters draws as a dot under
    /// its title.
    override func setSpellingState(_ value: Int, range: NSRange) {
        super.setSpellingState(value, range: range)
        if value != 0 { clearSpellingUnderTitledChips(in: range) }
    }

    private func clearSpellingUnderTitledChips(in range: NSRange) {
        let length = (string as NSString).length
        for chip in referenceChips where chip.title != nil && NSMaxRange(chip.range) <= length {
            let hidden = NSIntersectionRange(chip.range, range)
            if hidden.length > 0 { super.setSpellingState(0, range: hidden) }
        }
    }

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

    override func handleShiftTab() -> Bool {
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
    private let chipTransitionOverlay = ComposerChipTransitionOverlay()
    private(set) lazy var chipTransition = ComposerChipTransitionController(textView: composerTextView, overlay: chipTransitionOverlay)

    private(set) lazy var lineMotion = ComposerLineMotionController(textView: composerTextView)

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

        let clipView = ComposerClipView()
        clipView.drawsBackground = false
        clipView.highestOrigin = { [weak self] in self?.highestScrollOrigin(clipHeight: $0) }
        clipView.didHoldScroll = { [weak self] in self?.scrollWasHeld(from: $0) }
        scrollView.contentView = clipView
        scrollView.documentView = composerTextView
        scrollView.hasVerticalScroller = false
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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(textDidResize),
            name: NSView.frameDidChangeNotification,
            object: composerTextView
        )

        addSubview(scrollView)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        addSubview(chipTransitionOverlay)
        composerTextView.chipTransition = chipTransition
        composerTextView.lineMotion = lineMotion
        lineMotion.hasEasedEdge = { [weak self] in self?.chipTransition.fieldEdge?.eases == true }
        lineMotion.needsNewHeight = { [weak self] in
            guard let self else { return false }
            return abs(contentHeight(forWidth: bounds.width) - bounds.height) > Self.heightTolerance
        }
        chipTransition.wholeTextHeight = { [weak self] in self?.wholeTextHeight }
        chipTransition.maxHeight = { [weak self] in self?.maxContentHeight ?? .infinity }
    }

    override func layout() {
        super.layout()
        if followsCaretUnresized, fitsContent { followsCaretUnresized = false }
        updateScroller()
        chipTransitionOverlay.frame = chipTransition.overlayFrame(over: convert(scrollView.contentView.frame, from: scrollView))
        chipTransition.finishIfScrolledOrResized()
    }

    private var backingScale: CGFloat?

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor
        defer { backingScale = scale }
        guard scale != backingScale else { return }
        chipTransition.finish()
    }

    private weak var shownWindow: NSWindow?

    /// SwiftUI can re-add the composer to a container in the same window,
    /// which reaches here and `viewDidChangeBackingProperties` with nothing
    /// changed, so only a new window or scale ends a chip transition.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window !== shownWindow { chipTransition.finish() }
        shownWindow = window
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
        chipTransition.finishIfScrolledOrResized()
        guard composerTextView.markdownMetrics != nil else { return }
        composerTextView.setNeedsDisplay(composerTextView.visibleRect)
    }

    /// The text can lay out after this view has, so `updateScroller` needs
    /// another turn.
    @objc private func textDidResize(_ notification: Notification) {
        needsLayout = true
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

    private var maxContentHeight: CGFloat {
        let font = composerTextView.bodyFont ?? composerTextView.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let insets = composerTextView.textContainerInset.height * 2
        return max(
            font.boundingRectForFont.height * MarkdownComposerTextView.maxLines + insets,
            (window?.frame.height ?? 0) / 3
        )
    }

    /// How far the text may scroll while the composer is shorter than its
    /// text needs. AppKit scrolls to the caret as soon as a line is added,
    /// before SwiftUI resizes the composer to fit it. Nil leaves the scroll
    /// to AppKit.
    private func highestScrollOrigin(clipHeight: CGFloat) -> CGFloat? {
        guard !followsCaretUnresized else { return nil }
        let settled = contentHeight(forWidth: bounds.width)
        guard clipHeight < settled - Self.heightTolerance else { return nil }
        return settled < maxContentHeight ? 0 : max(0, composerTextView.frame.height - settled)
    }

    private static let heightTolerance: CGFloat = 0.5

    /// The text grows before the composer does. A scroller shown in between
    /// flashes, and one that takes up width rewraps the text, so the scroller
    /// waits until the composer is as tall as it will get.
    private func updateScroller() {
        guard fitsContent || followsCaretUnresized else { return }
        hideNarrowingScroller()
        let scrolls = laidOutTextHeight > bounds.height + Self.heightTolerance
        if scrollView.hasVerticalScroller != scrolls { scrollView.hasVerticalScroller = scrolls }
    }

    /// What `hideNarrowingScroller` last ran for. The chips leave out their
    /// title limits, which hiding the scroller can change.
    private struct UnnarrowedText: Equatable {
        let measurement: MeasurementKey?
        let textVersion: Int
        let chips: [ComposerChipTransition.Chip]
    }

    private var unnarrowedText: UnnarrowedText?

    /// A scroller that takes up width can rewrap text the composer would
    /// otherwise fit, and then the taller text keeps the scroller. Once per
    /// edit, chip change and width, since hiding it relays the text out.
    private func hideNarrowingScroller() {
        guard contentHeight(forWidth: bounds.width) < maxContentHeight else {
            unnarrowedText = nil
            return
        }
        guard scrollView.hasVerticalScroller, scrollView.contentView.frame.width < bounds.width - Self.heightTolerance else { return }
        let text = UnnarrowedText(
            measurement: cachedKey,
            textVersion: composerTextView.textVersion,
            chips: composerTextView.referenceChips.map { .init(range: $0.range, title: $0.title, titleWidthLimit: nil, brand: $0.brand) }
        )
        guard text != unnarrowedText else { return }
        unnarrowedText = text
        scrollView.hasVerticalScroller = false
        scrollView.tile()
        if let layoutManager = composerTextView.textLayoutManager { layoutManager.ensureLayout(for: layoutManager.documentRange) }
    }

    /// The text view's own frame shrinks to this a turn after the text does.
    private var laidOutTextHeight: CGFloat {
        let usage = composerTextView.textLayoutManager?.usageBoundsForTextContainer.height ?? 0
        return usage + composerTextView.textContainerInset.height * 2
    }

    /// Fires on the main queue.
    var resizeCheckScheduler: any TimeoutScheduler = DispatchTimeoutScheduler(queue: .main)
    static let resizeCheckInterval: Duration = .milliseconds(50)
    /// Two, so a stalled main thread can't use up the wait before SwiftUI
    /// has had a turn.
    static let resizeChecksBeforeGivingUp = 2

    /// Set when the composer never grew to fit its text, which lets the text
    /// scroll to a caret the held scroll would leave hidden.
    private var followsCaretUnresized = false
    private var isCheckingResize = false
    /// Whether a scroll held since the last check was to the selection. A
    /// taller window holds one the user made, which may be far from it.
    private var heldScrollToSelection = false

    /// The height the composer rests at, or nil when that doesn't show all
    /// of its text.
    private var wholeTextHeight: CGFloat? {
        let height = contentHeight(forWidth: bounds.width)
        return height < maxContentHeight ? height : nil
    }

    private var fitsContent: Bool {
        bounds.height >= contentHeight(forWidth: bounds.width) - Self.heightTolerance
    }

    private func scrollWasHeld(from proposedBounds: NSRect) {
        guard !fitsContent else { return }
        if !heldScrollToSelection { heldScrollToSelection = showsSelection(in: proposedBounds) }
        guard !isCheckingResize else { return }
        isCheckingResize = true
        checkResize(remaining: Self.resizeChecksBeforeGivingUp)
    }

    private func showsSelection(in rect: NSRect) -> Bool {
        guard let layoutManager = composerTextView.textLayoutManager,
              let selection = layoutManager.textSelections.first?.textRanges.first
        else { return true }
        let shown = rect.offsetBy(dx: 0, dy: -composerTextView.textContainerOrigin.y).insetBy(dx: 0, dy: -1)
        var showsAll = true
        // Stops at the first line out of view, since going on would lay out
        // all of a long selection.
        layoutManager.enumerateTextSegments(in: selection, type: .selection, options: .rangeNotRequired) { _, segment, _, _ in
            showsAll = segment.minY >= shown.minY && segment.maxY <= shown.maxY
            return showsAll
        }
        return showsAll
    }

    private func checkResize(remaining: Int) {
        _ = resizeCheckScheduler.schedule(after: Self.resizeCheckInterval) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if remaining > 1, !self.fitsContent { return self.checkResize(remaining: remaining - 1) }
                self.isCheckingResize = false
                if !self.fitsContent {
                    self.followsCaretUnresized = true
                    self.updateScroller()
                }
                if self.heldScrollToSelection {
                    self.heldScrollToSelection = false
                    self.composerTextView.scrollRangeToVisible(self.composerTextView.selectedRange())
                }
            }
        }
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
        let maxHeight = maxContentHeight

        guard let storage = composerTextView.textStorage else { return minHeight }

        let key = MeasurementKey(width: width, text: storage.string, fontSize: font.pointSize, verticalInset: inset.height, maxHeight: maxHeight)
        if key == cachedKey, let cachedHeight { return cachedHeight }

        if measuringLayoutManager.textContainers.isEmpty {
            measuringLayoutManager.addTextContainer(measuringContainer)
            measuringStorage.addLayoutManager(measuringLayoutManager)
            measuringLayoutManager.delegate = self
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

extension ScrollableComposerTextView: NSLayoutManagerDelegate {
    func layoutManager(_ layoutManager: NSLayoutManager, shouldBreakLineByWordBeforeCharacterAt charIndex: Int) -> Bool {
        composerTextView.mayBreakLine(before: charIndex)
    }
}

private final class ComposerClipView: NSClipView {
    var highestOrigin: ((_ clipHeight: CGFloat) -> CGFloat?)?
    var didHoldScroll: ((_ proposedBounds: NSRect) -> Void)?

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        if bounds.minY > 0, let highest = highestOrigin?(bounds.height), highest < bounds.minY {
            let proposed = bounds
            bounds.origin.y = highest
            didHoldScroll?(proposed)
        }
        return bounds
    }
}
