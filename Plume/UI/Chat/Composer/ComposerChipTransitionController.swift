import AppKit
import QuartzCore
import os

/// Animates a composer chip turning into text and back, or changing size.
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
    /// Called once a restyle's chips are styled, laid out and fitted.
    func chipsDidSettle(in textView: MarkdownTextView)
    func selectionDidChange(_ ranges: [NSValue])
    /// Ends any running animation at once, showing the live text view.
    func finish()
}

/// Draws a transition from two bitmaps of the text view, the one before the
/// change and the one after, on layers in `ComposerChipTransitionOverlay`.
/// The live text view sits underneath at its final layout, hidden until the
/// animation ends, so the text itself is never moved by hand.
@MainActor
final class ComposerChipTransitionController: ComposerChipTransitioning {
    private weak var textView: MarkdownTextView?
    private let overlay: ComposerChipTransitionOverlay

    init(textView: MarkdownTextView, overlay: ComposerChipTransitionOverlay) {
        self.textView = textView
        self.overlay = overlay
    }

    static let duration: CFTimeInterval = 0.18
    static let reducedMotionDuration: CFTimeInterval = 0.12

    #if DEBUG
    /// Replaces the duration, for tests that act mid-transition.
    var durationOverride: CFTimeInterval?
    private(set) var captureCount = 0
    private(set) var lastPlan: ComposerChipTransition.Plan?
    #endif

    var isEnabled: Bool {
        guard let textView else { return false }
        return textView.markdownMetrics != nil && textView.window != nil
    }

    var isRunning: Bool { running != nil }

    private struct Before {
        var capture: Capture
        var geometry: ComposerChipTransition.Geometry
        var spans: [ComposerChipTransition.ChangedSpan]
        var edit: ComposerChipTransition.Edit?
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
    private var running: (token: Int, selection: [NSRange])?
    private var nextToken = 0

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
        guard isEnabled, !textView.hasMarkedText() else { return }
        let spans = ComposerChipTransition.changedSpans(old: old.map { Self.key($0) }, new: new.map { Self.key($0) }, edit: nil)
        guard !spans.isEmpty else { return }
        finish()
        armed = captureBefore(spans: spans, edit: nil, in: textView)
    }

    func chipsDidSettle(in textView: MarkdownTextView) {
        if let editVersion, textView.textVersion != editVersion {
            self.editVersion = nil
            pending = nil
        }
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
        guard running != nil else { return }
        running = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.clear()
        textView?.alphaValue = 1
        CATransaction.commit()
    }

    private func finish(token: Int) {
        if running?.token == token { finish() }
    }

    /// Keeps the pieces over the text they stand for as the text view
    /// scrolls or the composer resizes.
    func updateOffset() {
        guard let textView else { return }
        overlay.placeContent(at: textView.convert(NSPoint.zero, to: overlay))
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
        let visible = textView.visibleRect
        guard visible.width > 0, visible.height > 0, let first = spans.map(\.old.location).min() else { return nil }
        let location = min(first, edit?.range.location ?? .max)
        // From the line above, which a chip that narrows can move up onto.
        var top = visible.minY
        if let line = lineRect(at: location, in: textView) {
            top = lineRect(atY: line.minY - 1, in: textView)?.minY ?? line.minY
        }
        top = max(visible.minY, floor(top))
        guard top < visible.maxY else { return nil }
        let rect = CGRect(x: visible.minX, y: top, width: visible.width, height: visible.maxY - top)
        let geometry = readGeometry(in: textView, rect: rect, ranges: spans.map(\.old))
        guard geometry.spans.contains(where: { $0.startLine != nil || $0.endLine != nil }),
              let capture = capture(textView, rect)
        else { return nil }
        return Before(capture: capture, geometry: geometry, spans: spans, edit: edit)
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

    // MARK: Geometry

    private func lineRect(at location: Int, in textView: MarkdownTextView) -> CGRect? {
        guard let layoutManager = textView.textLayoutManager,
              let contentManager = layoutManager.textContentManager
        else { return nil }
        let length = (textView.string as NSString).length
        let clamped = max(0, min(location, length - 1))
        guard length > 0,
              let textLocation = contentManager.location(layoutManager.documentRange.location, offsetBy: clamped),
              let fragment = layoutManager.textLayoutFragment(for: textLocation)
        else { return nil }
        let offset = contentManager.offset(from: fragment.rangeInElement.location, to: textLocation)
        guard let line = fragment.textLineFragments.first(where: { NSLocationInRange(offset, $0.characterRange) })
            ?? fragment.textLineFragments.last
        else { return nil }
        return lineRect(line, in: fragment, textView: textView)
    }

    private func lineRect(atY y: CGFloat, in textView: MarkdownTextView) -> CGRect? {
        let origin = textView.textContainerOrigin
        guard y >= origin.y, let layoutManager = textView.textLayoutManager,
              let fragment = layoutManager.textLayoutFragment(for: CGPoint(x: 0, y: y - origin.y))
        else { return nil }
        return fragment.textLineFragments
            .map { lineRect($0, in: fragment, textView: textView) }
            .first { $0.minY <= y && $0.maxY > y }
    }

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
                lines.append(.init(
                    range: NSRange(location: paragraph + line.characterRange.location, length: line.characterRange.length),
                    rect: lineRect,
                    paragraph: paragraph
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
            let left = startLine.map { x(at: range.location, on: $0) - kern(at: range.location - 1) / 2 - 1 } ?? 0
            let end = endLine.map { x(at: NSMaxRange(range), on: $0) + kern(at: NSMaxRange(range) - 1) / 2 } ?? 0
            return .init(startLine: startLine, endLine: endLine, left: left, end: end)
        }
        return .init(lines: lines, spans: spans)
    }

    // MARK: Animation

    private var allowsMotion: Bool {
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && AppSettings.shared.animateChatMotion
    }

    private func start(from before: Before, in textView: MarkdownTextView) {
        let clock = ContinuousClock()
        let started = clock.now
        let visible = textView.visibleRect
        let top = before.capture.rect.minY
        guard visible.maxY > top else { return }
        let rect = CGRect(x: visible.minX, y: top, width: visible.width, height: visible.maxY - top)
        let geometry = readGeometry(in: textView, rect: rect, ranges: before.spans.map(\.new))
        let motion = allowsMotion
        guard let plan = ComposerChipTransition.plan(
            old: before.geometry,
            new: geometry,
            spans: before.spans,
            edit: before.edit,
            allowsMotion: motion,
            visibleRect: visible,
            columnEnd: ComposerDecorations.columnEnd(of: textView)
        ), let after = capture(textView, rect) else { return }
        #if DEBUG
        lastPlan = plan
        let elapsed = (clock.now - started).components
        let captureMs = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        let kind = if case .slide = plan { "slide" } else { "crossfade" }
        Log.app.debug("chip-transition plan=\(kind, privacy: .public) captureMs=\(captureMs, format: .fixed(precision: 1))")
        #endif

        var duration = (motion ? Self.duration : Self.reducedMotionDuration) * SwitchTransitionStyle.slowFactor
        #if DEBUG
        if let durationOverride { duration = durationOverride }
        #endif
        nextToken += 1
        let token = nextToken
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in self?.finish(token: token) }
        overlay.clear()
        updateOffset()
        let animator = PieceAnimator(duration: duration, layer: overlay.content, before: before.capture, after: after)
        for base in ComposerChipTransition.baseRects(in: after.rect, excluding: plan.holes) {
            animator.add(animator.piece(after, base))
        }
        switch plan {
        case .slide(let lines):
            for line in lines {
                for chip in line.chips { animator.slide(chip) }
                for run in line.runs { animator.slide(run) }
            }
        case .crossfade(let region):
            animator.crossfade(region)
        }
        textView.alphaValue = 0
        CATransaction.commit()
        running = (token, textView.selectedRanges.map(\.rangeValue))
        // The completion block may never run if the window stops drawing, and
        // a text view left hidden would hide the draft.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.25) { [weak self] in
            self?.finish(token: token)
        }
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
    let layer: CALayer
    let before: Capture
    let after: Capture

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
        animation.timingFunction = timing
        layer.add(animation, forKey: keyPath)
    }

    func slide(_ chip: ComposerChipTransition.ChipSlide) {
        if let old = piece(before, chip.old) {
            let dx = chip.new.minX - chip.old.minX
            old.opacity = 0
            old.transform = CATransform3DMakeTranslation(dx, 0, 0)
            animate(old, "opacity", from: 1, to: 0, timing: Self.fadeOut)
            animate(old, "transform.translation.x", from: 0, to: dx)
            add(old)
        }
        guard let new = piece(after, chip.new) else { return }
        let clip = CALayer()
        clip.masksToBounds = true
        clip.anchorPoint = .zero
        clip.frame = new.frame
        new.frame.origin = .zero
        clip.addSublayer(new)
        animate(clip, "opacity", from: 0, to: 1)
        animate(clip, "bounds.size.width", from: chip.old.width, to: clip.bounds.width)
        animate(clip, "transform.translation.x", from: chip.old.minX - chip.new.minX, to: 0)
        add(clip)
    }

    func slide(_ run: ComposerChipTransition.RunSlide) {
        guard let piece = piece(after, run.source) else { return }
        animate(piece, "transform.translation.x", from: -run.dx, to: 0)
        add(piece)
    }

    func crossfade(_ region: CGRect) {
        if let old = piece(before, region) {
            old.opacity = 0
            animate(old, "opacity", from: 1, to: 0, timing: Self.fadeOut)
            add(old)
        }
        if let new = piece(after, region) {
            animate(new, "opacity", from: 0, to: 1)
            add(new)
        }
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

    func placeContent(at origin: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.position = origin
        CATransaction.commit()
    }
}
