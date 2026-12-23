import SwiftUI

extension View {
    /// `onHover` that the debug control server can drive. SwiftUI's own
    /// hover tracking answers only the real pointer — no synthetic event
    /// reaches it — so in a debug build the region also registers with
    /// `HoverRegistry`, and the server's `hover` command calls `action`
    /// itself. Use this everywhere in place of `.onHover`.
    func plumeHover(perform action: @escaping (Bool) -> Void) -> some View {
        #if DEBUG
        modifier(PlumeHoverModifier(action: action))
        #else
        onHover(perform: action)
        #endif
    }

    /// `plumeHover` that also says where the pointer is, in `coordinateSpace`:
    /// a point on every move over the view, then nil when it leaves. The
    /// control server's `hover` at a point reports that point.
    func plumeHover(
        coordinateSpace: NamedCoordinateSpace,
        perform action: @escaping (CGPoint?) -> Void
    ) -> some View {
        #if DEBUG
        modifier(PlumeLocatedHoverModifier(coordinateSpace: coordinateSpace, action: action))
        #else
        onContinuousHover(coordinateSpace: coordinateSpace) { phase in
            switch phase {
            case .active(let point): action(point)
            case .ended: action(nil)
            }
        }
        #endif
    }
}

#if DEBUG
private struct PlumeHoverModifier: ViewModifier {
    let action: (Bool) -> Void

    @State private var registration = ViewRegistration()
    @Environment(\.plumeControlsHidden) private var isHidden

    func body(content: Content) -> some View {
        registration.hover = action
        return content
            .onHover(perform: action)
            .background {
                WindowProbe { window in
                    registration.window = window
                    sync()
                }
                .allowsHitTesting(false)
            }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                registration.frame = frame
                registration.isMounted = true
                sync()
            }
            .onAppear {
                registration.isMounted = true
                sync()
            }
            .onDisappear {
                registration.isMounted = false
                HoverRegistry.shared.remove(token: registration.token)
            }
            .onChange(of: isHidden) { sync() }
    }

    private func sync() {
        guard registration.isMounted, !isHidden else {
            HoverRegistry.shared.remove(token: registration.token)
            return
        }
        let registration = registration
        HoverRegistry.shared.register(HoverRegion(
            token: registration.token, frame: WindowGeometry.contentRect(fromGlobal: registration.frame, in: registration.window), window: registration.window,
            setHovering: { registration.hover?($0) }
        ))
    }
}

private struct PlumeLocatedHoverModifier: ViewModifier {
    let coordinateSpace: NamedCoordinateSpace
    let action: (CGPoint?) -> Void

    @State private var registration = ViewRegistration()
    /// The view's frame in `coordinateSpace`, to carry a synthetic point there.
    @State private var frameInSpace = LocatedHoverFrame()
    @Environment(\.plumeControlsHidden) private var isHidden

    func body(content: Content) -> some View {
        registration.hover = { if !$0 { action(nil) } }
        return content
            .onContinuousHover(coordinateSpace: coordinateSpace) { phase in
                switch phase {
                case .active(let point): action(point)
                case .ended: action(nil)
                }
            }
            .background {
                WindowProbe { window in
                    registration.window = window
                    sync()
                }
                .allowsHitTesting(false)
            }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                registration.frame = frame
                registration.isMounted = true
                sync()
            }
            .onGeometryChange(for: CGRect.self, of: { [coordinateSpace] in $0.frame(in: coordinateSpace) }) { frameInSpace.rect = $0 }
            .onAppear {
                registration.isMounted = true
                sync()
            }
            .onDisappear {
                registration.isMounted = false
                HoverRegistry.shared.remove(token: registration.token)
            }
            .onChange(of: isHidden) { sync() }
    }

    private func sync() {
        guard registration.isMounted, !isHidden else {
            HoverRegistry.shared.remove(token: registration.token)
            return
        }
        let (registration, frameInSpace, action) = (registration, frameInSpace, action)
        let frame = WindowGeometry.contentRect(fromGlobal: registration.frame, in: registration.window)
        HoverRegistry.shared.register(HoverRegion(
            token: registration.token, frame: frame, window: registration.window,
            setHovering: { registration.hover?($0) },
            moved: { point in
                action(CGPoint(x: point.x - frame.minX + frameInSpace.rect.minX, y: point.y - frame.minY + frameInSpace.rect.minY))
            }
        ))
    }
}

/// A reference, so a registered closure reads the latest frame.
private final class LocatedHoverFrame {
    var rect = CGRect.zero
}
#endif
