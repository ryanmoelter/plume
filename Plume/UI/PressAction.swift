import AppKit
import SwiftUI

extension View {
    /// Runs `action` on the mouse-down, the way a list selects, rather than
    /// on the mouse-up a tap waits for. A spatial event gesture, because a
    /// simultaneous `DragGesture` claims the mouse drag and `.onDrag` never
    /// starts. A control-click is left to the context menu.
    func onPress(perform action: @escaping @MainActor () -> Void) -> some View {
        modifier(PressAction(action: action))
    }
}

private struct PressAction: ViewModifier {
    let action: @MainActor () -> Void
    @GestureState private var isPressed = false

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            SpatialEventGesture().updating($isPressed) { _, isPressed, _ in
                guard !isPressed else { return }
                isPressed = true
                guard !NSEvent.modifierFlags.contains(.control) else { return }
                action()
            }
        )
    }
}
