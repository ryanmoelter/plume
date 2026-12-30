import AppKit
import QuartzCore
import SwiftUI

/// The selected row's wash as a row reports it to the container that draws
/// it: the row's bounds, the lines that take the wash in its place, and what
/// colors it.
struct SidebarWashSource: Equatable {
    var lines: [Anchor<CGRect>] = []
    /// The agent group the lines belong to.
    var group: Int?
    var row: Anchor<CGRect>?
    var rowID: AnyHashable?
    var tint: Color?

    func rowRect(in proxy: GeometryProxy) -> CGRect? {
        row.map { proxy[$0] }
    }

    /// The selected part's rect, in the proxy's space: the lines at the row's
    /// width, reaching `partialVerticalOutset` past their own top and bottom.
    func partRect(in proxy: GeometryProxy) -> CGRect? {
        guard let rowRect = rowRect(in: proxy), !lines.isEmpty else { return nil }
        let bounds = lines.map { proxy[$0] }.reduce(CGRect.null) { $0.union($1) }
            .insetBy(dx: 0, dy: -SidebarSelectionFill.partialVerticalOutset)
        // Lines are in place before their row has grown around them.
        return CGRect(x: rowRect.minX, y: bounds.minY, width: rowRect.width, height: bounds.height).intersection(rowRect)
    }
}

struct SidebarWashPreference: PreferenceKey {
    static let defaultValue = SidebarWashSource()

    static func reduce(value: inout SidebarWashSource, nextValue: () -> SidebarWashSource) {
        let next = nextValue()
        value.lines += next.lines
        value.group = value.group ?? next.group
        if value.row == nil {
            value.row = next.row
            value.rowID = next.rowID
            value.tint = next.tint
        }
    }
}

extension View {
    /// Draws the selection wash of the rows inside this container on one
    /// Core Animation layer, which moves between rows on the render server.
    /// `holdsSelection` says whether the selection is one of this
    /// container's rows, so a selected row the lazy list unloaded hides its
    /// wash rather than fading it.
    @ViewBuilder
    func sidebarSelectionWashHost(holdsSelection: Bool) -> some View {
        backgroundPreferenceValue(SidebarWashPreference.self) { source in
            GeometryReader { proxy in
                SidebarWashLayer(
                    target: source.rowRect(in: proxy).map { rect in
                        let row = source.rowID ?? AnyHashable(0)
                        return SidebarWashLayer.Target(
                            row: SidebarWashID(row: row),
                            rect: rect,
                            part: source.partRect(in: proxy).map {
                                SidebarWashLayer.Part(id: SidebarWashID(row: row, group: source.group), rect: $0)
                            },
                            tint: source.tint
                        )
                    },
                    holdsSelection: holdsSelection
                )
            }
        }
        .transformPreference(SidebarWashPreference.self) { $0 = SidebarWashSource() }
    }
}

struct SidebarWashLayer: NSViewRepresentable {
    struct Target {
        let row: SidebarWashID
        let rect: CGRect
        /// The selected agent's part, which takes the full wash over a
        /// lighter one on the rest of the row.
        let part: Part?
        let tint: Color?
    }

    struct Part {
        let id: SidebarWashID
        let rect: CGRect
    }

    let target: Target?
    let holdsSelection: Bool

    func makeNSView(context: Context) -> SidebarRowWashView { SidebarRowWashView() }

    func updateNSView(_ view: SidebarRowWashView, context: Context) {
        let environment = context.environment
        let color = target.map {
            SidebarSelectionFill.wash(for: environment.colorScheme, isActive: environment.appearsActive, tint: $0.tint)
                .resolve(in: environment).cgColor
        }
        view.show(target, color: color, isActive: environment.appearsActive, holdsSelection: holdsSelection)
    }
}

/// A row's wash and, above it, its selected part's, each on its own
/// `SidebarWashView`. With a part, the row dims to `SidebarPartialWash`'s
/// share and the part composes back to the full wash.
final class SidebarRowWashView: NSView {
    private let rowWash = SidebarWashView()
    private let partWash = SidebarWashView()
    private var shownRow: SidebarWashID?
    private var isDimmed = false
    private var hasShownRow = false

    init() {
        super.init(frame: .zero)
        for wash in [rowWash, partWash] {
            wash.autoresizingMask = [.width, .height]
            addSubview(wash)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        rowWash.frame = bounds
        partWash.frame = bounds
    }

    func show(_ target: SidebarWashLayer.Target?, color: CGColor?, isActive: Bool, holdsSelection: Bool) {
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let dims = target?.part != nil
        let full = Double(color?.alpha ?? 0)
        let rowAlpha = dims ? SidebarPartialWash.rowAlpha(full: full, isActive: isActive) : full
        let fade = target.flatMap {
            SidebarPartialWash.rowToneFade(
                wasDimmed: isDimmed, isDimmed: dims, sameRow: $0.row == shownRow, reducesMotion: reducesMotion
            )
        }
        rowWash.show(
            target.map { ($0.row, $0.rect) },
            color: color?.copy(alpha: rowAlpha),
            holdsSelection: holdsSelection,
            colorFade: fade
        )
        if hasShownRow { partWash.animatesFirstTarget() }
        partWash.show(
            target?.part.map { ($0.id, $0.rect) },
            color: color?.copy(alpha: SidebarPartialWash.partAlpha(full: full, row: rowAlpha)),
            // Only a row the lazy list unloaded hides its part at once.
            holdsSelection: holdsSelection && target == nil
        )
        if let target {
            hasShownRow = true
            shownRow = target.row
            isDimmed = dims
        }
    }
}

final class SidebarWashView: NSView {
    private var current: CALayer?
    private var shown: SidebarWashID?
    private var isShown = false
    private var hasShownTarget = false
    private let cornerRadius: CGFloat

    init(cornerRadius: CGFloat = SidebarMetrics.selectionCornerRadius) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Animates the next target in even when no target has shown yet.
    func animatesFirstTarget() {
        hasShownTarget = true
    }

    /// `colorFade` animates a color change on the shown target over that
    /// duration; otherwise a new color applies at once.
    func show(
        _ target: (id: SidebarWashID, rect: CGRect)?,
        color: CGColor?,
        holdsSelection: Bool,
        colorFade: CFTimeInterval? = nil
    ) {
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let change = SidebarWashChange.plan(
            shown: shown,
            isShown: isShown,
            isFirst: !hasShownTarget,
            target: target?.id,
            selectionPresent: holdsSelection,
        )
        if target != nil { hasShownTarget = true }

        switch change {
        case .none:
            return
        case .hide:
            current?.removeFromSuperlayer()
            current = nil
            isShown = false
        case .disappear:
            if let current { fadeOut(current, reducesMotion: reducesMotion) }
            current = nil
            isShown = false
            shown = nil
        case .snap:
            guard let target, let color else { return }
            let layer = current ?? makeLayer()
            place(layer, at: target.rect, color: color, fade: current == nil ? nil : colorFade)
            current = layer
            isShown = true
            shown = target.id
        case .appear:
            guard let target, let color else { return }
            current = fadeIn(at: target.rect, color: color, reducesMotion: reducesMotion)
            isShown = true
            shown = target.id
        case .move:
            guard let target, let color else { return }
            if let current { fadeOut(current, reducesMotion: reducesMotion) }
            current = fadeIn(at: target.rect, color: color, reducesMotion: reducesMotion)
            shown = target.id
        }
    }

    private func makeLayer() -> CALayer {
        let layer = CALayer()
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        self.layer?.addSublayer(layer)
        return layer
    }

    private func place(_ layer: CALayer, at rect: CGRect, color: CGColor, fade: CFTimeInterval?) {
        let changesColor = layer.backgroundColor != color
        let from = layer.presentation()?.backgroundColor ?? layer.backgroundColor
        // Animations join the same transaction as the model change, or the
        // render server draws the new value for a frame before they start.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = rect
        layer.backgroundColor = color
        if changesColor {
            if let fade, let from {
                layer.add(Self.basic("backgroundColor", from: from, to: color, duration: fade, curve: SidebarWashTiming.fade), forKey: "tone")
            } else {
                layer.removeAnimation(forKey: "tone")
            }
        }
        CATransaction.commit()
    }

    private func fadeIn(at rect: CGRect, color: CGColor, reducesMotion: Bool) -> CALayer {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let layer = makeLayer()
        layer.frame = rect
        layer.backgroundColor = color
        let duration = SidebarWashTiming.fadeIn(reducesMotion: reducesMotion)
        layer.add(Self.basic("opacity", from: 0, to: 1, duration: duration, curve: SidebarWashTiming.fade), forKey: "fade")
        if !reducesMotion {
            let grow = Self.basic(
                "transform.scale", from: SidebarWashTiming.settleScale, to: 1,
                duration: SidebarWashTiming.settleGrow(reducesMotion: reducesMotion), curve: SidebarWashTiming.arrival
            )
            layer.add(grow, forKey: "grow")
        }
        CATransaction.commit()
        return layer
    }

    private func fadeOut(_ layer: CALayer, reducesMotion: Bool) {
        let from = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { layer.removeFromSuperlayer() }
        layer.opacity = 0
        let duration = SidebarWashTiming.fadeOut(reducesMotion: reducesMotion)
        layer.add(Self.basic("opacity", from: from, to: 0, duration: duration, curve: SidebarWashTiming.fade), forKey: "fade")
        CATransaction.commit()
    }

    private static func basic(_ keyPath: String, from: Any, to: Any, duration: CFTimeInterval, curve: CAMediaTimingFunction) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = curve
        // The render server can draw a frame timed before the animation
        // begins, which would otherwise show the layer's final value.
        animation.fillMode = .backwards
        return animation
    }
}
