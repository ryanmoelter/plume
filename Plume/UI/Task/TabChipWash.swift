import AppKit
import SwiftUI

/// Which wash a tab chip wears.
nonisolated enum TabChipWashKind: Hashable {
    /// The focused pane's tab.
    case selected
    /// Showing in a pane that isn't focused.
    case shown

    init?(isSelected: Bool, isShown: Bool) {
        if isSelected {
            self = .selected
        } else if isShown {
            self = .shown
        } else {
            return nil
        }
    }
}

/// A tab chip's wash on a Core Animation layer, settling in and fading out
/// as the sidebar's selection does. A chip shows its first wash at once, so
/// a task switch's new strip never animates one.
struct TabChipWash: NSViewRepresentable {
    let kind: TabChipWashKind?
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> TabChipWashView { TabChipWashView(cornerRadius: cornerRadius) }

    func updateNSView(_ view: TabChipWashView, context: Context) {
        let environment = context.environment
        let color = kind.map { kind in
            SidebarSelectionFill.wash(for: environment.colorScheme, isActive: kind == .selected && environment.appearsActive)
                .resolve(in: environment).cgColor
        }
        view.show(kind, color: color)
    }
}

final class TabChipWashView: NSView {
    private let wash: SidebarWashView
    private var kind: TabChipWashKind?
    private var color: CGColor?
    private var hasLaidOut = false

    init(cornerRadius: CGFloat) {
        wash = SidebarWashView(cornerRadius: cornerRadius)
        super.init(frame: .zero)
        wash.autoresizingMask = [.width, .height]
        addSubview(wash)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ kind: TabChipWashKind?, color: CGColor?) {
        self.kind = kind
        self.color = color
        update()
    }

    override func layout() {
        super.layout()
        wash.frame = bounds
        update()
    }

    private func update() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        wash.show(kind.map { (SidebarWashID(row: $0), bounds) }, color: color, holdsSelection: false)
        if !hasLaidOut {
            hasLaidOut = true
            wash.animatesFirstTarget()
        }
    }
}
