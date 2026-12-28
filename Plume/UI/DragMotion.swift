import SwiftUI

/// How a list moves around a dragged item. Every duration stretches with
/// `PLUME_SWITCH_ANIMATION_SCALE`, and Reduce Motion drops the movement.
@MainActor
enum DragMotion {
    /// Neighbors making room, and closing up again.
    static var reflow: Animation? { moving(.spring(duration: 0.28 * slowFactor, bounce: 0.12)) }
    /// The dropped item traveling from the pointer into its place.
    static var landing: Animation? { moving(.spring(duration: 0.32 * slowFactor, bounce: 0.18)) }
    /// An item coming back into its blank space where the drag image can't
    /// carry it, as after a cancelled drag.
    static var reveal: Animation { .easeOut(duration: 0.15 * slowFactor) }

    /// The rows of a group that opened under a drag, once the rows below have
    /// made room.
    static var springOpen: AnyTransition {
        .asymmetric(
            insertion: .opacity.animation(.easeOut(duration: 0.15 * slowFactor).delay(0.12 * slowFactor)),
            removal: .opacity.animation(.easeIn(duration: 0.08 * slowFactor))
        )
    }

    private static func moving(_ animation: Animation) -> Animation? {
        SwitchTransitionStyle.reducesMotion ? nil : animation
    }

    private static var slowFactor: Double { SwitchTransitionStyle.slowFactor }
}

extension View {
    /// Leaves a blank space where this view is while it is the dragged item,
    /// and carries it from the pointer into place when it drops.
    func dragBlank(_ item: SidebarDragItem) -> some View {
        modifier(DragBlank(item: item))
    }
}

/// Its own modifier, so only the rows and chips a drag touches redraw.
private struct DragBlank: ViewModifier {
    let item: SidebarDragItem

    func body(content: Content) -> some View {
        let drag = InAppDrag.shared
        let isBlank = drag.hiding == item || drag.isLifted && drag.item == item
        let landing = drag.landing?.item == item ? drag.landing : nil
        content
            .opacity(isBlank ? 0 : 1)
            .offset(landing?.offset ?? .zero)
            .zIndex(landing == nil ? 0 : 1)
    }
}
