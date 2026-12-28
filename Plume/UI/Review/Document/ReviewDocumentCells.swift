import AppKit
import SwiftUI

/// A recycled row of the review document. A row spans the document's full
/// width, but draws only through its canvas, which covers the visible part:
/// `pinX` is the visible left edge and `pinWidth` the visible width. That
/// keeps every backing store the size of the viewport, however long the
/// document's widest line.
class ReviewDocumentCell: NSView {
    weak var controller: ReviewDocumentController?
    private(set) var pinX: CGFloat = 0
    private(set) var pinWidth: CGFloat = 0
    private let canvas: ReviewCanvasView?

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier, draws: Bool) {
        canvas = draws ? ReviewCanvasView() : nil
        super.init(frame: .zero)
        self.identifier = identifier
        if let canvas {
            canvas.cell = self
            addSubview(canvas)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func pin(x: CGFloat, width: CGFloat) {
        guard x != pinX || width != pinWidth else { return }
        pinX = x
        pinWidth = width
        needsLayout = true
        redraw()
    }

    func redraw() {
        canvas?.needsDisplay = true
    }

    override func layout() {
        super.layout()
        canvas?.frame = NSRect(x: pinX, y: 0, width: pinWidth, height: bounds.height)
    }

    /// Draws in the row's own coordinates; `rect` is the part to draw.
    func drawContent(_ rect: CGRect, in context: CGContext) {}

    var appearanceValues: ReviewDocumentAppearance? { controller?.appearance }
    var metrics: ReviewDocumentMetrics? { controller?.metrics }

    var row: Int? {
        guard let table = controller?.tableView else { return nil }
        let row = table.row(for: self)
        return row >= 0 ? row : nil
    }
}

@MainActor
protocol ReviewHighlightingCell {
    func refreshHighlight(row: Int)
}

final class ReviewCanvasView: NSView {
    weak var cell: ReviewDocumentCell?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let cell, let context = NSGraphicsContext.current?.cgContext else { return }
        let offset = frame.minX
        context.saveGState()
        context.translateBy(x: -offset, y: 0)
        cell.drawContent(dirtyRect.offsetBy(dx: offset, dy: 0), in: context)
        context.restoreGState()
    }
}

// MARK: - Gutter drawing

/// One line's numbers and marker, as drawn in a gutter.
@MainActor
struct ReviewGutterText {
    var old: CTLine?
    var new: CTLine?
    var marker: CTLine?

    init(_ line: DiffLine?, showsOld: Bool = true, showsNew: Bool = true, appearance: ReviewDocumentAppearance) {
        guard let line else { return }
        func number(_ value: Int?) -> CTLine? {
            value.map {
                CTLineCreateWithAttributedString(NSAttributedString(string: String($0), attributes: [
                    .font: appearance.font, .foregroundColor: appearance.subtle,
                ]))
            }
        }
        old = showsOld ? number(line.oldNumber) : nil
        new = showsNew ? number(line.newNumber) : nil
        let markerText: String? = switch line.kind {
        case .context: nil
        case .added: "+"
        case .removed: "-"
        }
        marker = markerText.map {
            CTLineCreateWithAttributedString(NSAttributedString(string: $0, attributes: [
                .font: appearance.font,
                .foregroundColor: line.kind == .added ? appearance.success : appearance.danger,
            ]))
        }
    }

    /// Draws the numbers in `columns` number columns from `x`, then the
    /// marker, with the hover's `+` over the marker and a thread's bar at
    /// the left edge.
    func draw(
        x: CGFloat,
        height: CGFloat,
        columns: [CTLine?],
        tints: [NSColor],
        hovered: Bool,
        threaded: Bool,
        appearance: ReviewDocumentAppearance,
        metrics: ReviewDocumentMetrics,
        in context: CGContext
    ) {
        let numberWidth = ReviewDocumentMetrics.numberWidth
        let width = CGFloat(columns.count) * (numberWidth + 4) + ReviewDocumentMetrics.markerWidth
        let gutter = CGRect(x: x, y: 0, width: width, height: height)
        appearance.background.setFill()
        gutter.fill()
        for tint in tints {
            tint.setFill()
            gutter.fill(using: .sourceOver)
        }
        for (index, number) in columns.enumerated() {
            guard let number else { continue }
            let numberSize = CGFloat(CTLineGetTypographicBounds(number, nil, nil, nil))
            let right = x + CGFloat(index + 1) * (numberWidth + 4) - 4
            ReviewDocumentText.draw(number, at: CGPoint(x: right - numberSize, y: 0), baseline: metrics.baseline, in: context)
        }
        let markerX = x + CGFloat(columns.count) * (numberWidth + 4)
        if hovered {
            let side = min(metrics.lineHeight - 2, ReviewDocumentMetrics.markerWidth + 2)
            let box = CGRect(x: markerX + (ReviewDocumentMetrics.markerWidth - side) / 2, y: (metrics.lineHeight - side) / 2, width: side, height: side)
            appearance.attention.setFill()
            NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
            ReviewDocumentSymbols.draw("plus", color: appearance.background, size: side * 0.6, in: box)
        } else if let marker {
            let markerSize = CGFloat(CTLineGetTypographicBounds(marker, nil, nil, nil))
            ReviewDocumentText.draw(
                marker, at: CGPoint(x: markerX + (ReviewDocumentMetrics.markerWidth - markerSize) / 2, y: 0),
                baseline: metrics.baseline, in: context
            )
        }
        if threaded {
            appearance.attention.setFill()
            CGRect(x: x, y: 0, width: 3, height: height).fill()
        }
    }
}

// MARK: - Lines

final class ReviewLineCell: ReviewDocumentCell, ReviewHighlightingCell {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("review-line")

    let gutter = ReviewGutterView()
    private var line: DiffLine?
    private var text: CTLine?
    private var textWidth: CGFloat = 0
    private var wrappedText: CTFramesetter?
    private var gutterText: ReviewGutterText?
    private var drawnHighlight: ReviewLineHighlight?

    init() {
        super.init(identifier: Self.reuseIdentifier, draws: true)
        addSubview(gutter)
    }

    func refreshHighlight(row: Int) {
        if controller?.highlight(ofRow: row) != drawnHighlight { redraw() }
    }

    func configure(path: String, line: DiffLine, spans: [CodeSyntax.Span], wraps: Bool, commentable: Bool, controller: ReviewDocumentController) {
        self.controller = controller
        self.line = line
        let appearance = controller.appearance
        let attributed = ReviewDocumentText.attributed(
            line.text, spans: spans, appearance: appearance, metrics: controller.metrics,
            breaks: wraps ? ReviewTokenBreaks(line.text) : nil
        )
        if wraps {
            wrappedText = CTFramesetterCreateWithAttributedString(attributed)
            text = nil
        } else {
            let text = CTLineCreateWithAttributedString(attributed)
            self.text = text
            textWidth = CGFloat(CTLineGetTypographicBounds(text, nil, nil, nil))
            wrappedText = nil
        }
        gutterText = ReviewGutterText(line, appearance: appearance)
        gutter.configure(path: path, line: line, side: nil, commentable: commentable, controller: controller)
        redraw()
    }

    override func layout() {
        super.layout()
        gutter.frame = NSRect(x: pinX, y: 0, width: ReviewDocumentMetrics.gutterWidth, height: bounds.height)
    }

    override func drawContent(_ rect: CGRect, in context: CGContext) {
        guard let line, let controller, let appearance = appearanceValues, let metrics else { return }
        let row = row ?? -1
        let highlight = controller.highlight(ofRow: row)
        drawnHighlight = highlight
        let tints = [appearance.tint(for: line.kind), highlight.map { appearance.tint(for: $0) }].compactMap { $0 }
        for tint in tints {
            tint.setFill()
            rect.fill(using: .sourceOver)
        }
        let codeX = ReviewDocumentMetrics.gutterWidth + ReviewDocumentMetrics.textInset
        if let wrappedText {
            let frame = CGRect(x: pinX + codeX, y: 1, width: max(pinWidth - codeX - 8, 1), height: bounds.height - 2)
            ReviewDocumentText.draw(wrappedText, in: frame, context: context)
        } else if let text {
            ReviewDocumentText.draw(text, at: CGPoint(x: codeX, y: 0), baseline: metrics.baseline, in: context)
            if line.missingNewline {
                ReviewDocumentSymbols.draw(
                    "return", color: appearance.danger, size: appearance.font.pointSize * 0.8,
                    in: CGRect(x: codeX + textWidth + 4, y: 0, width: metrics.lineHeight, height: metrics.lineHeight)
                )
            }
        }
        gutterText?.draw(
            x: pinX, height: bounds.height, columns: [gutterText?.old, gutterText?.new], tints: tints,
            hovered: controller.isHovered(row: row, side: nil), threaded: !controller.threadSides(ofRow: row).isEmpty,
            appearance: appearance, metrics: metrics, in: context
        )
    }
}

/// Both sides of a line pair, each half with its own gutter, tint and
/// wrapped text. An empty half is a flat wash.
final class ReviewSplitLineCell: ReviewDocumentCell, ReviewHighlightingCell {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("review-split-line")

    private let leftGutter = ReviewGutterView()
    private let rightGutter = ReviewGutterView()
    private var split = ReviewSplitLine()
    private var leftText: CTFramesetter?
    private var rightText: CTFramesetter?
    private var leftBreaks: ReviewTokenBreaks?
    private var rightBreaks: ReviewTokenBreaks?
    private var leftGutterText: ReviewGutterText?
    private var rightGutterText: ReviewGutterText?
    private var drawnHighlight: ReviewLineHighlight?

    init() {
        super.init(identifier: Self.reuseIdentifier, draws: true)
        addSubview(leftGutter)
        addSubview(rightGutter)
    }

    func refreshHighlight(row: Int) {
        if controller?.highlight(ofRow: row) != drawnHighlight { redraw() }
    }

    func configure(path: String, split: ReviewSplitLine, commentable: Bool, controller: ReviewDocumentController) {
        self.controller = controller
        self.split = split
        let appearance = controller.appearance
        let metrics = controller.metrics
        leftBreaks = split.left.map { ReviewTokenBreaks($0.text) }
        rightBreaks = split.right.map { ReviewTokenBreaks($0.text) }
        leftText = split.left.map {
            CTFramesetterCreateWithAttributedString(ReviewDocumentText.attributed(
                $0.text, spans: split.leftSpans, appearance: appearance, metrics: metrics, breaks: leftBreaks
            ))
        }
        rightText = split.right.map {
            CTFramesetterCreateWithAttributedString(ReviewDocumentText.attributed(
                $0.text, spans: split.rightSpans, appearance: appearance, metrics: metrics, breaks: rightBreaks
            ))
        }
        leftGutterText = ReviewGutterText(split.left, showsNew: false, appearance: appearance)
        rightGutterText = ReviewGutterText(split.right, showsOld: false, appearance: appearance)
        leftGutter.isHidden = split.left == nil
        rightGutter.isHidden = split.right == nil
        if let left = split.left { leftGutter.configure(path: path, line: left, side: .old, commentable: commentable, controller: controller) }
        if let right = split.right { rightGutter.configure(path: path, line: right, side: .new, commentable: commentable, controller: controller) }
        redraw()
    }

    private var half: CGFloat { floor(pinWidth / 2) }

    override func layout() {
        super.layout()
        let width = ReviewDocumentMetrics.splitGutterWidth
        leftGutter.frame = NSRect(x: pinX, y: 0, width: width, height: bounds.height)
        rightGutter.frame = NSRect(x: pinX + half, y: 0, width: width, height: bounds.height)
    }

    override func drawContent(_ rect: CGRect, in context: CGContext) {
        guard let controller, let appearance = appearanceValues, let metrics else { return }
        let row = row ?? -1
        let highlight = controller.highlight(ofRow: row)
        drawnHighlight = highlight
        let threads = controller.threadSides(ofRow: row)
        let sides: [(DiffSide, DiffLine?, CTFramesetter?, ReviewGutterText?, Range<Int>?, CGFloat, CGFloat)] = [
            (.old, split.left, leftText, leftGutterText, split.leftEmphasis.map { leftBreaks?.range($0) ?? $0 }, pinX, half),
            (.new, split.right, rightText, rightGutterText, split.rightEmphasis.map { rightBreaks?.range($0) ?? $0 }, pinX + half, pinWidth - half),
        ]
        for (side, line, text, gutterText, emphasis, x, width) in sides {
            let area = CGRect(x: x, y: 0, width: width, height: bounds.height)
            guard let line else {
                drawEmpty(area, appearance: appearance)
                continue
            }
            let selecting = highlight == .selecting && controller.selectingSide == side
            let sideHighlight: ReviewLineHighlight? = selecting ? .selecting : highlight == .drafted ? .drafted : nil
            let tints = [appearance.tint(for: line.kind), sideHighlight.map { appearance.tint(for: $0) }].compactMap { $0 }
            for tint in tints {
                tint.setFill()
                area.fill(using: .sourceOver)
            }
            let codeX = x + ReviewDocumentMetrics.splitGutterWidth + ReviewDocumentMetrics.textInset
            if let text {
                ReviewDocumentText.draw(
                    text, in: CGRect(x: codeX, y: 1, width: max(area.maxX - codeX - 8, 1), height: bounds.height - 2),
                    context: context,
                    emphasis: emphasis.map { ($0, appearance.emphasisTint(for: line.kind)) }
                )
            }
            let number = side == .old ? gutterText?.old : gutterText?.new
            gutterText?.draw(
                x: x, height: bounds.height, columns: [number], tints: tints,
                hovered: controller.isHovered(row: row, side: side), threaded: threads.contains(side),
                appearance: appearance, metrics: metrics, in: context
            )
        }
        appearance.divider.setFill()
        CGRect(x: pinX + half, y: 0, width: 1, height: bounds.height).fill(using: .sourceOver)
    }

    private func drawEmpty(_ area: CGRect, appearance: ReviewDocumentAppearance) {
        appearance.emptySideTint.setFill()
        area.fill(using: .sourceOver)
    }
}

/// Where a click or drag drafts a comment. It draws nothing — the row draws
/// the numbers — and hands the press to the controller's
/// `ReviewGutterInteraction`, which follows the drag in rows rather than
/// views, since this view's row can scroll away and be reused mid-drag.
final class ReviewGutterView: NSView {
    private weak var controller: ReviewDocumentController?
    private var side: DiffSide?
    private lazy var registration = AppKitControlRegistration(view: self)

    override var isFlipped: Bool { true }

    private static let commentHelp = "Comment on this line; drag or shift-click to comment on a range"
    private var isCommentable = true

    init() {
        super.init(frame: .zero)
        toolTip = Self.commentHelp
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    /// `side` is set in the split layout, where each half has a gutter.
    func configure(path: String, line: DiffLine, side: DiffSide?, commentable: Bool, controller: ReviewDocumentController) {
        self.controller = controller
        self.side = side
        var label = "\(path):\(line.oldNumber.map(String.init) ?? "-"):\(line.newNumber.map(String.init) ?? "-")"
        if let side { label += ":\(side.rawValue)" }
        if commentable != isCommentable {
            isCommentable = commentable
            toolTip = commentable ? Self.commentHelp : nil
            window?.invalidateCursorRects(for: self)
        }
        // `extend` is a shift-click, which drafts from the last draft's first
        // line to this one.
        registration.set(
            id: AccessibilityID.reviewDiffGutter,
            label: label,
            value: commentable ? nil : "uncommentable",
            invoke: { [weak self] in self?.click(extending: false) },
            setValue: { [weak self] command in
                if command == "extend" { self?.click(extending: true) }
            }
        )
    }

    private func click(extending: Bool) {
        guard let row else { return }
        controller?.gutter.click(row: row, side: side, extending: extending)
    }

    private var row: Int? {
        guard let table = controller?.tableView else { return nil }
        let row = table.row(for: self)
        return row >= 0 ? row : nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registration.sync()
    }

    override func resetCursorRects() {
        if isCommentable { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseDown(with event: NSEvent) {
        guard let row else { return }
        controller?.gutter.mouseDown(row: row, side: side, event: event)
    }
}

// MARK: - Hunks

final class ReviewHunkCell: ReviewDocumentCell {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("review-hunk")
    private var text: CTLine?

    init() { super.init(identifier: Self.reuseIdentifier, draws: true) }

    func configure(header: String, controller: ReviewDocumentController) {
        self.controller = controller
        text = CTLineCreateWithAttributedString(NSAttributedString(string: header, attributes: [
            .font: controller.appearance.font, .foregroundColor: controller.appearance.attention,
        ]))
        redraw()
    }

    override func drawContent(_ rect: CGRect, in context: CGContext) {
        guard let appearance = appearanceValues, let metrics, let text else { return }
        appearance.hunkTint.setFill()
        rect.fill(using: .sourceOver)
        let y = (bounds.height - metrics.lineHeight) / 2
        let x = pinX + ReviewDocumentMetrics.gutterWidth + ReviewDocumentMetrics.textInset
        ReviewDocumentText.draw(
            ReviewDocumentText.fitted(text, width: pinX + pinWidth - x - 8, truncation: .end, appearance: appearance),
            at: CGPoint(x: x, y: y), baseline: metrics.baseline, in: context
        )
    }
}

/// A run of hidden lines: the hunk header below it, if any, how many lines
/// it hides, and buttons in the gutter that show more of it.
final class ReviewExpanderCell: ReviewDocumentCell {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("review-expander")

    private var path = ""
    private var gap: ReviewGapRow?
    private var text: CTLine?
    private let up = ReviewExpanderCell.button("arrow.up.to.line.compact", help: "Show \(ReviewModel.expandStep) more lines")
    private let down = ReviewExpanderCell.button("arrow.down.to.line.compact", help: "Show \(ReviewModel.expandStep) more lines")
    private let all = ReviewExpanderCell.button("arrow.up.and.down", help: "Show all hidden lines")
    private lazy var registration = AppKitControlRegistration(view: self)
    private lazy var upRegistration = AppKitControlRegistration(view: up)
    private lazy var downRegistration = AppKitControlRegistration(view: down)
    private lazy var allRegistration = AppKitControlRegistration(view: all)

    init() {
        super.init(identifier: Self.reuseIdentifier, draws: true)
        for button in [up, down, all] {
            button.target = self
            addSubview(button)
        }
        up.action = #selector(expandUp)
        down.action = #selector(expandDown)
        all.action = #selector(expandAll)
    }

    private static func button(_ symbol: String, help: String) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: help) ?? NSImage(), target: nil, action: nil)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.toolTip = help
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        return button
    }

    /// Which buttons a gap shows: one that shows everything when the gap is
    /// no longer than a step, else a step toward each hunk beside it.
    static func directions(for gap: ReviewGapRow) -> [ReviewModel.ExpandDirection] {
        if !gap.isCountKnown { return [.down, .all] }
        if gap.gap.count <= ReviewModel.expandStep { return [.all] }
        if gap.isTop { return [.up, .all] }
        if gap.isBottom { return [.down, .all] }
        return [.down, .up, .all]
    }

    func configure(path: String, gap: ReviewGapRow, controller: ReviewDocumentController) {
        self.controller = controller
        self.path = path
        self.gap = gap
        let appearance = controller.appearance
        let hidden = !gap.isCountKnown ? "More lines below" : gap.gap.count == 1 ? "1 hidden line" : "\(gap.gap.count) hidden lines"
        let string = NSMutableAttributedString()
        if let header = gap.header {
            string.append(NSAttributedString(string: header + "  ", attributes: [.font: appearance.font, .foregroundColor: appearance.attention]))
        }
        string.append(NSAttributedString(string: hidden, attributes: [.font: appearance.font, .foregroundColor: appearance.subtle]))
        text = CTLineCreateWithAttributedString(string)
        let directions = Self.directions(for: gap)
        up.isHidden = !directions.contains(.up)
        down.isHidden = !directions.contains(.down)
        all.isHidden = !directions.contains(.all)
        for button in [up, down, all] { button.contentTintColor = appearance.subtle }
        let label = gap.isCountKnown ? "\(path):\(gap.gap.new.lowerBound)-\(gap.gap.new.upperBound - 1)" : "\(path):\(gap.gap.new.lowerBound)-end"
        registration.set(id: AccessibilityID.reviewExpander, label: label, value: gap.isCountKnown ? "\(gap.gap.count)" : "unknown", invoke: nil)
        for (button, registration, direction, id) in [
            (up, upRegistration, ReviewModel.ExpandDirection.up, AccessibilityID.reviewExpandUp),
            (down, downRegistration, .down, AccessibilityID.reviewExpandDown),
            (all, allRegistration, .all, AccessibilityID.reviewExpandAll),
        ] {
            if button.isHidden {
                registration.clear()
            } else {
                registration.set(id: id, label: label) { [weak self] in self?.expand(direction) }
            }
        }
        needsLayout = true
        redraw()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for registration in [registration, upRegistration, downRegistration, allRegistration] { registration.sync() }
    }

    override func layout() {
        super.layout()
        let visible = [down, up, all].filter { !$0.isHidden }
        let size: CGFloat = 18
        var x = pinX + 6
        for button in visible {
            button.frame = NSRect(x: x, y: (bounds.height - size) / 2, width: size, height: size)
            x += size + 2
        }
    }

    @objc private func expandUp() { expand(.up) }
    @objc private func expandDown() { expand(.down) }
    @objc private func expandAll() { expand(.all) }

    private func expand(_ direction: ReviewModel.ExpandDirection) {
        guard let gap else { return }
        controller?.actions.expand(path, gap.gap, direction)
    }

    override func drawContent(_ rect: CGRect, in context: CGContext) {
        guard let appearance = appearanceValues, let metrics, let text else { return }
        appearance.hunkTint.setFill()
        rect.fill(using: .sourceOver)
        appearance.hunkTint.setFill()
        CGRect(x: pinX, y: 0, width: ReviewDocumentMetrics.gutterWidth, height: bounds.height).fill(using: .sourceOver)
        let y = (bounds.height - metrics.lineHeight) / 2
        let x = pinX + ReviewDocumentMetrics.gutterWidth + ReviewDocumentMetrics.textInset
        // Middle, so the hidden-line count at the end stays readable.
        ReviewDocumentText.draw(
            ReviewDocumentText.fitted(text, width: pinX + pinWidth - x - 8, truncation: .middle, appearance: appearance),
            at: CGPoint(x: x, y: y), baseline: metrics.baseline, in: context
        )
    }
}

// MARK: - File headers

/// A file's path, its change at a glance, and the fold. A click anywhere on
/// it, except its buttons, folds or unfolds the file.
final class ReviewFileHeaderCell: ReviewDocumentCell {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("review-file-header")
    static let topGap: CGFloat = Spacing.xs

    private var file: DiffFileSummary?
    private var collapsed = false
    private var comments = 0
    private let copyButton = NSButton(
        image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy path") ?? NSImage(),
        target: nil, action: nil
    )
    private lazy var registration = AppKitControlRegistration(view: self)
    private lazy var copyRegistration = AppKitControlRegistration(view: copyButton)

    init() {
        super.init(identifier: Self.reuseIdentifier, draws: true)
        copyButton.isBordered = false
        copyButton.imagePosition = .imageOnly
        copyButton.toolTip = "Copy path"
        copyButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        copyButton.target = self
        copyButton.action = #selector(copyPath)
        addSubview(copyButton)
    }

    func configure(file: DiffFileSummary, collapsed: Bool, comments: Int, controller: ReviewDocumentController) {
        self.controller = controller
        self.file = file
        self.collapsed = collapsed
        self.comments = comments
        copyButton.contentTintColor = controller.appearance.subtle
        registration.set(
            id: AccessibilityID.reviewFileHeader, label: file.path, value: collapsed ? "collapsed" : "expanded"
        ) { [weak controller] in
            controller?.actions.toggleCollapsed(file.path)
        }
        copyRegistration.set(id: AccessibilityID.reviewCopyPathButton, label: file.path) { [weak self] in self?.copyPath() }
        needsLayout = true
        redraw()
    }

    @objc private func copyPath() {
        guard let file else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(file.path, forType: .string)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registration.sync()
        copyRegistration.sync()
    }

    private static let copySize: CGFloat = 18

    override func layout() {
        super.layout()
        let bandHeight = bounds.height - Self.topGap
        copyButton.frame = NSRect(
            x: pinX + pinWidth - 8 - Self.copySize, y: Self.topGap + (bandHeight - Self.copySize) / 2,
            width: Self.copySize, height: Self.copySize
        )
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard let file, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        controller?.actions.toggleCollapsed(file.path)
    }

    override func drawContent(_ rect: CGRect, in context: CGContext) {
        guard let file, let appearance = appearanceValues, let metrics else { return }
        let band = CGRect(x: pinX, y: Self.topGap, width: pinWidth, height: bounds.height - Self.topGap)
        appearance.headerTint.setFill()
        band.fill(using: .sourceOver)
        appearance.divider.setFill()
        CGRect(x: band.minX, y: band.minY, width: band.width, height: 1).fill(using: .sourceOver)
        CGRect(x: band.minX, y: band.maxY - 1, width: band.width, height: 1).fill(using: .sourceOver)

        let textTop = band.minY + (band.height - metrics.lineHeight) / 2
        let midY = band.midY
        var left = band.minX + 10
        ReviewDocumentSymbols.draw(
            collapsed ? "chevron.right" : "chevron.down", color: appearance.subtle, size: 9,
            in: CGRect(x: left, y: midY - 6, width: 12, height: 12)
        )
        left += 18
        let badge = line(file.kind.badge, color: appearance.color(for: file.kind), appearance: appearance)
        ReviewDocumentText.draw(badge, at: CGPoint(x: left, y: textTop), baseline: metrics.baseline, in: context)
        left += Self.width(of: badge) + 10

        var right = band.maxX - 16 - Self.copySize
        let counts = counts(of: file, appearance: appearance)
        right -= Self.width(of: counts)
        ReviewDocumentText.draw(counts, at: CGPoint(x: right, y: textTop), baseline: metrics.baseline, in: context)
        right -= 10
        let boxes = ReviewChangeMagnitude.boxCount(changedLines: file.changedLines)
        if boxes > 0 {
            appearance.color(for: ReviewChangeMagnitude.tint(added: file.addedLines, removed: file.removedLines)).setFill()
            let sides = (0 ..< boxes).map(ReviewChangeMagnitude.side(ofBox:))
            let total = sides.reduce(0, +) + CGFloat(boxes - 1) * 2
            var x = right - total
            let bottom = midY + (sides.last ?? 0) / 2
            for side in sides {
                NSBezierPath(roundedRect: CGRect(x: x, y: bottom - side, width: side, height: side), xRadius: 1.5, yRadius: 1.5).fill()
                x += side + 2
            }
            right -= total + 10
        }
        if comments > 0 {
            let count = line("\(comments)", color: appearance.background, appearance: appearance)
            let countWidth = Self.width(of: count)
            let pill = CGRect(x: right - countWidth - 22, y: midY - metrics.lineHeight / 2, width: countWidth + 22, height: metrics.lineHeight)
            appearance.attention.setFill()
            NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
            ReviewDocumentSymbols.draw(
                "text.bubble.fill", color: appearance.background, size: 8,
                in: CGRect(x: pill.minX + 4, y: pill.minY, width: 10, height: pill.height)
            )
            ReviewDocumentText.draw(count, at: CGPoint(x: pill.minX + 16, y: pill.minY), baseline: metrics.baseline, in: context)
            right = pill.minX - 10
        }
        let pathLine = CTLineCreateWithAttributedString(title(of: file, appearance: appearance))
        let available = max(right - left, 20)
        let fitted = Self.width(of: pathLine) <= available
            ? pathLine
            : CTLineCreateTruncatedLine(pathLine, available, .start, line("…", color: appearance.subtle, appearance: appearance)) ?? pathLine
        ReviewDocumentText.draw(fitted, at: CGPoint(x: left, y: textTop), baseline: metrics.baseline, in: context)
    }

    /// The path with its directory dimmed, or both paths for a rename.
    private func title(of file: DiffFileSummary, appearance: ReviewDocumentAppearance) -> NSAttributedString {
        let string = NSMutableAttributedString()
        func append(_ path: String) {
            let name = (path as NSString).lastPathComponent
            let directory = String(path.dropLast(name.count))
            string.append(NSAttributedString(string: directory, attributes: [.font: appearance.font, .foregroundColor: appearance.subtle]))
            string.append(NSAttributedString(string: name, attributes: [.font: appearance.font, .foregroundColor: appearance.foreground]))
        }
        if let oldPath = file.oldPath {
            append(oldPath)
            string.append(NSAttributedString(string: " → ", attributes: [.font: appearance.font, .foregroundColor: appearance.subtle]))
        }
        append(file.path)
        return string
    }

    private func line(_ text: String, color: NSColor, appearance: ReviewDocumentAppearance) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: appearance.font, .foregroundColor: color,
        ]))
    }

    private func counts(of file: DiffFileSummary, appearance: ReviewDocumentAppearance) -> CTLine {
        if let label = file.uncountedLabel {
            return line(label, color: appearance.subtle, appearance: appearance)
        }
        let font = appearance.font
        let string = NSMutableAttributedString(string: "+\(file.addedLines)", attributes: [.font: font, .foregroundColor: appearance.success])
        string.append(NSAttributedString(string: " −\(file.removedLines)", attributes: [.font: font, .foregroundColor: appearance.danger]))
        return CTLineCreateWithAttributedString(string)
    }

    private static func width(of line: CTLine) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }
}

// MARK: - Placeholders

/// What stands in for a file's lines. A pending file's row can be very tall,
/// so this cell has no canvas and keeps its controls at its top.
final class ReviewPlaceholderCell: ReviewDocumentCell {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("review-placeholder")
    static let tooLargeHeight: CGFloat = 64

    private let label = NSTextField(labelWithString: "")
    private let loadButton = NSButton(title: "Load Anyway", target: nil, action: nil)
    private var path = ""
    private lazy var registration = AppKitControlRegistration(view: loadButton)

    init() {
        super.init(identifier: Self.reuseIdentifier, draws: false)
        label.lineBreakMode = .byTruncatingTail
        loadButton.controlSize = .small
        loadButton.bezelStyle = .push
        loadButton.target = self
        loadButton.action = #selector(loadAnyway)
        addSubview(label)
        addSubview(loadButton)
    }

    func configure(path: String, placeholder: ReviewFilePlaceholder, controller: ReviewDocumentController) {
        self.controller = controller
        self.path = path
        let appearance = controller.appearance
        label.font = appearance.font
        label.textColor = appearance.subtle
        loadButton.isHidden = true
        switch placeholder {
        case .pending:
            label.stringValue = "Loading…"
        case .binary:
            label.stringValue = "Binary file"
        case .empty:
            label.stringValue = "No line changes"
        case .failed(let message):
            label.stringValue = message
            label.textColor = appearance.danger
        case .tooLarge(let changedLines):
            label.stringValue = changedLines.map { "\($0) changed lines — too large to show by default" }
                ?? "Too large to count — not shown by default"
            loadButton.isHidden = false
        }
        if loadButton.isHidden {
            registration.clear()
        } else {
            registration.set(id: AccessibilityID.reviewLoadAnywayButton, label: path) { [weak self] in self?.loadAnyway() }
        }
        needsLayout = true
    }

    @objc private func loadAnyway() {
        controller?.actions.loadAnyway(path)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registration.sync()
    }

    override func layout() {
        super.layout()
        let x = pinX + ReviewDocumentMetrics.gutterWidth + ReviewDocumentMetrics.textInset
        let width = max(pinWidth - (x - pinX) - 12, 20)
        let labelHeight = label.intrinsicContentSize.height
        label.frame = NSRect(x: x, y: 10, width: width, height: labelHeight)
        let buttonSize = loadButton.intrinsicContentSize
        loadButton.frame = NSRect(x: x, y: 14 + labelHeight, width: buttonSize.width, height: buttonSize.height)
    }
}

// MARK: - Images

/// A changed image, before and after, laid out by `ReviewImageLayout`. The
/// canvas draws the captions and notes, and each image is a view of its own,
/// so a resize scales it without redrawing.
final class ReviewImageCell: ReviewDocumentCell {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("review-image")

    private var path: String?
    private var pair = DiffImagePair()
    private let tiles = [ReviewImageTile(), ReviewImageTile()]
    private lazy var registration = AppKitControlRegistration(view: self)

    init() {
        super.init(identifier: Self.reuseIdentifier, draws: true)
        tiles.forEach(addSubview)
    }

    func configure(path: String, pair: DiffImagePair, controller: ReviewDocumentController) {
        self.controller = controller
        self.path = path
        self.pair = pair
        registration.set(id: AccessibilityID.reviewImageDiff, label: path, value: pair.summary, invoke: nil)
        needsLayout = true
        redraw()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registration.sync()
    }

    /// Shows a newer `pair` of the same file, fading from the last when the
    /// files' bytes differ. False when the cell shows another file.
    func update(path: String, pair: DiffImagePair, controller: ReviewDocumentController) -> Bool {
        guard path == self.path else { return false }
        if window != nil, pair.withoutPixels != self.pair.withoutPixels { ImageCrossfade.begin(on: layer) }
        configure(path: path, pair: pair, controller: controller)
        return true
    }

    private var imageLayout: ReviewImageLayout? {
        controller.map { ReviewImageLayout(pair, width: $0.imageWidth, captionHeight: $0.metrics.lineHeight) }
    }

    override func layout() {
        super.layout()
        let slots = imageLayout?.slots ?? []
        for (index, tile) in tiles.enumerated() {
            let slot = index < slots.count ? slots[index] : nil
            tile.isHidden = slot?.side.pixelSize == nil
            guard let slot, !tile.isHidden, let appearance = appearanceValues else {
                tile.image = nil
                continue
            }
            tile.frame = slot.content.offsetBy(dx: pinX, dy: 0)
            tile.show(slot.side.image, appearance: appearance)
        }
    }

    override func drawContent(_ rect: CGRect, in context: CGContext) {
        guard let appearance = appearanceValues, let metrics, let imageLayout else { return }
        for slot in imageLayout.slots {
            let color: NSColor = switch slot.role {
            case .before, .deleted: appearance.danger
            case .after, .added: appearance.success
            case .unchanged: appearance.subtle
            }
            draw(slot.role.title, details: slot.side.details, color: color, in: slot.caption.offsetBy(dx: pinX, dy: 0), context: context)
            guard let note = slot.side.note else { continue }
            let box = slot.content.offsetBy(dx: pinX, dy: 0)
            appearance.emptySideTint.setFill()
            NSBezierPath(roundedRect: box, xRadius: ReviewImageTile.cornerRadius, yRadius: ReviewImageTile.cornerRadius).fill()
            let text = CTLineCreateWithAttributedString(NSAttributedString(string: note, attributes: [
                .font: appearance.font, .foregroundColor: appearance.subtle,
            ]))
            let fitted = ReviewDocumentText.fitted(text, width: box.width - 24, truncation: .end, appearance: appearance)
            let width = CGFloat(CTLineGetTypographicBounds(fitted, nil, nil, nil))
            ReviewDocumentText.draw(
                fitted, at: CGPoint(x: box.midX - width / 2, y: box.midY - metrics.lineHeight / 2),
                baseline: metrics.baseline, in: context
            )
        }
    }

    private func draw(_ title: String, details: [String], color: NSColor, in rect: CGRect, context: CGContext) {
        guard let appearance = appearanceValues, let metrics else { return }
        let line = Self.caption(title, details: details, color: color, width: rect.width, appearance: appearance)
        ReviewDocumentText.draw(line, at: rect.origin, baseline: metrics.baseline, in: context)
    }

    /// The title and the first of `details` that fits beside it in `width`,
    /// or the last when none does.
    static func caption(_ title: String, details: [String], color: NSColor, width: CGFloat, appearance: ReviewDocumentAppearance) -> CTLine {
        let lines = details.map { detail in
            let string = NSMutableAttributedString(string: title, attributes: [.font: appearance.font, .foregroundColor: color])
            if !detail.isEmpty {
                string.append(NSAttributedString(string: "  \(detail)", attributes: [.font: appearance.font, .foregroundColor: appearance.subtle]))
            }
            return CTLineCreateWithAttributedString(string)
        }
        let line = lines.first { CGFloat(CTLineGetTypographicBounds($0, nil, nil, nil)) <= width } ?? lines[lines.count - 1]
        return ReviewDocumentText.fitted(line, width: width, truncation: .end, appearance: appearance)
    }
}

/// One image over a checkerboard, so transparent pixels and white edges show.
final class ReviewImageTile: NSView {
    static let cornerRadius: CGFloat = CornerRadius.medium

    var image: CGImage? {
        didSet { if image !== oldValue { needsDisplay = true } }
    }

    private var appearanceValues: ReviewDocumentAppearance?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var wantsUpdateLayer: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ image: CGImage?, appearance: ReviewDocumentAppearance) {
        self.image = image
        guard appearance != appearanceValues else { return }
        appearanceValues = appearance
        needsDisplay = true
    }

    override func updateLayer() {
        guard let layer, let appearanceValues else { return }
        layer.contents = image
        layer.contentsGravity = .resize
        layer.minificationFilter = .trilinear
        layer.backgroundColor = appearanceValues.imageBackdrop.checkerboard.cgColor
        layer.borderColor = appearanceValues.imageBackdrop.edge.cgColor
        layer.borderWidth = ImageBackdrop.edgeWidth
        layer.cornerRadius = Self.cornerRadius
        layer.masksToBounds = true
    }
}

// MARK: - Drafts and threads

/// A draft or a thread, as SwiftUI: one host per visible row, never per line.
final class ReviewHostingCell: ReviewDocumentCell {
    static let commentIdentifier = NSUserInterfaceItemIdentifier("review-comment")
    static let threadIdentifier = NSUserInterfaceItemIdentifier("review-thread")
    static let leadingIdentifier = NSUserInterfaceItemIdentifier("review-leading")

    private let host = NSHostingView(rootView: AnyView(EmptyView()))
    private(set) var key: String?

    override init(identifier: NSUserInterfaceItemIdentifier, draws: Bool = false) {
        super.init(identifier: identifier, draws: false)
        host.sizingOptions = []
        addSubview(host)
    }

    /// `force` replaces the view even for the same key.
    func configure(key: String, root: AnyView, controller: ReviewDocumentController, force: Bool = false) {
        self.controller = controller
        guard force || key != self.key else { return }
        self.key = key
        host.rootView = root
    }

    override func layout() {
        super.layout()
        host.frame = NSRect(x: pinX, y: 0, width: pinWidth, height: bounds.height)
    }
}

// MARK: - Symbols

@MainActor
enum ReviewDocumentSymbols {
    static func draw(_ name: String, color: NSColor, size: CGFloat, in rect: CGRect) {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        let imageSize = image.size
        let target = CGRect(
            x: rect.midX - imageSize.width / 2, y: rect.midY - imageSize.height / 2,
            width: imageSize.width, height: imageSize.height
        )
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
