#if DEBUG
import AppKit

/// Scroll-wheel events handed straight to a window's `sendEvent(_:)`, the
/// way the window receives a real scroll. Nothing is posted to the window
/// server, so the user's pointer and other apps never see them, and local
/// `NSEvent` monitors are skipped.
@MainActor
enum SyntheticScroll {
    static let stepDelay: Duration = .milliseconds(16)

    nonisolated enum Phase: Equatable {
        case began, changed, ended
        /// A wheel notch, which belongs to no gesture.
        case none

        var scrollPhase: Int64 {
            switch self {
            case .began: Int64(CGScrollPhase.began.rawValue)
            case .changed: Int64(CGScrollPhase.changed.rawValue)
            case .ended: Int64(CGScrollPhase.ended.rawValue)
            case .none: 0
            }
        }
    }

    /// Deltas are points for a trackpad event and notches for a wheel one.
    nonisolated struct Event: Equatable {
        var phase: Phase
        var deltaX: Int
        var deltaY: Int

        var hasPreciseDeltas: Bool { phase != .none }
    }

    /// A zero-delta began and ended around `steps` changed events that sum
    /// to exactly `dx`, `dy`. No momentum follows.
    nonisolated static func trackpad(dx: Int, dy: Int, steps: Int) -> [Event] {
        let count = max(steps, 1)
        func share(_ total: Int, upTo step: Int) -> Int {
            Int((Double(total) * Double(step) / Double(count)).rounded())
        }
        let changed = (1...count).map { step in
            Event(
                phase: .changed,
                deltaX: share(dx, upTo: step) - share(dx, upTo: step - 1),
                deltaY: share(dy, upTo: step) - share(dy, upTo: step - 1)
            )
        }
        return [Event(phase: .began, deltaX: 0, deltaY: 0)] + changed + [Event(phase: .ended, deltaX: 0, deltaY: 0)]
    }

    /// One event per notch, each moving every axis that still has notches left.
    nonisolated static func wheel(dx: Int, dy: Int) -> [Event] {
        (0..<max(abs(dx), abs(dy))).map { notch in
            Event(
                phase: .none,
                deltaX: notch < abs(dx) ? dx.signum() : 0,
                deltaY: notch < abs(dy) ? dy.signum() : 0
            )
        }
    }

    /// `point` is in the window's AppKit coordinates. Every event is built
    /// and checked before the first is sent, so a gesture never starts
    /// without its end.
    static func perform(_ events: [Event], at point: NSPoint, in window: NSWindow) async throws {
        let start = ProcessInfo.processInfo.systemUptime
        let step = Double(stepDelay.components.attoseconds) / 1e18
        let built = try events.enumerated().map { index, event in
            try nsEvent(event, at: point, in: window, timestamp: start + Double(index) * step)
        }
        SyntheticHover.move(to: point, in: window)
        for (index, event) in built.enumerated() {
            if index > 0 { try? await Task.sleep(for: stepDelay) }
            window.sendEvent(event)
        }
        await Task.yield()
    }

    /// A scroll `NSEvent` aimed at `point` in `window`. A `CGEvent` built
    /// from scratch converts to an `NSEvent` with no window, and its
    /// `locationInWindow` is then a screen point. A mouse event made for the
    /// window carries both, and they survive retyping its `CGEvent`.
    static func nsEvent(_ event: Event, at point: NSPoint, in window: NSWindow, timestamp: TimeInterval) throws -> NSEvent {
        guard let carrier = NSEvent.mouseEvent(
            with: .mouseMoved, location: point, modifierFlags: [], timestamp: timestamp,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ), let cg = carrier.cgEvent?.copy() else {
            throw ControlError.unsupported("could not build a scroll event for window \(window.windowNumber)")
        }
        cg.type = .scrollWheel
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: event.hasPreciseDeltas ? 1 : 0)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: event.phase.scrollPhase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(CGMomentumScrollPhase.none.rawValue))
        // AppKit reads a precise event's scrolling deltas from the point
        // fields and a wheel event's from the line fields.
        if event.hasPreciseDeltas {
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(event.deltaY))
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(event.deltaX))
        } else {
            cg.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(event.deltaY))
            cg.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(event.deltaX))
        }
        guard let scroll = NSEvent(cgEvent: cg), scroll.type == .scrollWheel,
              scroll.window === window,
              abs(scroll.locationInWindow.x - point.x) < 0.01, abs(scroll.locationInWindow.y - point.y) < 0.01
        else {
            throw ControlError.unsupported("a scroll event built for window \(window.windowNumber) did not land on it at \(point)")
        }
        return scroll
    }
}
#endif
