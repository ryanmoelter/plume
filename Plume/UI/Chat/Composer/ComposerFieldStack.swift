import AppKit
import SwiftUI

/// The composer's panel content: the rows above the field, the field, and the
/// controls below it. A change in height eases.
///
/// The field is anchored by its top whichever edge the panel is pinned by, so
/// the first line keeps its place while the height catches up with the text.
struct ComposerFieldStack<Rows: View, Field: View, Controls: View>: View {
    /// Nil changes the height at once.
    let animation: Animation?
    /// Replaces `animation` for a height change that rewrapped text fades with.
    let crossfadeAnimation: Animation?
    /// Replaces `animation` for a height change that lines slide with, so the
    /// lines the edit didn't move stay where they are.
    let slideAnimation: Animation?
    /// Whether the panel is pinned by its bottom edge.
    let growsUp: Bool
    @ViewBuilder let rows: Rows
    @ViewBuilder let field: Field
    @ViewBuilder let controls: Controls
    @State private var fieldEdge = ComposerFieldEdge()

    private var lineFragmentPadding: CGFloat { 5 }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) { rows }
                .animatedHeight(animation, alignment: growsUp ? .bottom : .top)
            field
                .environment(\.composerFieldEdge, fieldEdge)
                .animatedHeight(animation, alignment: .top, drawsPastEdge: true, changing: { heightAnimation })
                .overlay {
                    ComposerFieldEdgeOverlay(edge: fieldEdge, eases: animation != nil)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                #if DEBUG
                .composerResizeProbe(.field)
                #endif
                // Align the glyphs with the controls while leaving room for
                // the caret on both sides of the animation mask.
                .padding(.horizontal, -lineFragmentPadding)
                .plumeID(AccessibilityID.composerField)
            controls
        }
    }

    private var heightAnimation: Animation? {
        if fieldEdge.isCrossfading { return crossfadeAnimation }
        guard let lineMotion = fieldEdge.lineMotion, lineMotion.isRunning else { return animation }
        lineMotion.heightWillEase()
        return slideAnimation
    }
}

enum ComposerHeightMotion {
    /// For typing and every other edit.
    static let editDuration: TimeInterval = 0.2
    /// For a chip change that rewraps text, whose fade shares it. Longer,
    /// since a fade as quick as an edit looks like a cut.
    static let crossfadeDuration: TimeInterval = 0.3

    /// The spring composer lines slide on.
    static let slideDuration: TimeInterval = 0.28
    static let slideBounce = 0.2

    private static let crossfadeCurve = UnitCurve.easeInOut

    /// How far `crossfadeAnimation` has moved the height, from 0 to 1, at even
    /// steps through its duration.
    static let crossfadeProgress: [Double] = (0...40).map { crossfadeCurve.value(at: Double($0) / 40) }

    static func editAnimation(
        reducesMotion: Bool,
        animatesTypedText: Bool,
        slowFactor: Double = SwitchTransitionStyle.slowFactor
    ) -> Animation? {
        guard animatesTypedText, !reducesMotion else { return nil }
        return .snappy(duration: editDuration * slowFactor)
    }

    static func crossfadeAnimation(
        reducesMotion: Bool,
        animatesTypedText: Bool,
        slowFactor: Double = SwitchTransitionStyle.slowFactor
    ) -> Animation? {
        guard animatesTypedText, !reducesMotion else { return nil }
        return .timingCurve(crossfadeCurve, duration: crossfadeDuration * slowFactor)
    }

    static func slideAnimation(
        reducesMotion: Bool,
        animatesTypedText: Bool,
        slowFactor: Double = SwitchTransitionStyle.slowFactor
    ) -> Animation? {
        guard animatesTypedText, !reducesMotion else { return nil }
        return .spring(duration: slideDuration * slowFactor, bounce: slideBounce)
    }
}

/// Lets the field's text view draw against the field's eased bottom edge,
/// which only SwiftUI knows: the text view itself takes its new height at once.
@MainActor
final class ComposerFieldEdge {
    fileprivate(set) weak var view: ComposerFieldEdgeView?
    fileprivate(set) var eases = false
    /// Whether rewrapped text is fading, so a height change is its own.
    var isCrossfading = false
    /// What slides the field's lines.
    weak var lineMotion: ComposerLineMotionController?
}

extension EnvironmentValues {
    /// Nil in a field whose height doesn't ease.
    @Entry var composerFieldEdge: ComposerFieldEdge?
}

private struct ComposerFieldEdgeOverlay: NSViewRepresentable {
    let edge: ComposerFieldEdge
    let eases: Bool

    func makeNSView(context: Context) -> ComposerFieldEdgeView { ComposerFieldEdgeView() }

    func updateNSView(_ view: ComposerFieldEdgeView, context: Context) {
        edge.view = view
        edge.eases = eases
        view.onHeightChange = { [weak edge] in edge?.lineMotion?.heightDidMove() }
    }
}

/// Fills the field at its eased height, and keeps one layer at a fixed
/// distance above its bottom edge.
final class ComposerFieldEdgeView: NSView {
    private var pinned: (layer: CALayer, aboveBottom: CGFloat)?
    private var pinnedCaret: (view: NSView, live: NSView, belowTop: CGFloat, hiding: NSKeyValueObservation)?
    /// Called as the edge moves, with the pinned layer's new top.
    var onMove: ((_ top: CGFloat) -> Void)?
    var onHeightChange: () -> Void = {}

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// How far the pinned layer's top is above the edge, or nil without one.
    var pinnedAboveBottom: CGFloat? { pinned?.aboveBottom }

    func pin(_ layer: CALayer, aboveBottom: CGFloat) {
        clear()
        let aboveBottom = onWindowPixel(aboveBottom)
        layer.frame.origin.y = bounds.height - aboveBottom
        self.layer?.addSublayer(layer)
        pinned = (layer, aboveBottom)
    }

    /// `aboveBottom`, moved so the layer's top is on a pixel of the window. The
    /// height eases between pixels while the bottom edge stays where it is, so
    /// a top rounded in this view's own coordinates would jitter.
    private func onWindowPixel(_ aboveBottom: CGFloat) -> CGFloat {
        guard let window else { return aboveBottom }
        let y = convert(NSPoint(x: 0, y: bounds.height - aboveBottom), to: nil).y
        let scale = window.backingScaleFactor
        return aboveBottom + (y * scale).rounded() / scale - y
    }

    /// Shows a copy of `caret`, `belowTop` under the pinned layer's top, until
    /// AppKit hides `caret`, as it does when the text view loses focus.
    func pinCopy(of caret: NSTextInsertionIndicator, belowTop: CGFloat) {
        let copy = NSTextInsertionIndicator(frame: convert(caret.bounds, from: caret))
        copy.color = caret.color
        copy.displayMode = .visible
        addSubview(copy)
        let hiding = caret.observe(\.isHidden) { [weak self] caret, _ in
            MainActor.assumeIsolated {
                if caret.isHidden { self?.clearCaret() }
            }
        }
        // The live one reaches above its line, so its tip would show past a
        // mask that hides the line.
        caret.alphaValue = 0
        pinnedCaret = (copy, caret, belowTop, hiding)
        moveCaret()
    }

    private func clearCaret() {
        pinnedCaret?.view.removeFromSuperview()
        pinnedCaret?.live.alphaValue = 1
        pinnedCaret = nil
    }

    private func moveCaret() {
        guard let pinned, let pinnedCaret else { return }
        pinnedCaret.view.setFrameOrigin(NSPoint(x: pinnedCaret.view.frame.minX, y: pinned.layer.frame.minY + pinnedCaret.belowTop))
    }

    func clear() {
        clearCaret()
        pinned?.layer.removeFromSuperlayer()
        pinned = nil
        onMove = nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changesHeight = newSize.height != frame.height
        super.setFrameSize(newSize)
        if changesHeight { onHeightChange() }
        guard let pinned else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pinned.layer.frame.origin.y = newSize.height - pinned.aboveBottom
        moveCaret()
        onMove?(pinned.layer.frame.minY)
        CATransaction.commit()
    }
}
