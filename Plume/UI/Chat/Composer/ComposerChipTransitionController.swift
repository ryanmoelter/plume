import AppKit
import QuartzCore
import os

/// Animates a composer chip turning into text and back, or changing size.
/// Every change with reduced motion applies at once.
/// `MarkdownTextView` and `MarkdownTextCoordinator` call it, and only the
/// composer sets one, so a markdown tab never animates its chips.
@MainActor
protocol ComposerChipTransitioning: AnyObject {
    var isEnabled: Bool { get }
    /// Called before an edit reaches the text storage, while the layout
    /// still shows the old text.
    func prepare(edit: ComposerChipTransition.Edit, replacement: String, in textView: MarkdownTextView)
    /// Called before a restyle applies new chips, while the old ones still
    /// show.
    func chipsWillChange(from old: [ComposerReferenceChip], to new: [ComposerReferenceChip], in textView: MarkdownTextView)
    /// Called before a restyle that doesn't animate applies new chips.
    func chipsWillChangeAtOnce(from old: [ComposerReferenceChip], to new: [ComposerReferenceChip])
    /// Called once a restyle's chips are styled, laid out and fitted.
    func chipsDidSettle(in textView: MarkdownTextView)
    func selectionDidChange(_ ranges: [NSValue])
    /// Ends any running animation at once, showing the live text view.
    func finish()
}

/// Draws a transition over the live text view, which already has its final
/// layout, on layers in `ComposerChipTransitionOverlay`.
///
/// A change that keeps its line breaks slides, drawn from two bitmaps, the
/// one before the change and the one after, with the text view hidden until
/// the animation ends.
///
/// A change that moves line breaks or the text's height crossfades instead:
/// a bitmap of the old text fades out while a mask fades the live text in.
/// SwiftUI gives the composer its new height a frame or two late, so no
/// bitmap could show the text after the change. It needs `fieldEdge`, whose
/// height eases with it. Without one the change applies at once.
@MainActor
final class ComposerChipTransitionController: ComposerChipTransitioning {
    private weak var textView: MarkdownTextView?
    private let overlay: ComposerChipTransitionOverlay

    init(textView: MarkdownTextView, overlay: ComposerChipTransitionOverlay) {
        self.textView = textView
        self.overlay = overlay
    }

    static let duration: CFTimeInterval = 0.18

    var fieldEdge: ComposerFieldEdge?
    /// The height the composer rests at with the text as it is, or nil when
    /// that doesn't show all of it.
    var wholeTextHeight: () -> CGFloat? = { nil }

    /// Calls back when the animations added in the current transaction end.
    var onAnimationsEnd: (@escaping () -> Void) -> Void = { CATransaction.setCompletionBlock($0) }
    /// Ends a transition whose completion never comes. Fires on the main queue.
    var fallbackScheduler: any TimeoutScheduler = DispatchTimeoutScheduler(queue: .main)

    #if DEBUG
    /// Replaces the duration, for tests that act mid-transition.
    var durationOverride: CFTimeInterval?
    private(set) var captureCount = 0
    private(set) var lastSlides: [ComposerChipTransition.LineSlide]?
    private(set) var lastReflow: ComposerChipTransition.Reflow?
    /// Whether the before image hid the text at each after capture.
    private(set) var coveredAtCapture: [Bool] = []
    #endif

    var isEnabled: Bool {
        guard let textView else { return false }
        return textView.markdownMetrics != nil && textView.window != nil
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && AppSettings.shared.animateChatMotion
    }

    var isRunning: Bool { running != nil }

    private struct Before {
        var capture: Capture
        /// `capture` with no chip washes, when a chip stays through the change.
        var unwashed: Capture?
        var geometry: ComposerChipTransition.Geometry
        var spans: [ComposerChipTransition.ChangedSpan]
        var edit: ComposerChipTransition.Edit?
        var contentHeight: CGFloat
        var wholeTextHeight: CGFloat?
    }

    private struct Pending {
        var predictedText: String
        var oldChips: [ComposerChipTransition.Chip]
        var before: Before
    }

    /// The text version an edit was prepared against, until it settles.
    private var editVersion: Int?
    private var pending: Pending?
    private var armed: Before?
    /// The text version the last restyle settled at. A restyle past it with
    /// no prepared capture follows an edit `prepare` never saw, so the
    /// layout already shows the new text.
    private var settledVersion: Int?
    private var running: Running?
    /// Where the last crossfade left its tail, with the field's height then.
    /// The next one can carry on from there while nothing has moved.
    private var interruptedTail: (aboveBottom: CGFloat, fieldHeight: CGFloat)?
    private var nextToken = 0

    private struct Running {
        var token: Int
        var selection: [NSRange]
        /// What the scroll view showed when captured.
        var visibleRect: CGRect
        var startTime: CFTimeInterval
        var duration: CFTimeInterval
        var reflow: Crossfade?
    }

    private struct Crossfade {
        /// The height the old text needs drawn, past a composer that shrank.
        var overlayHeight: CGFloat
        var tail: Tail?
        /// The fade ran its course, and only the field's edge still moves.
        var isFaded = false
    }

    /// The unchanged last lines, drawn against the field's eased edge.
    private struct Tail {
        /// The field's height when it stops easing.
        var settledHeight: CGFloat
        /// Their top now, in the text view's coordinates. The changing text
        /// shows only above it, so the two never overlap.
        var top: CGFloat
    }

    // MARK: Hooks

    func prepare(edit: ComposerChipTransition.Edit, replacement: String, in textView: MarkdownTextView) {
        finish()
        pending = nil
        armed = nil
        editVersion = nil
        guard isEnabled, !textView.hasMarkedText(), let coordinator = textView.markdownCoordinator else { return }
        editVersion = textView.textVersion
        let text = textView.string as NSString
        let old = textView.referenceChips
        guard ComposerChipTransition.mayChangeChips(text: text, edit: edit, replacement: replacement, chips: old.map(\.range)) else {
            return
        }
        let predictedText = text.replacingCharacters(in: edit.range, with: replacement)
        let caret = NSRange(location: edit.range.location + edit.replacementLength, length: 0)
        // Primes the coordinator's parse for the restyle this edit is about to run.
        let predicted = coordinator.referenceChips(in: predictedText, caret: caret)
        let spans = ComposerChipTransition.changedSpans(
            old: old.map { Self.key($0, withLimit: false) },
            new: predicted.map { Self.key($0, withLimit: false) },
            edit: edit
        )
        guard !spans.isEmpty, let before = captureBefore(spans: spans, edit: edit, in: textView) else { return }
        pending = Pending(predictedText: predictedText, oldChips: old.map { Self.key($0) }, before: before)
    }

    func chipsWillChange(from old: [ComposerReferenceChip], to new: [ComposerReferenceChip], in textView: MarkdownTextView) {
        if let editVersion, textView.textVersion == editVersion + 1 {
            // The layout is stale mid-edit, so only a capture `prepare` took serves.
            defer { pending = nil }
            guard let pending, textView.string == pending.predictedText else { return }
            let spans = ComposerChipTransition.changedSpans(old: pending.oldChips, new: new.map { Self.key($0) }, edit: pending.before.edit)
            if spans == pending.before.spans { armed = pending.before }
            return
        }
        editVersion = nil
        pending = nil
        guard isEnabled, !textView.hasMarkedText(), textView.textVersion == settledVersion else { return }
        let spans = ComposerChipTransition.changedSpans(old: old.map { Self.key($0) }, new: new.map { Self.key($0) }, edit: nil)
        guard !spans.isEmpty else { return }
        finish()
        armed = captureBefore(spans: spans, edit: nil, in: textView)
    }

    /// Chips also compare unequal when only their accent color was rebuilt,
    /// which `ThemeChrome.accentNSColor` does on every call, so only a change
    /// in what they lay out ends the transition.
    func chipsWillChangeAtOnce(from old: [ComposerReferenceChip], to new: [ComposerReferenceChip]) {
        guard old.map({ Self.key($0) }) != new.map({ Self.key($0) }) else { return }
        finish()
    }

    func chipsDidSettle(in textView: MarkdownTextView) {
        if let editVersion, textView.textVersion != editVersion {
            self.editVersion = nil
            pending = nil
        }
        settledVersion = textView.textVersion
        guard let before = armed else { return }
        armed = nil
        start(from: before, in: textView)
    }

    func selectionDidChange(_ ranges: [NSValue]) {
        guard let running, ranges.map(\.rangeValue) != running.selection else { return }
        finish()
    }

    func finish() {
        armed = nil
        guard let running else { return }
        #if DEBUG
        let elapsed = CACurrentMediaTime() - running.startTime
        Log.app.debug("chip-transition finish after \(elapsed, format: .fixed(precision: 3)) of \(running.duration, format: .fixed(precision: 3)) s")
        #endif
        self.running = nil
        interruptedTail = fieldEdge?.view.flatMap { edge in
            edge.pinnedAboveBottom.map { ($0, edge.bounds.height) }
        }
        reveal()
        if running.reflow != nil { overlay.superview?.needsLayout = true }
    }

    /// The captures cover only what the composer showed, so a scroll or a
    /// resize ends the animation. A crossfade causes a height change itself.
    func finishIfScrolledOrResized() {
        guard let running, let visible = textView?.enclosingScrollView?.documentVisibleRect, visible != running.visibleRect else { return }
        // Resizing the composer can nudge the scroll by a fraction of a point.
        if running.reflow != nil, abs(visible.minY - running.visibleRect.minY) < 1, abs(visible.width - running.visibleRect.width) < 0.5 { return }
        finish()
    }

    /// The overlay's frame while the text shows in `textFrame`, both in the
    /// overlay's superview.
    func overlayFrame(over textFrame: CGRect) -> CGRect {
        guard let reflow = running?.reflow else { return textFrame }
        let height = reflow.tail?.top ?? max(textFrame.height, reflow.overlayHeight)
        let top = overlay.superview?.isFlipped == true ? textFrame.minY : textFrame.maxY - height
        return CGRect(x: textFrame.minX, y: top, width: textFrame.width, height: height)
    }

    private func reveal() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.clear()
        hiddenView?.alphaValue = 1
        hiddenView?.layer?.mask = nil
        fieldEdge?.view?.clear()
        CATransaction.commit()
    }

    /// The clip view rather than the text view, because a capture of the
    /// text view honors its own alpha.
    private var hiddenView: NSView? { textView?.enclosingScrollView?.contentView }

    var hidesText: Bool { hiddenView?.alphaValue == 0 }

    private func finish(token: Int) {
        if running?.token == token { finish() }
    }

    /// Ends a crossfade that ran its course, once the field's edge has
    /// brought the text drawn against it to where the live text is.
    private func finishAtRest(token: Int) {
        guard running?.token == token else { return }
        running?.reflow?.isFaded = true
        if let tail = running?.reflow?.tail, let edge = fieldEdge?.view,
           abs(edge.bounds.height - tail.settledHeight) > 0.25 { return }
        finish()
    }

    private func tailDidMove(to top: CGFloat, token: Int) {
        guard running?.token == token else { return }
        running?.reflow?.tail?.top = top
        clipAboveTail()
        guard running?.reflow?.isFaded == true else { return }
        // Past SwiftUI's layout, which the clean-up would re-enter.
        DispatchQueue.main.async { [weak self] in self?.finishAtRest(token: token) }
    }

    private func clipAboveTail() {
        guard let top = running?.reflow?.tail?.top, let mask = hiddenView?.layer?.mask, let clipView = hiddenView else { return }
        mask.bounds.size.height = top - mask.bounds.minY
        overlay.frame = overlayFrame(over: overlay.superview?.convert(clipView.frame, from: clipView.superview) ?? overlay.frame)
    }

    // MARK: Capture

    private static func key(_ chip: ComposerReferenceChip, withLimit: Bool = true) -> ComposerChipTransition.Chip {
        ComposerChipTransition.Chip(
            range: chip.range,
            title: chip.title,
            titleWidthLimit: withLimit ? chip.titleWidthLimit : nil,
            brand: chip.brand
        )
    }

    private func captureBefore(spans: [ComposerChipTransition.ChangedSpan], edit: ComposerChipTransition.Edit?, in textView: MarkdownTextView) -> Before? {
        // The whole view hides while the overlay shows, so the captures
        // cover all of what it shows.
        let rect = captureRect(of: textView)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let geometry = readGeometry(in: textView, rect: rect, ranges: spans.map(\.old))
        guard geometry.spans.contains(where: { $0.startLine != nil || $0.endLine != nil }),
              let capture = capture(textView, rect)
        else { return nil }
        let unwashed = spans.contains(where: \.keepsChip) ? captureUnwashed(textView, rect) : nil
        return Before(capture: capture, unwashed: unwashed, geometry: geometry, spans: spans, edit: edit, contentHeight: contentHeight(of: textView), wholeTextHeight: wholeTextHeight())
    }

    /// What the text view shows, out to whole pixels of its own. A composer
    /// between two window pixels has a visible rect off that grid, and a
    /// capture of it would blur each line's edge rows into its neighbors.
    private func captureRect(of textView: NSTextView) -> CGRect {
        let rect = textView.visibleRect
        guard let scale = textView.window?.backingScaleFactor, !rect.isEmpty else { return rect }
        let toPoints = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
        return rect.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.applying(toPoints)
    }

    private func contentHeight(of textView: NSTextView) -> CGFloat {
        guard let layoutManager = textView.textLayoutManager else { return 0 }
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        return layoutManager.usageBoundsForTextContainer.height
    }

    private func capture(_ textView: NSView, _ rect: CGRect) -> Capture? {
        guard let rep = textView.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        textView.effectiveAppearance.performAsCurrentDrawingAppearance {
            textView.cacheDisplay(in: rect, to: rep)
        }
        #if DEBUG
        captureCount += 1
        #endif
        guard let image = rep.cgImage, rect.width > 0 else { return nil }
        return Capture(image: image, rect: rect, scale: CGFloat(image.width) / rect.width)
    }

    private func captureUnwashed(_ textView: MarkdownTextView, _ rect: CGRect) -> Capture? {
        textView.drawsChipWashes = false
        defer { textView.drawsChipWashes = true }
        return capture(textView, rect)
    }

    // MARK: Geometry

    private func lineRect(_ line: NSTextLineFragment, in fragment: NSTextLayoutFragment, textView: NSTextView) -> CGRect {
        let frame = fragment.layoutFragmentFrame
        let origin = textView.textContainerOrigin
        return line.typographicBounds.offsetBy(dx: frame.minX + origin.x, dy: frame.minY + origin.y)
    }

    /// The lines `rect` shows, and where each of `ranges` starts and ends
    /// on them.
    private func readGeometry(in textView: MarkdownTextView, rect: CGRect, ranges: [NSRange]) -> ComposerChipTransition.Geometry {
        guard let layoutManager = textView.textLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let storage = textView.textStorage
        else { return .init(lines: [], spans: []) }
        let origin = textView.textContainerOrigin
        let documentStart = layoutManager.documentRange.location
        let startLocation = layoutManager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, rect.minY - origin.y)))?
            .rangeInElement.location ?? documentStart
        var lines: [ComposerChipTransition.LineGeometry] = []
        var fragments: [(line: NSTextLineFragment, x: CGFloat)] = []
        layoutManager.enumerateTextLayoutFragments(from: startLocation, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            if frame.minY + origin.y >= rect.maxY { return false }
            let paragraph = contentManager.offset(from: documentStart, to: fragment.rangeInElement.location)
            for line in fragment.textLineFragments {
                let lineRect = self.lineRect(line, in: fragment, textView: textView)
                guard lineRect.maxY > rect.minY, lineRect.minY < rect.maxY else { continue }
                let range = NSRange(location: paragraph + line.characterRange.location, length: line.characterRange.length)
                lines.append(.init(
                    range: range,
                    rect: lineRect,
                    paragraph: paragraph,
                    hasChip: textView.referenceChips.contains { NSIntersectionRange($0.range, range).length > 0 }
                ))
                fragments.append((line, frame.minX + origin.x + line.typographicBounds.minX))
            }
            return true
        }
        let length = storage.length
        func kern(at location: Int) -> CGFloat {
            guard location >= 0, location < length else { return 0 }
            return storage.attribute(.kern, at: location, effectiveRange: nil) as? CGFloat ?? 0
        }
        func lineIndex(containing location: Int) -> Int? {
            lines.indices.first { NSLocationInRange(location, lines[$0].range) }
                ?? lines.indices.first { location == NSMaxRange(lines[$0].range) && location == length }
        }
        func x(at location: Int, on index: Int) -> CGFloat {
            fragments[index].x + fragments[index].line.locationForCharacter(at: location - lines[index].paragraph).x
        }
        let spans = ranges.map { range -> ComposerChipTransition.SpanGeometry in
            let startLine = lineIndex(containing: range.location)
            let endLine = range.length > 0 ? lineIndex(containing: NSMaxRange(range) - 1) : startLine
            // The layout splits a kern evenly between the carets on its two
            // sides, so a glyph edge sits half the kern from its caret.
            let left = startLine.map { x(at: range.location, on: $0) - kern(at: range.location - 1) / 2 - ComposerChipTransition.SpanGeometry.washInset } ?? 0
            let end = endLine.map { x(at: NSMaxRange(range), on: $0) + kern(at: NSMaxRange(range) - 1) / 2 } ?? 0
            return .init(startLine: startLine, endLine: endLine, left: left, end: end)
        }
        return .init(lines: lines, spans: spans)
    }

    // MARK: Animation

    private func start(from before: Before, in textView: MarkdownTextView) {
        let startTime = CACurrentMediaTime()
        let visible = captureRect(of: textView)
        guard visible.width > 0, visible.height > 0,
              let scrollView = textView.enclosingScrollView
        else { return }
        guard abs(contentHeight(of: textView) - before.contentHeight) < 0.5,
              let lines = ComposerChipTransition.slides(
                  old: before.geometry,
                  new: readGeometry(in: textView, rect: visible, ranges: before.spans.map(\.new)),
                  spans: before.spans,
                  edit: before.edit,
                  visibleRect: visible,
                  columnEnd: ComposerDecorations.columnEnd(of: textView),
                  // Descenders draw one device pixel below the line.
                  overhang: 1 / before.capture.scale
              )
        else { return crossfade(from: before, in: textView, visible: visible, startTime: startTime) }
        cover(textView, with: before.capture)
        guard let after = captureAfter(textView, visible) else { return reveal() }
        let afterUnwashed = before.unwashed == nil ? nil : captureUnwashed(textView, visible)
        var duration = Self.duration * SwitchTransitionStyle.slowFactor
        #if DEBUG
        if let durationOverride { duration = durationOverride }
        lastSlides = lines
        let captureMs = (CACurrentMediaTime() - startTime) * 1000
        Log.app.debug("chip-transition slide captureMs=\(captureMs, format: .fixed(precision: 1))")
        #endif

        nextToken += 1
        let token = nextToken
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        onAnimationsEnd { [weak self] in self?.finish(token: token) }
        overlay.clear()
        let animator = PieceAnimator(
            duration: duration,
            beginTime: overlay.content.convertTime(startTime, from: nil),
            layer: overlay.content,
            before: before.capture,
            after: after,
            unwashed: before.unwashed.flatMap { before in afterUnwashed.map { (before, $0) } },
            washColors: washColors(of: textView),
            washCornerRadius: textView.markdownMetrics?.chipCornerRadius ?? 0
        )
        for base in ComposerChipTransition.baseRects(in: after.rect, excluding: lines.map(\.hole)) {
            animator.add(animator.piece(after, base))
        }
        for line in lines {
            for chip in line.chips { animator.slide(chip) }
            for run in line.runs { animator.slide(run) }
        }
        CATransaction.commit()
        running = Running(
            token: token,
            selection: textView.selectedRanges.map(\.rangeValue),
            visibleRect: scrollView.documentVisibleRect,
            startTime: startTime,
            duration: duration
        )
        // The completion block may never run if the window stops drawing, and
        // a text view left hidden would hide the draft.
        scheduleFallback(after: duration, token: token)
    }

    private func scheduleFallback(after duration: CFTimeInterval, token: Int) {
        _ = fallbackScheduler.schedule(after: .seconds(duration) + Self.fallbackDelay) { [weak self] in
            MainActor.assumeIsolated { self?.finish(token: token) }
        }
    }

    static let fallbackDelay: Duration = .milliseconds(250)

    private func crossfade(from before: Before, in textView: MarkdownTextView, visible: CGRect, startTime: CFTimeInterval) {
        guard let fieldEdge, fieldEdge.eases, let edge = fieldEdge.view,
              let scrollView = textView.enclosingScrollView, let clipLayer = hiddenView?.layer
        else { return }
        let shown = readGeometry(in: textView, rect: before.capture.rect, ranges: before.spans.map(\.new))
        guard abs(contentHeight(of: textView) - before.contentHeight) >= 0.5
            || !ComposerChipTransition.sameLineBreaks(before.geometry, shown, edit: before.edit)
        else { return }
        let scale = before.capture.scale
        // The new lines can reach past a composer that hasn't grown yet.
        var newRect = visible
        newRect.size.height = max(visible.height, contentHeight(of: textView) + textView.textContainerOrigin.y)
        let heights = before.wholeTextHeight.flatMap { old in wholeTextHeight().map { (old: old, new: $0) } }
        let isAtRest = heights.map { abs(edge.bounds.height - $0.old) < 0.5 } ?? false
        let geometry = readGeometry(in: textView, rect: newRect, ranges: before.spans.map(\.new))
        func plan(movesTail: Bool) -> ComposerChipTransition.Reflow? {
            ComposerChipTransition.reflow(
                old: before.geometry,
                new: geometry,
                edit: before.edit,
                visibleRect: before.capture.rect,
                overhang: 1 / scale,
                movesTail: movesTail
            )
        }
        func aboveBottom(_ tail: ComposerChipTransition.Tail, from height: CGFloat) -> CGFloat {
            height - textView.convert(tail.old, to: edge).minY
        }
        guard var reflow = plan(movesTail: heights != nil) else { return }
        // Mid-ease the live tail isn't against the edge, so only one that was
        // already drawn there can stay.
        if let heights, let tail = reflow.tail, !isAtRest {
            let continues = interruptedTail.map {
                $0.fieldHeight == edge.bounds.height && abs($0.aboveBottom - aboveBottom(tail, from: heights.old)) < 0.5
            } ?? false
            if !continues { reflow = plan(movesTail: false) ?? reflow }
        }
        var duration = ComposerHeightMotion.duration * SwitchTransitionStyle.slowFactor
        #if DEBUG
        if let durationOverride { duration = durationOverride }
        lastReflow = reflow
        Log.app.debug("chip-transition crossfade")
        #endif

        func snapped(_ rect: CGRect) -> CGRect {
            func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
            let origin = CGPoint(x: snap(rect.minX), y: snap(rect.minY))
            return CGRect(origin: origin, size: CGSize(width: snap(rect.maxX) - origin.x, height: snap(rect.maxY) - origin.y))
        }
        nextToken += 1
        let token = nextToken
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        onAnimationsEnd { [weak self] in self?.finishAtRest(token: token) }
        overlay.clear()
        overlay.content.position = textView.convert(NSPoint.zero, to: overlay)
        let animator = PieceAnimator(
            duration: duration,
            beginTime: overlay.content.convertTime(startTime, from: nil),
            layer: overlay.content,
            before: before.capture,
            after: before.capture,
            unwashed: nil,
            washColors: [],
            washCornerRadius: 0
        )
        for region in reflow.fadingOut { animator.fadeOut(snapped(region)) }

        let everything = visible.insetBy(dx: -1000, dy: -10000)
        let mask = CALayer()
        mask.anchorPoint = .zero
        mask.bounds = everything
        mask.position = everything.origin
        mask.masksToBounds = true
        let fadingIn = reflow.fadingIn.map(snapped)
        for region in fadingIn { animator.fadeIn(region, in: mask) }
        var holes = fadingIn
        var tail: Tail?
        if let heights, let moved = reflow.tail, let piece = animator.piece(before.capture, snapped(moved.old)) {
            // Both views keep their distance through the ease.
            let offset = textView.convert(NSPoint.zero, to: edge).y
            piece.frame = textView.convert(piece.frame, to: edge)
            edge.pin(piece, aboveBottom: aboveBottom(moved, from: heights.old))
            if let caret = caret(in: textView, below: moved.newTop) {
                edge.pinCaret(caret, belowTop: caret.frame.minY - moved.newTop)
            }
            tail = Tail(settledHeight: heights.new, top: piece.frame.minY - offset)
            holes.append(snapped(CGRect(x: everything.minX, y: moved.newTop, width: everything.width, height: everything.maxY - moved.newTop)))
            edge.onMove = { [weak self] top in self?.tailDidMove(to: top - offset, token: token) }
        }
        for region in ComposerChipTransition.baseRects(in: everything, excluding: holes.map {
            CGRect(x: $0.minX, y: $0.minY, width: everything.maxX - $0.minX, height: $0.height)
        }) {
            mask.addSublayer(animator.opaque(region))
        }
        clipLayer.mask = mask
        running = Running(
            token: token,
            selection: textView.selectedRanges.map(\.rangeValue),
            visibleRect: scrollView.documentVisibleRect,
            startTime: startTime,
            duration: duration,
            reflow: Crossfade(
                overlayHeight: before.capture.rect.maxY - visible.minY,
                tail: tail
            )
        )
        clipAboveTail()
        CATransaction.commit()
        overlay.superview?.needsLayout = true
        scheduleFallback(after: duration, token: token)
    }

    /// A stand-in for the text view's own caret, which the mask hides along
    /// with the live last lines. Nil unless the caret shows at or below `top`.
    /// Its frame is in the text view's coordinates.
    private func caret(in textView: NSTextView, below top: CGFloat) -> NSTextInsertionIndicator? {
        let selection = textView.selectedRange()
        guard selection.length == 0, let layoutManager = textView.textLayoutManager,
              let live = textView.subviews.lazy.compactMap({ $0 as? NSTextInsertionIndicator }).first, !live.isHidden,
              let location = layoutManager.location(layoutManager.documentRange.location, offsetBy: selection.location)
        else { return nil }
        var frame: CGRect?
        layoutManager.enumerateTextSegments(in: NSTextRange(location: location), type: .selection) { _, segment, _, _ in
            frame = segment.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
            return false
        }
        guard let frame, frame.minY >= top - 1 else { return nil }
        let caret = NSTextInsertionIndicator(frame: CGRect(origin: frame.origin, size: CGSize(width: live.frame.width, height: frame.height)))
        caret.color = live.color
        caret.displayMode = .visible
        return caret
    }

    /// Bottom to top.
    private func washColors(of textView: MarkdownTextView) -> [CGColor] {
        var colors: [CGColor] = []
        textView.effectiveAppearance.performAsCurrentDrawingAppearance {
            colors = [ComposerMarkdownMetrics.codeBackground, textView.referenceChips.first?.wash].compactMap { $0?.cgColor }
        }
        return colors
    }

    /// The text view already shows the new chips, and capturing them can
    /// commit a frame. Until the pieces go up, that frame shows the before
    /// image over the hidden text instead.
    private func cover(_ textView: MarkdownTextView, with before: Capture) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.content.position = textView.convert(NSPoint.zero, to: overlay)
        let layer = CALayer()
        layer.contents = before.image
        layer.contentsScale = before.scale
        layer.frame = before.rect
        overlay.content.addSublayer(layer)
        hiddenView?.alphaValue = 0
        CATransaction.commit()
    }

    private func captureAfter(_ textView: MarkdownTextView, _ rect: CGRect) -> Capture? {
        #if DEBUG
        coveredAtCapture.append(hidesText && !overlay.isEmpty)
        #endif
        return capture(textView, rect)
    }
}

/// A bitmap of part of the text view, and where it was taken.
private struct Capture {
    var image: CGImage
    var rect: CGRect
    var scale: CGFloat
}

/// Builds the layers of one transition, cropped from the two captures, and
/// adds their animations with the model already at its final values.
@MainActor
private struct PieceAnimator {
    let duration: CFTimeInterval
    /// In `layer`'s time.
    let beginTime: CFTimeInterval
    let layer: CALayer
    let before: Capture
    let after: Capture
    /// Both captures with no chip washes, when a chip stays through the change.
    let unwashed: (before: Capture, after: Capture)?
    let washColors: [CGColor]
    let washCornerRadius: CGFloat

    static let motion = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
    /// A fade-out that lags the fade-in, so text both sides share never
    /// dims halfway through.
    static let fadeOut = CAMediaTimingFunction(name: .easeIn)

    func piece(_ capture: Capture, _ rect: CGRect) -> CALayer? {
        let clipped = rect.intersection(capture.rect)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
        let scale = capture.scale
        let pixels = CGRect(
            x: (clipped.minX - capture.rect.minX) * scale,
            y: (clipped.minY - capture.rect.minY) * scale,
            width: clipped.width * scale,
            height: clipped.height * scale
        ).integral
        guard let image = capture.image.cropping(to: pixels) else { return nil }
        let piece = CALayer()
        piece.contents = image
        piece.contentsScale = scale
        piece.frame = CGRect(
            x: capture.rect.minX + pixels.minX / scale,
            y: capture.rect.minY + pixels.minY / scale,
            width: pixels.width / scale,
            height: pixels.height / scale
        )
        return piece
    }

    func add(_ piece: CALayer?) {
        if let piece { layer.addSublayer(piece) }
    }

    private func animate(_ layer: CALayer, _ keyPath: String, from: CGFloat, to: CGFloat, timing: CAMediaTimingFunction = motion) {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.beginTime = beginTime
        // The render server can draw a frame timed before `beginTime`, which
        // would otherwise show the final values.
        animation.fillMode = .backwards
        animation.timingFunction = timing
        layer.add(animation, forKey: keyPath)
    }

    /// Fades with the height's progress. The two fades of a crossfade add up
    /// to one throughout, so text is never brighter than at either end, and
    /// two texts never both show in full.
    private func fade(_ layer: CALayer, isAppearing: Bool) {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = ComposerHeightMotion.progress.map { isAppearing ? $0 : 1 - $0 }
        animation.duration = duration
        animation.beginTime = beginTime
        animation.fillMode = .backwards
        layer.add(animation, forKey: "opacity")
    }

    func fadeOut(_ region: CGRect) {
        guard let piece = piece(before, region) else { return }
        piece.opacity = 0
        fade(piece, isAppearing: false)
        add(piece)
    }

    func fadeIn(_ region: CGRect, in mask: CALayer) {
        let layer = opaque(region)
        fade(layer, isAppearing: true)
        mask.addSublayer(layer)
    }

    func opaque(_ region: CGRect) -> CALayer {
        let layer = CALayer()
        layer.backgroundColor = .black
        layer.frame = region
        return layer
    }

    /// Both crops sit in a clip that moves and resizes from the chip's old
    /// region to its new one, so neither draws over the text sliding beside
    /// it. A chip on both sides keeps one wash under them, since two fading
    /// washes would overlap brighter than either.
    func slide(_ chip: ComposerChipTransition.ChipSlide) {
        var (before, after) = (before, after)
        if let wash = chip.wash, let unwashed {
            slide(wash)
            (before, after) = unwashed
        }
        if let old = piece(before, chip.old) {
            let clip = self.clip(old, from: chip.old, chip: chip)
            clip.opacity = 0
            animate(clip, "opacity", from: 1, to: 0, timing: Self.fadeOut)
            add(clip)
        }
        if let new = piece(after, chip.new) {
            let clip = self.clip(new, from: chip.new, chip: chip)
            animate(clip, "opacity", from: 0, to: 1)
            add(clip)
        }
    }

    private func slide(_ wash: ComposerChipTransition.WashSlide) {
        let layer = CALayer()
        layer.masksToBounds = true
        layer.cornerRadius = washCornerRadius
        layer.anchorPoint = .zero
        layer.frame = wash.new
        for color in washColors {
            let fill = CALayer()
            fill.backgroundColor = color
            fill.frame = CGRect(x: 0, y: 0, width: max(wash.old.width, wash.new.width), height: wash.new.height)
            layer.addSublayer(fill)
        }
        animate(layer, "bounds.size.width", from: wash.old.width, to: wash.new.width)
        animate(layer, "transform.translation.x", from: wash.old.minX - wash.new.minX, to: 0)
        add(layer)
    }

    /// `piece`, cropped from `source`, in a clip that ends on the chip's new
    /// region.
    private func clip(_ piece: CALayer, from source: CGRect, chip: ComposerChipTransition.ChipSlide) -> CALayer {
        let clip = CALayer()
        clip.masksToBounds = true
        clip.anchorPoint = .zero
        clip.frame = CGRect(x: chip.new.minX, y: source.minY, width: chip.new.width, height: source.height)
        piece.frame.origin = CGPoint(x: piece.frame.minX - source.minX, y: piece.frame.minY - source.minY)
        clip.addSublayer(piece)
        animate(clip, "bounds.size.width", from: chip.old.width, to: chip.new.width)
        animate(clip, "transform.translation.x", from: chip.old.minX - chip.new.minX, to: 0)
        return clip
    }

    func slide(_ run: ComposerChipTransition.RunSlide) {
        guard let piece = piece(after, run.source) else { return }
        animate(piece, "transform.translation.x", from: -run.dx, to: 0)
        add(piece)
    }
}

/// Shows a chip transition over the composer's clip view. It never takes a
/// click, and holds nothing between transitions.
final class ComposerChipTransitionOverlay: NSView {
    /// Placed at the text view's origin, so pieces sit in its coordinates.
    let content = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        content.anchorPoint = .zero
        layer?.addSublayer(content)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var isEmpty: Bool { content.sublayers?.isEmpty ?? true }

    func clear() {
        content.sublayers = nil
    }
}
