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
    /// Called before a restyle that doesn't animate applies new chips.
    func chipsWillChangeAtOnce(from old: [ComposerReferenceChip], to new: [ComposerReferenceChip])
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
    /// Who ended each transition, innermost frame first.
    private(set) var finishCallers: [String] = []
    /// Whether the before image hid the text at each after capture.
    private(set) var coveredAtCapture: [Bool] = []

    private static func symbolName(_ frame: String) -> String {
        let fields = frame.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count > 3 else { return frame }
        return String(fields[3])
    }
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
    /// The text version the last restyle settled at. A restyle past it with
    /// no prepared capture follows an edit `prepare` never saw, so the
    /// layout already shows the new text.
    private var settledVersion: Int?
    private var running: Running?
    private var nextToken = 0

    private struct Running {
        var token: Int
        var selection: [NSRange]
        var before: Before
        var startTime: CFTimeInterval
        var duration: CFTimeInterval
        var allowsMotion: Bool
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
        guard running != nil else { return }
        #if DEBUG
        let caller = Thread.callStackSymbols.dropFirst().prefix(3).map(Self.symbolName).joined(separator: " < ")
        finishCallers.append(caller)
        Log.app.debug("chip-transition finish caller=\(caller, privacy: .public)")
        #endif
        running = nil
        reveal()
    }

    private func reveal() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.clear()
        hiddenView?.alphaValue = 1
        shownRect = nil
        updateOffset()
        CATransaction.commit()
    }

    /// The clip view rather than the text view, because a capture of the
    /// text view honors its own alpha.
    private var hiddenView: NSView? { textView?.enclosingScrollView?.contentView }

    var hidesText: Bool { hiddenView?.alphaValue == 0 }

    private func finish(token: Int) {
        if running?.token == token { finish() }
    }

    /// Keeps the pieces over the text they stand for as the text view
    /// scrolls or the composer resizes.
    func updateOffset() {
        guard let textView else { return }
        var origin = textView.convert(NSPoint.zero, to: overlay)
        if let shownRect { origin.y += textView.visibleRect.minY - shownRect.minY }
        overlay.placeContent(at: origin)
    }

    /// The part of the text view the composer will show once its height
    /// fits the new text. Nil uses the visible rect.
    var restingRect: (() -> CGRect)?

    /// What the pieces show while a transition runs. New text that
    /// outgrows the composer scrolls it until the composer grows, and
    /// following that scroll would cut off the top line meanwhile.
    private var shownRect: CGRect?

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
        guard visible.width > 0, visible.height > 0 else { return nil }
        // The whole view hides while the overlay shows, so the captures
        // cover all of what it shows.
        let rect = visible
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
        let motion = allowsMotion
        var duration = (motion ? Self.duration : Self.reducedMotionDuration) * SwitchTransitionStyle.slowFactor
        #if DEBUG
        if let durationOverride { duration = durationOverride }
        #endif
        install(Running(
            token: 0,
            selection: textView.selectedRanges.map(\.rangeValue),
            before: before,
            startTime: CACurrentMediaTime(),
            duration: duration,
            allowsMotion: motion
        ), in: textView)
    }

    /// The text view already shows the new chips, and capturing them can
    /// commit a frame. Until the pieces go up, that frame shows the before
    /// image over the hidden text instead. A rebuild keeps its pieces.
    private func coverWithBefore(_ before: Capture, showing rect: CGRect) {
        guard overlay.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shownRect = rect
        updateOffset()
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

    private func abandon() {
        #if DEBUG
        Log.app.debug("chip-transition abandon running=\(self.running != nil, privacy: .public)")
        #endif
        running = nil
        reveal()
    }

    /// Re-takes the after image when the composer grows or shrinks
    /// mid-transition, and carries on from the same moment.
    func composerDidResize() {
        guard let running, let textView else { return }
        install(running, in: textView)
    }

    private func install(_ state: Running, in textView: MarkdownTextView) {
        let clock = ContinuousClock()
        let started = clock.now
        let visible = restingRect?() ?? textView.visibleRect
        guard visible.width > 0, visible.height > 0 else { return abandon() }
        coverWithBefore(state.before.capture, showing: visible)
        let geometry = readGeometry(in: textView, rect: visible, ranges: state.before.spans.map(\.new))
        guard let plan = ComposerChipTransition.plan(
            old: state.before.geometry,
            new: geometry,
            spans: state.before.spans,
            edit: state.before.edit,
            allowsMotion: state.allowsMotion,
            visibleRect: visible,
            columnEnd: ComposerDecorations.columnEnd(of: textView)
        ), let after = captureAfter(textView, visible) else { return abandon() }
        #if DEBUG
        lastPlan = plan
        let elapsed = (clock.now - started).components
        let captureMs = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        let kind = if case .slide = plan { "slide" } else { "crossfade" }
        Log.app.debug("chip-transition plan=\(kind, privacy: .public) captureMs=\(captureMs, format: .fixed(precision: 1))")
        #endif

        // A new token, so removing the last layers' animations, which runs
        // their completion block, finishes nothing.
        nextToken += 1
        var state = state
        state.token = nextToken
        let token = state.token
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in self?.finish(token: token) }
        overlay.clear()
        shownRect = visible
        updateOffset()
        let animator = PieceAnimator(
            duration: state.duration,
            beginTime: overlay.content.convertTime(state.startTime, from: nil),
            layer: overlay.content,
            before: state.before.capture,
            after: after
        )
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
        CATransaction.commit()
        running = state
        // The completion block may never run if the window stops drawing, and
        // a text view left hidden would hide the draft.
        let remaining = max(0, state.startTime + state.duration - CACurrentMediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining + 0.25) { [weak self] in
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
    /// In `layer`'s time, so a rebuilt transition resumes mid-way.
    let beginTime: CFTimeInterval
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
        animation.beginTime = beginTime
        animation.timingFunction = timing
        layer.add(animation, forKey: keyPath)
    }

    /// Both crops sit in a clip that moves and resizes from the chip's old
    /// region to its new one, so neither draws over the text sliding beside
    /// it.
    func slide(_ chip: ComposerChipTransition.ChipSlide) {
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

    /// The composer shrank below the old text, which then ends at its
    /// bottom edge. A fade there reads as the text leaving, where a hard
    /// edge reads as a line cut in half.
    private func fadeBottom(of piece: CALayer) {
        let mask = CAGradientLayer()
        mask.frame = piece.bounds
        let fade = min(Self.overflowFade, piece.bounds.height / 2) / max(piece.bounds.height, 1)
        mask.colors = [CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 0)]
        mask.locations = [0, NSNumber(value: 1 - fade), 1]
        piece.mask = mask
    }

    static let overflowFade: CGFloat = 12

    func slide(_ run: ComposerChipTransition.RunSlide) {
        guard let piece = piece(after, run.source) else { return }
        animate(piece, "transform.translation.x", from: -run.dx, to: 0)
        add(piece)
    }

    func crossfade(_ region: CGRect) {
        if let old = piece(before, region) {
            if before.rect.maxY > region.maxY + 0.5, region.maxY >= after.rect.maxY - 0.5 {
                fadeBottom(of: old)
            }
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
