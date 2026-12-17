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

    /// The wash's rect, in the proxy's space. Lines keep the row's width and
    /// reach `partialVerticalOutset` past their own top and bottom.
    func rect(in proxy: GeometryProxy) -> CGRect? {
        guard let row else { return nil }
        let rowRect = proxy[row]
        guard !lines.isEmpty else { return rowRect }
        let bounds = lines.map { proxy[$0] }.reduce(CGRect.null) { $0.union($1) }
            .insetBy(dx: 0, dy: -SidebarSelectionFill.partialVerticalOutset)
        return CGRect(x: rowRect.minX, y: bounds.minY, width: rowRect.width, height: bounds.height)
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
        if SidebarSelectionStyle.current.usesLayer {
            backgroundPreferenceValue(SidebarWashPreference.self) { source in
                GeometryReader { proxy in
                    SidebarWashLayer(
                        target: source.rect(in: proxy).map { rect in
                            SidebarWashLayer.Target(
                                id: SidebarWashID(row: source.rowID ?? AnyHashable(0), group: source.group),
                                rect: rect,
                                tint: source.tint
                            )
                        },
                        holdsSelection: holdsSelection
                    )
                }
            }
            .transformPreference(SidebarWashPreference.self) { $0 = SidebarWashSource() }
        } else {
            self
        }
    }
}

struct SidebarWashLayer: NSViewRepresentable {
    struct Target {
        let id: SidebarWashID
        let rect: CGRect
        let tint: Color?
    }

    let target: Target?
    let holdsSelection: Bool

    func makeNSView(context: Context) -> SidebarWashView { SidebarWashView() }

    func updateNSView(_ view: SidebarWashView, context: Context) {
        let environment = context.environment
        let color = target.map {
            SidebarSelectionFill.wash(for: environment.colorScheme, isActive: environment.appearsActive, tint: $0.tint)
                .resolve(in: environment).cgColor
        }
        view.show(target.map { ($0.id, $0.rect) }, color: color, holdsSelection: holdsSelection)
    }
}

final class SidebarWashView: NSView {
    private var current: CALayer?
    private var shown: SidebarWashID?
    private var isShown = false
    private var hasShownTarget = false
    private let style = SidebarSelectionStyle.current

    private static let slideKeys = ["slide.position", "slide.bounds", "slide.color"]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ target: (id: SidebarWashID, rect: CGRect)?, color: CGColor?, holdsSelection: Bool) {
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let change = SidebarWashChange.plan(
            shown: shown,
            isShown: isShown,
            isFirst: !hasShownTarget,
            target: target?.id,
            selectionPresent: holdsSelection,
            oldIsVisible: current.map { visibleRect.intersects($0.frame) } ?? false,
            style: style,
            reducesMotion: reducesMotion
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
            place(layer, at: target.rect, color: color)
            current = layer
            isShown = true
            shown = target.id
        case .appear:
            guard let target, let color else { return }
            current = fadeIn(at: target.rect, color: color, reducesMotion: reducesMotion)
            isShown = true
            shown = target.id
        case .move(let slides):
            guard let target, let color else { return }
            if slides, let current {
                slide(current, to: target.rect, color: color, reducesMotion: reducesMotion)
            } else {
                if let current { fadeOut(current, reducesMotion: reducesMotion) }
                current = fadeIn(at: target.rect, color: color, reducesMotion: reducesMotion)
            }
            shown = target.id
        }
    }

    private func makeLayer() -> CALayer {
        let layer = CALayer()
        layer.cornerRadius = SidebarMetrics.selectionCornerRadius
        layer.cornerCurve = .continuous
        self.layer?.addSublayer(layer)
        return layer
    }

    /// Sets the model values without implicit animation. A slide in flight
    /// restarts from where it is drawn, so a row resizing mid-slide doesn't
    /// make the wash jump when the slide ends.
    private func place(_ layer: CALayer, at rect: CGRect, color: CGColor) {
        if layer.animation(forKey: Self.slideKeys[0]) != nil {
            slide(layer, to: rect, color: color, reducesMotion: false)
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = rect
        layer.backgroundColor = color
        CATransaction.commit()
    }

    private func fadeIn(at rect: CGRect, color: CGColor, reducesMotion: Bool) -> CALayer {
        let layer = makeLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = rect
        layer.backgroundColor = color
        CATransaction.commit()
        let duration = SidebarWashTiming.fadeIn(style, reducesMotion: reducesMotion)
        layer.add(Self.basic("opacity", from: 0, to: 1, duration: duration, curve: SidebarWashTiming.fade), forKey: "fade")
        if style == .settle, !reducesMotion {
            let grow = Self.basic(
                "transform.scale", from: SidebarWashTiming.settleScale, to: 1,
                duration: SidebarWashTiming.settleGrow(reducesMotion: reducesMotion), curve: SidebarWashTiming.arrival
            )
            layer.add(grow, forKey: "grow")
        }
        return layer
    }

    private func fadeOut(_ layer: CALayer, reducesMotion: Bool) {
        let from = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { layer.removeFromSuperlayer() }
        layer.opacity = 0
        let duration = SidebarWashTiming.fadeOut(style, reducesMotion: reducesMotion)
        layer.add(Self.basic("opacity", from: from, to: 0, duration: duration, curve: SidebarWashTiming.fade), forKey: "fade")
        CATransaction.commit()
    }

    private func slide(_ layer: CALayer, to rect: CGRect, color: CGColor, reducesMotion: Bool) {
        let drawn = layer.presentation() ?? layer
        let duration = SidebarWashTiming.slide(reducesMotion: reducesMotion)
        let fromPosition = drawn.position
        let fromBounds = drawn.bounds
        let fromColor = drawn.backgroundColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = rect
        layer.backgroundColor = color
        CATransaction.commit()
        let curve = SidebarWashTiming.arrival
        layer.add(Self.basic("position", from: NSValue(point: fromPosition), to: NSValue(point: layer.position), duration: duration, curve: curve), forKey: Self.slideKeys[0])
        layer.add(Self.basic("bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: layer.bounds), duration: duration, curve: curve), forKey: Self.slideKeys[1])
        if let fromColor, fromColor != color {
            layer.add(Self.basic("backgroundColor", from: fromColor, to: color, duration: duration, curve: SidebarWashTiming.fade), forKey: Self.slideKeys[2])
        }
    }

    private static func basic(_ keyPath: String, from: Any, to: Any, duration: CFTimeInterval, curve: CAMediaTimingFunction) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = curve
        return animation
    }
}
