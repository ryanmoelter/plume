import AppKit
import SwiftUI

/// Expanding or collapsing moves rows under the pointer, so the second click
/// of a habitual double-click lands on whatever slid there. That click is
/// dropped rather than opening it.
enum RowsMovedGuard {
    static func allowsActivation(rowsMovedAt: Date?, now: Date, interval: TimeInterval, clickCount: Int) -> Bool {
        guard clickCount > 1, let rowsMovedAt else { return true }
        return now.timeIntervalSince(rowsMovedAt) > interval
    }

    static func allowsActivation(rowsMovedAt: Date?) -> Bool {
        allowsActivation(rowsMovedAt: rowsMovedAt, now: Date(), interval: NSEvent.doubleClickInterval, clickCount: currentClickCount)
    }

    /// A key press or a driver's `invoke` counts as one click.
    private static var currentClickCount: Int {
        guard let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type) else { return 1 }
        return event.clickCount
    }
}

extension EnvironmentValues {
    /// When the Work section last expanded or collapsed something.
    @Entry var infoPaneRowsMovedAt: Date?
}
