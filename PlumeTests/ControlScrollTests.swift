import AppKit
import Testing

@testable import Plume

/// The `scroll` command's gesture: a trackpad scroll is a zero-delta began,
/// changed events summing exactly to the request, and a zero-delta ended,
/// with no momentum; a wheel scroll is one phaseless line event per notch.
/// The built events reach the view under the point in their window, in
/// order, at that point, without activating the app.
///
/// Needs a GUI session, like `ControlInputTests`.
@MainActor
struct ControlScrollTests {
    @Test func trackpadDeltasCarryTheirRemainderAndSumExactly() {
        let events = SyntheticScroll.trackpad(dx: -7, dy: 100, steps: 3)
        #expect(events.map(\.phase) == [.began, .changed, .changed, .changed, .ended])
        #expect(events.first == SyntheticScroll.Event(phase: .began, deltaX: 0, deltaY: 0))
        #expect(events.last == SyntheticScroll.Event(phase: .ended, deltaX: 0, deltaY: 0))
        // 100 / 3 rounds to 33, 67 and 100 cumulatively.
        #expect(events.map(\.deltaY) == [0, 33, 34, 33, 0])
        #expect(events.map(\.deltaX).reduce(0, +) == -7)
        #expect(events.allSatisfy { $0.hasPreciseDeltas })
    }

    @Test func aWheelSendsOneEventPerNotch() {
        let events = SyntheticScroll.wheel(dx: 1, dy: -3)
        #expect(events == [
            SyntheticScroll.Event(phase: .none, deltaX: 1, deltaY: -1),
            SyntheticScroll.Event(phase: .none, deltaX: 0, deltaY: -1),
            SyntheticScroll.Event(phase: .none, deltaX: 0, deltaY: -1),
        ])
        #expect(!events.contains { $0.hasPreciseDeltas })
    }

    @Test func badParamsAreRefusedBeforeAnythingIsSent() throws {
        let refused: [ScrollParams] = [
            ScrollParams(dy: 10),
            ScrollParams(x: 1, dy: 10),
            ScrollParams(target: .composer, x: 1, y: 2, dy: 10),
            ScrollParams(x: 1, y: 2),
            ScrollParams(x: 1, y: 2, dy: .infinity),
            ScrollParams(x: 1, y: 2, dy: 20_000),
            ScrollParams(x: 1, y: 2, dy: 10, steps: 0),
            ScrollParams(x: 1, y: 2, dy: 10, steps: 1000),
            ScrollParams(x: 1, y: 2, dy: 10, kind: "flick"),
            ScrollParams(x: 1, y: 2, dy: 1.5, kind: "wheel"),
            ScrollParams(x: 1, y: 2, dy: 500, kind: "wheel"),
        ]
        for params in refused {
            #expect(throws: ControlError.self, "\(params)") {
                _ = try params.aim()
                _ = try params.gesture()
            }
        }
        #expect(try ScrollParams(target: .chatList, dy: 1, kind: "wheel", steps: 0).gesture().count == 1)
    }

    @Test func aBuiltEventLandsInItsWindowAtItsPoint() throws {
        let window = makeWindow(content: NSView(), at: CGPoint(x: 437, y: 293))
        defer { window.close() }
        let point = NSPoint(x: 31.5, y: 47)

        let changed = try SyntheticScroll.nsEvent(
            SyntheticScroll.Event(phase: .changed, deltaX: -4, deltaY: 12), at: point, in: window, timestamp: 0
        )
        #expect(changed.type == .scrollWheel)
        #expect(changed.window === window)
        #expect(changed.locationInWindow == point)
        #expect(changed.phase == .changed)
        #expect(changed.momentumPhase == [])
        #expect(changed.hasPreciseScrollingDeltas)
        #expect(changed.scrollingDeltaY == 12)
        #expect(changed.scrollingDeltaX == -4)

        let notch = try SyntheticScroll.nsEvent(SyntheticScroll.Event(phase: .none, deltaX: 0, deltaY: -1), at: point, in: window, timestamp: 0)
        #expect(notch.phase == [])
        #expect(notch.momentumPhase == [])
        #expect(!notch.hasPreciseScrollingDeltas)
        #expect(notch.scrollingDeltaY == -1)
        #expect(notch.window === window)
    }

    @Test func theViewUnderThePointReceivesTheGestureInOrder() async throws {
        let recorder = ScrollRecorder(frame: CGRect(x: 120, y: 120, width: 200, height: 150))
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        content.addSubview(recorder)
        let window = makeWindow(content: content, at: CGPoint(x: 300, y: 200))
        defer { window.close() }
        let frontmost = NSWorkspace.shared.frontmostApplication

        let result = try await InProcessControlBackend().scroll(
            ScrollParams(x: 200, y: 100, dx: 0, dy: 90, windowNumber: window.windowNumber, steps: 3)
        )

        #expect(result.view == "ScrollRecorder")
        #expect(recorder.events.map(\.phase) == [.began, .changed, .changed, .changed, .ended])
        #expect(recorder.events.map(\.deltaY) == [0, 30, 30, 30, 0])
        // Top-left (200, 100) in a 300-point-tall content view.
        #expect(recorder.events.allSatisfy { $0.location == CGPoint(x: 200, y: 200) }, "\(recorder.events.map(\.location))")
        #expect(NSWorkspace.shared.frontmostApplication == frontmost)

        recorder.events.removeAll()
        _ = try await InProcessControlBackend().scroll(
            ScrollParams(x: 200, y: 100, dy: -2, windowNumber: window.windowNumber, kind: "wheel")
        )
        #expect(recorder.events.map(\.phase) == [[], []])
        #expect(recorder.events.map(\.deltaY) == [-1, -1])
        #expect(recorder.events.allSatisfy { !$0.isPrecise })
    }

    private final class ScrollRecorder: NSView {
        struct Received {
            var phase: NSEvent.Phase
            var deltaY: CGFloat
            var isPrecise: Bool
            var location: CGPoint
        }

        var events: [Received] = []

        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty else { return }
            events.append(Received(
                phase: event.phase,
                deltaY: event.scrollingDeltaY,
                isPrecise: event.hasPreciseScrollingDeltas,
                location: event.locationInWindow
            ))
        }
    }

    private func makeWindow(content: NSView, at origin: CGPoint) -> NSWindow {
        let size = content.frame.size == .zero ? CGSize(width: 200, height: 120) : content.frame.size
        content.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: CGRect(origin: origin, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.orderFrontRegardless()
        return window
    }
}
