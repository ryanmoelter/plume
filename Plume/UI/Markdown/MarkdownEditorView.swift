import AppKit

/// A markdown tab's text view in a full-size scroll view. A document owns
/// one for as long as its tab lives; each mount of the tab hosts it again.
final class MarkdownEditorView: NSView {
    let textView = MarkdownEditorTextView()
    let scrollView = NSScrollView()
    let coordinator = MarkdownEditorCoordinator()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        textView.delegate = coordinator
        textView.markdownCoordinator = coordinator
        coordinator.textView = textView
        textView.laysOutWholeText = false
        textView.isRichText = false
        textView.allowsUndo = true
        // A document is full of identifiers, paths and code that every
        // substitution gets wrong. Misspellings are marked and left alone.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.drawsBackground = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityIdentifier(AccessibilityID.markdownEditor)

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        textView.frame = NSRect(origin: .zero, size: scrollView.contentSize)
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
    }

    @objc private func clipViewDidScroll(_ notification: Notification) {
        guard textView.markdownMetrics != nil else { return }
        textView.setNeedsDisplay(textView.visibleRect)
    }

    var fontSize: CGFloat = 13
    /// Whether the window appears active. Only the caret and selection
    /// follow it: the text keeps the active accent, so a window losing
    /// focus never restyles the document.
    private var appearsActive = true

    func setText(_ text: String) {
        coordinator.apply(text: text, fontSize: fontSize, to: textView, caret: 0)
        applySelectionColors()
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    /// Restyles everything, keeping the selection where it still fits and
    /// the scroll offset.
    func replaceTextKeepingPosition(_ text: String) {
        let selection = textView.selectedRange()
        let origin = scrollView.contentView.bounds.origin
        let newLength = (text as NSString).length
        let fits = min(textView.string.utf16.count, newLength)
        textView.setSelectedRange(Self.clamp(selection, to: fits))
        coordinator.apply(text: text, fontSize: fontSize, to: textView)
        applySelectionColors()
        textView.setSelectedRange(Self.clamp(selection, to: newLength))
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    nonisolated static func clamp(_ range: NSRange, to length: Int) -> NSRange {
        let location = min(range.location, length)
        return NSRange(location: location, length: min(range.length, length - location))
    }

    /// Restyles for a new font size or accent.
    func update(fontSize: CGFloat, isActive: Bool, accentTint: SidebarTint?) {
        let restyles = fontSize != self.fontSize || accentTint != coordinator.accentTint
        let recolors = isActive != appearsActive
        self.fontSize = fontSize
        appearsActive = isActive
        coordinator.accentTint = accentTint
        if restyles {
            coordinator.apply(text: textView.string, fontSize: fontSize, to: textView)
            applySelectionColors()
        } else if recolors {
            applySelectionColors()
        }
    }

    private func applySelectionColors() {
        let accent = ThemeChrome.accentNSColor(isActive: appearsActive)
        textView.insertionPointColor = accent
        textView.selectedTextAttributes = [.backgroundColor: accent.withAlphaComponent(0.3)]
    }

    func focus() {
        guard let window, window.firstResponder !== textView else { return }
        window.makeFirstResponder(textView)
    }
}

/// Lays out only around what is visible, so a long file opens and types
/// without laying out its whole text. Keeps a readable column centered in
/// whatever width it has.
final class MarkdownEditorTextView: MarkdownTextView {
    static let readableWidth: CGFloat = 720
    static let minimumSideInset: CGFloat = 24
    static let verticalInset: CGFloat = 20

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let inset = Self.inset(forWidth: newSize.width)
        if textContainerInset != inset { textContainerInset = inset }
    }

    nonisolated static func inset(forWidth width: CGFloat) -> NSSize {
        let column = min(readableWidth, max(0, width - 2 * minimumSideInset))
        return NSSize(width: max(minimumSideInset, ((width - column) / 2).rounded(.down)), height: verticalInset)
    }
}

/// Marks the document edited, and nothing else: the text stays in the text
/// storage rather than flowing through any binding.
final class MarkdownEditorCoordinator: MarkdownTextCoordinator {
    var onEdit: () -> Void = {}

    override func textDidChange(to newText: String, in textView: NSTextView) {
        onEdit()
    }
}
