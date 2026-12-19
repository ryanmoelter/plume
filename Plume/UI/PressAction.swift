import AppKit
import SwiftUI

extension View {
    /// Runs `action` on the mouse-down, the way a list selects, rather than
    /// on the mouse-up a tap waits for. It watches the event stream instead of
    /// taking a gesture: any simultaneous gesture that tracks the pointer
    /// keeps `.onDrag` from starting. A control-click is left to the context
    /// menu. Content drawn over the view inside the same hosting view and
    /// scroll view doesn't block the press, so such content must not take hits.
    func onPress(perform action: @escaping @MainActor () -> Void) -> some View {
        background(PressMonitor(action: action))
    }
}

private struct PressMonitor: NSViewRepresentable {
    let action: @MainActor () -> Void

    func makeNSView(context: Context) -> PressView {
        let view = PressView()
        view.action = action
        return view
    }

    func updateNSView(_ view: PressView, context: Context) {
        view.action = action
    }

    final class PressView: NSView {
        var action: (@MainActor () -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stopMonitoring() } else { startMonitoring() }
        }

        private func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.handle(event)
                return event
            }
        }

        private func handle(_ event: NSEvent) {
            // A view that doesn't clip to its bounds reports a `visibleRect`
            // as large as its clipping ancestor's.
            let pressable = bounds.intersection(visibleRect)
            guard let window, event.window === window, !isHiddenOrHasHiddenAncestor,
                  window.attachedSheet == nil,
                  NSApp.modalWindow == nil || NSApp.modalWindow === window,
                  !event.modifierFlags.contains(.control),
                  pressable.contains(convert(event.locationInWindow, from: nil)),
                  isFrontmost(for: event, in: window)
            else { return }
            action?()
        }

        /// False when something else in the window takes the click, such as
        /// the sidebar's pinned rows over a task row scrolled beneath them.
        /// The SwiftUI content around this view hit-tests as its host's
        /// container, or as an ancestor of it when the container is empty
        /// there, and never across a scroll view's edge.
        private func isFrontmost(for event: NSEvent, in window: NSWindow) -> Bool {
            guard let container = superview?.superview, let hit = Self.hitView(for: event, in: window) else { return false }
            let isRelated = hit.isDescendant(of: container) || container.isDescendant(of: hit)
            return isRelated && hit.enclosingScrollView === enclosingScrollView
        }

        private static weak var lastEvent: NSEvent?
        private static weak var lastHit: NSView?

        /// Hit-tests once per mouse-down, before any press's action has
        /// changed what the window shows.
        private static func hitView(for event: NSEvent, in window: NSWindow) -> NSView? {
            if event === lastEvent { return lastHit }
            let root = window.contentView?.superview ?? window.contentView
            let hit = root?.hitTest(root?.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
            lastEvent = event
            lastHit = hit
            return hit
        }
    }
}
