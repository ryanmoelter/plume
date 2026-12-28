import AppKit
import SwiftUI

/// Draws a file tab's image in the space the tab gives it, fitted until the
/// user zooms.
struct FileImageCanvas: View, ThemedView {
    @Environment(\.theme) var theme

    let image: NSImage
    let isAnimated: Bool
    let zoom: FileImageZoom
    let fileName: String
    let isFocused: Bool

    var body: some View {
        FileImageScroller(
            image: image, isAnimated: isAnimated, backdrop: ImageBackdrop(palette: colors), zoom: zoom, isFocused: isFocused
        )
            .accessibilityLabel(fileName)
            .plumeID(AccessibilityID.fileImageCanvas, label: fileName, value: zoom.isFitted ? "\(zoom.percent)% fitted" : "\(zoom.percent)%")
            .overlay(alignment: .bottomTrailing) {
                ZStack {
                    if !zoom.isFitted {
                        badge.transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
                .padding(Spacing.base)
                .animation(.easeOut(duration: 0.2), value: zoom.isFitted)
            }
    }

    private var badge: some View {
        let reset: () -> Void = { zoom.scrollView?.zoomToFit(animated: true) }
        return Button(action: reset) {
            Text("\(zoom.percent)%")
                .font(typography.caption.font)
                .monospacedDigit()
                .padding(.horizontal, Spacing.s)
                .padding(.vertical, Spacing.xxs)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(Glass.regular.tint(colors.surfaceTint).interactive(), in: .capsule)
        .help("Zoom to fit (⌘0)")
        .accessibilityLabel("Zoom to fit, now \(zoom.percent)%")
        .plumeID(AccessibilityID.fileImageZoomBadge, label: fileName, value: "\(zoom.percent)%", invoke: reset)
    }
}

private struct FileImageScroller: NSViewRepresentable {
    let image: NSImage
    let isAnimated: Bool
    let backdrop: ImageBackdrop
    let zoom: FileImageZoom
    let isFocused: Bool

    func makeNSView(context: Context) -> FileImageScrollView {
        let view = FileImageScrollView(zoom: zoom)
        view.claimsFocusOnArrival = isFocused
        view.backdrop = backdrop
        view.show(image, isAnimated: isAnimated)
        return view
    }

    func updateNSView(_ view: FileImageScrollView, context: Context) {
        view.backdrop = backdrop
        view.show(image, isAnimated: isAnimated)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FileImageScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: image.size)
    }
}

/// The image as the document of a magnifying scroll view, whose points are
/// the image's own.
final class FileImageScrollView: NSScrollView {
    let zoom: FileImageZoom
    /// Takes the keyboard on arrival when nothing else has it: an image that
    /// loads after its tab was shown missed the tab's own claim.
    var claimsFocusOnArrival = false

    var backdrop: ImageBackdrop? {
        get { picture.backdrop }
        set { picture.backdrop = newValue }
    }

    private let picture = FileImageDocumentView()
    private(set) var isFitted = true
    /// Where an animated zoom is heading, which `magnification` lags.
    private var target: (magnification: CGFloat, center: CGPoint)?
    private var animation: Timer?
    /// While the view's own size or image changes, its bounds say nothing
    /// about what the user chose.
    private var isAdjusting = false
    /// `origin` is nil from the start of an animated zoom, which moves the
    /// image under the press, until a drag goes on after it.
    private var press: (mouse: CGPoint, origin: CGPoint?, isDrag: Bool)?

    init(zoom: FileImageZoom) {
        self.zoom = zoom
        super.init(frame: .zero)
        contentView = CenteringClipView()
        documentView = picture
        wantsLayer = true
        drawsBackground = false
        contentView.drawsBackground = false
        automaticallyAdjustsContentInsets = false
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        focusRingType = .none
        allowsMagnification = true
        maxMagnification = FileImageZoomMath.maximum
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: contentView
        )
        zoom.scrollView = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var fit: CGFloat { FileImageZoomMath.fit(picture.frame.size, in: contentView.frame.size) }

    private var hasLayout: Bool { contentView.frame.width > 0 && contentView.frame.height > 0 && picture.frame.width > 0 }

    /// Keeps the zoom when `image` has the size of the one it replaces, and
    /// fades from that one.
    func show(_ image: NSImage, isAnimated: Bool) {
        guard picture.image !== image else { return }
        if picture.image != nil, window != nil { ImageCrossfade.begin(on: layer) }
        adjust {
            picture.show(image, isAnimated: isAnimated)
            if picture.frame.size != image.size { picture.setFrameSize(image.size) }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        // SwiftUI sets the same size again on layouts that don't change it.
        guard newSize != frame.size else { return super.setFrameSize(newSize) }
        adjust { super.setFrameSize(newSize) }
    }

    private func adjust(_ change: () -> Void) {
        finishAnimation()
        isAdjusting = true
        change()
        restore()
        isAdjusting = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return finishAnimation() }
        zoom.scrollView = self
        guard claimsFocusOnArrival else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window, window.firstResponder === window else { return }
            takeKeyboard()
        }
    }

    /// Puts back the zoom the tab had, or fits.
    private func restore() {
        guard hasLayout else { return }
        let fit = fit
        if minMagnification != fit { minMagnification = fit }
        if let position = zoom.position, position.pixelSize == picture.pixelSize, position.naturalSize == picture.frame.size,
           !FileImageZoomMath.isFitted(position.magnification, fit: fit) {
            place(position.magnification, center: position.center)
        } else {
            place(fit, center: CGPoint(x: picture.frame.midX, y: picture.frame.midY))
        }
        record(byUser: false, afterUpdate: true)
    }

    // MARK: Zooming

    func zoomToFit(animated: Bool) {
        zoom(to: fit, animated: animated)
    }

    func step(zoomingIn: Bool) {
        zoom(to: FileImageZoomMath.stepped(target?.magnification ?? magnification, zoomingIn: zoomingIn, fit: fit), animated: true)
    }

    /// `anchor`, in the image's points, stays where it is on screen. Without
    /// one, the middle does.
    func zoom(to value: CGFloat, keeping anchor: CGPoint? = nil, animated: Bool) {
        guard hasLayout else { return }
        let value = FileImageZoomMath.clamped(value, fit: fit)
        let visible = contentView.bounds
        let start = magnification
        let anchor = anchor ?? CGPoint(x: visible.midX, y: visible.midY)
        let center = { @Sendable (zoom: CGFloat) -> CGPoint in
            FileImageZoomMath.center(keeping: anchor, visible: visible, from: start, to: zoom)
        }
        cancelAnimation()
        guard animated, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            place(value, center: center(value))
            return
        }
        target = (value, center(value))
        press?.origin = nil
        let began = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let progress = min((CACurrentMediaTime() - began) / 0.2, 1)
                let now = progress == 1 ? value : start * pow(value / start, 1 - pow(1 - progress, 3))
                if progress == 1 { self.cancelAnimation() }
                self.place(now, center: center(now))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        animation = timer
    }

    private func cancelAnimation() {
        animation?.invalidate()
        animation = nil
        target = nil
    }

    /// Jumps to where the animation was heading, so nothing keeps a zoom from
    /// halfway there.
    private func finishAnimation() {
        guard let target else { return }
        cancelAnimation()
        isAdjusting = true
        place(target.magnification, center: target.center)
        isAdjusting = false
        record(afterUpdate: true)
    }

    /// `setMagnification(_:centeredAt:)` misses its point when the clip view
    /// constrains the bounds, so this scrolls there itself.
    private func place(_ value: CGFloat, center: CGPoint) {
        let wasAdjusting = isAdjusting
        isAdjusting = true
        magnification = value
        var bounds = contentView.bounds
        bounds.origin = CGPoint(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2)
        contentView.scroll(to: contentView.constrainBoundsRect(bounds).origin)
        reflectScrolledClipView(contentView)
        fitBackdrop()
        isAdjusting = wasAdjusting
        if !isAdjusting { record() }
    }

    private func fitBackdrop() {
        picture.fitBackdrop(to: contentView.bounds, magnification: magnification)
    }

    @objc private func boundsChanged() {
        fitBackdrop()
        if !isAdjusting { record() }
    }

    /// Notes where the image is now, so a remount or a reload can go back.
    /// `afterUpdate` puts off the observable write, for a call that can come
    /// from inside a SwiftUI update.
    private func record(byUser: Bool = true, afterUpdate: Bool = false) {
        guard hasLayout else { return }
        isFitted = FileImageZoomMath.isFitted(magnification, fit: fit)
        zoom.move(to: isFitted ? nil : .init(
            magnification: magnification,
            center: CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY),
            pixelSize: picture.pixelSize,
            naturalSize: picture.frame.size
        ), byUser: byUser)
        window?.invalidateCursorRects(for: self)
        if afterUpdate {
            DispatchQueue.main.async { [weak self] in self?.publish() }
        } else {
            publish()
        }
    }

    private func publish() {
        guard zoom.scrollView === self else { return }
        zoom.update(magnification: magnification, isFitted: isFitted)
    }

    // MARK: Keyboard

    /// The image itself is first responder, since a scroll view passes that
    /// on to its document view.
    func takeKeyboard() {
        window?.makeFirstResponder(picture)
    }

    /// Only while the image has the keyboard, so another pane's terminal or
    /// chat keeps these chords. Never `super`, which zooms on them itself
    /// wherever the keyboard is.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard window?.firstResponder === picture, modifiers == .command || modifiers == [.command, .shift] else {
            return false
        }
        switch event.charactersIgnoringModifiers {
        case "+", "=": step(zoomingIn: true)
        case "-" where modifiers == .command: step(zoomingIn: false)
        case "0" where modifiers == .command: zoomToFit(animated: true)
        default: return false
        }
        return true
    }

    // MARK: Pointer

    /// How far a press moves before it pans instead of zooming.
    private static let dragThreshold: CGFloat = 3

    override func smartMagnify(with event: NSEvent) {
        toggleZoom(at: event)
    }

    private func toggleZoom(at event: NSEvent) {
        let point = picture.convert(event.locationInWindow, from: nil)
        let anchor = CGPoint(
            x: min(max(point.x, 0), picture.frame.width), y: min(max(point.y, 0), picture.frame.height)
        )
        zoom(to: FileImageZoomMath.toggled(target?.magnification ?? magnification, fit: fit), keeping: anchor, animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        takeKeyboard()
        press = (event.locationInWindow, target == nil ? contentView.bounds.origin : nil, false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = press else { return }
        let moved = CGSize(width: event.locationInWindow.x - start.mouse.x, height: event.locationInWindow.y - start.mouse.y)
        guard start.isDrag || hypot(moved.width, moved.height) >= Self.dragThreshold else { return }
        press?.isDrag = true
        guard !isFitted, target == nil else { return }
        guard let origin = start.origin else {
            press = (event.locationInWindow, contentView.bounds.origin, true)
            return
        }
        var bounds = contentView.bounds
        bounds.origin = CGPoint(
            x: origin.x - moved.width / magnification,
            // The image counts down from its top, and the window up.
            y: origin.y + moved.height / magnification
        )
        contentView.scroll(to: contentView.constrainBoundsRect(bounds).origin)
        reflectScrolledClipView(contentView)
        NSCursor.closedHand.set()
    }

    /// A double-click zooms once: its second click would undo the first.
    override func mouseUp(with event: NSEvent) {
        let isClick = press?.isDrag == false && event.clickCount == 1
        press = nil
        window?.invalidateCursorRects(for: self)
        if isClick, picture.bounds.contains(picture.convert(event.locationInWindow, from: nil)) { toggleZoom(at: event) }
    }

    override func resetCursorRects() {
        addCursorRect(convert(picture.bounds, from: picture).intersection(bounds), cursor: isFitted ? .zoomIn : .openHand)
    }
}

extension NSImage {
    /// The largest representation's own pixels. An `NSImage(cgImage:size:)`
    /// reports `pixelsWide` as its points times the display's scale.
    var decodedPixelSize: CGSize {
        let sizes = representations.map { representation in
            representation.cgImage(forProposedRect: nil, context: nil, hints: nil)
                .map { CGSize(width: $0.width, height: $0.height) }
                ?? CGSize(width: representation.pixelsWide, height: representation.pixelsHigh)
        }
        return sizes.max { $0.width * $0.height < $1.width * $1.height } ?? size
    }
}

/// Keeps an image smaller than the tab in its middle.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let frame = documentView?.frame else { return rect }
        if rect.width > frame.width { rect.origin.x = frame.midX - rect.width / 2 }
        if rect.height > frame.height { rect.origin.y = frame.midY - rect.height / 2 }
        return rect
    }
}

/// The image between its checkerboard and its edge. A still image is a
/// layer's contents, so zooming scales a texture instead of drawing again.
private final class FileImageDocumentView: NSView {
    private(set) var image: NSImage?
    private(set) var pixelSize = CGSize.zero
    var backdrop: ImageBackdrop? {
        didSet { if backdrop != oldValue { colorBackdrop() } }
    }

    private let still = NSView()
    private var animation: PausingImageView?
    private let checks = UnanimatedLayer()
    private let edge = UnanimatedLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        clipsToBounds = true
        focusRingType = .none
        still.wantsLayer = true
        still.layerContentsRedrawPolicy = .never
        still.layer?.contentsGravity = .resize
        still.layer?.minificationFilter = .trilinear
        fill(with: still)
        // Subviews' layers sit at 0, whenever AppKit adds them.
        checks.zPosition = -1
        edge.zPosition = 1
        edge.borderWidth = ImageBackdrop.edgeWidth
        for backdrop in [checks, edge] {
            backdrop.anchorPoint = .zero
            layer?.addSublayer(backdrop)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Leaves clicks to the scroll view.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        colorBackdrop()
    }

    func show(_ image: NSImage, isAnimated: Bool) {
        self.image = image
        pixelSize = image.decodedPixelSize
        if isAnimated {
            still.layer?.contents = nil
            let view = animation ?? PausingImageView(frame: bounds)
            if animation == nil {
                view.imageScaling = .scaleAxesIndependently
                fill(with: view)
                animation = view
            }
            view.image = image
        } else {
            animation?.removeFromSuperview()
            animation = nil
            still.layer?.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
    }

    private func fill(with view: NSView) {
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    private func colorBackdrop() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            checks.backgroundColor = backdrop?.checkerboard.cgColor
            edge.borderColor = backdrop?.edge.cgColor
        }
    }

    /// Undoes `magnification` for the checks and the edge, which look the same
    /// at every zoom. They reach just past `visible` rather than all the way
    /// around, since a tall image zoomed in is larger than a layer can be.
    func fitBackdrop(to visible: CGRect, magnification: CGFloat) {
        let point = 1 / magnification
        let shown = bounds.intersection(visible.insetBy(dx: -64 * point, dy: -64 * point))
        guard !shown.isEmpty else { return }
        // Starts on a whole pattern, so the checks pan with the image.
        let pattern = ImageBackdrop.checkSize * 2 * point
        let minX = (shown.minX / pattern).rounded(.down) * pattern, maxX = (shown.maxX / pattern).rounded(.up) * pattern
        let minY = (shown.minY / pattern).rounded(.down) * pattern, maxY = (shown.maxY / pattern).rounded(.up) * pattern
        for (layer, rect) in [(checks, CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)), (edge, shown)] {
            layer.position = rect.origin
            layer.bounds.size = CGSize(width: rect.width * magnification, height: rect.height * magnification)
            layer.setAffineTransform(CGAffineTransform(scaleX: point, y: point))
        }
    }
}

private nonisolated final class UnanimatedLayer: CALayer {
    override func action(forKey event: String) -> (any CAAction)? { nil }
}

extension View {
    /// Centers a video in its tab, scaled down to fit and never above
    /// `naturalSize`.
    func fittedInTab(_ naturalSize: CGSize) -> some View {
        aspectRatio(naturalSize, contentMode: .fit)
            .frame(maxWidth: naturalSize.width, maxHeight: naturalSize.height)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(FileImageZoomMath.padding)
    }
}
