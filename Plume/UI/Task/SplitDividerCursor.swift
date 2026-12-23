import AppKit

/// Holds the resize cursor while the pointer is over a split divider's grip,
/// or for a whole drag of it, wherever the pointer goes.
///
/// The panes under the grip set their own cursor on every pointer event —
/// the chat list from its tracking area, a terminal through ghostty — so a
/// cursor set once loses to them. While held, this sets it again after each
/// pointer event has been handled.
@MainActor
final class SplitDividerCursor {
    enum Reason {
        case hover
        case drag
    }

    static let shared = SplitDividerCursor()

    private var reasons: Set<Reason> = []
    private var monitor: Any?

    /// A hover exit can go missing when the app deactivates under a still
    /// pointer, and a stale hold would force the cursor over every pane.
    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { SplitDividerCursor.shared.releaseAll() }
        }
    }

    private func releaseAll() {
        guard !reasons.isEmpty else { return }
        reasons = []
        stop()
    }

    func set(_ reason: Reason, held: Bool) {
        let wasHeld = !reasons.isEmpty
        if held { reasons.insert(reason) } else { reasons.remove(reason) }
        switch (wasHeld, !reasons.isEmpty) {
        case (false, true): start()
        case (true, false): stop()
        default: break
        }
    }

    private func start() {
        NSCursor.resizeLeftRight.set()
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .cursorUpdate, .mouseEntered, .mouseExited]
        ) { event in
            DispatchQueue.main.async {
                if SplitDividerCursor.shared.monitor != nil { NSCursor.resizeLeftRight.set() }
            }
            return event
        }
    }

    /// The arrow stands in until the view under the pointer sets its own on
    /// the next move.
    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NSCursor.arrow.set()
    }
}
