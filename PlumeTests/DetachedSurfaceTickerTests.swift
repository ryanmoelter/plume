import AppKit
import Foundation
import GhosttyTerminal
import Testing
@testable import Plume

/// Plume ticks ghostty itself only while terminals exist and none is in a
/// window; any attached terminal lets the wrapper's own wakeups do it.
struct DetachedSurfaceTickerTests {
    @Test func noTerminalsNeedNoTick() {
        #expect(!DetachedSurfaceTicker.needsTick(attachment: []))
    }

    @Test func terminalsAllInAnotherTaskNeedATick() {
        #expect(DetachedSurfaceTicker.needsTick(attachment: [false, false]))
    }

    @Test func oneAttachedTerminalLetsTheWrapperTick() {
        #expect(!DetachedSurfaceTicker.needsTick(attachment: [false, true, false]))
    }
}

/// A manager ticks from its first terminal, skips the tick while one is in a
/// window, and starts again for a terminal opened after the last one closed.
@MainActor
@Suite(.hangGuard)
struct SurfaceManagerTickingTests {
    /// Steps the ticker's loop by hand.
    @MainActor private final class Pauses {
        private(set) var ticks = 0
        private(set) var isStopped = false
        private var paused: CheckedContinuation<Void, Never>?

        func makeTicker() -> DetachedSurfaceTicker {
            DetachedSurfaceTicker(
                pause: { [self] in
                    await withCheckedContinuation { paused = $0 }
                    isStopped = Task.isCancelled
                },
                tick: { [self] in ticks += 1 }
            )
        }

        /// Returns once the loop is waiting out its interval.
        func untilPaused(sourceLocation: SourceLocation = #_sourceLocation) async {
            await wait(sourceLocation) { paused != nil }
        }

        /// Ends the pause and returns once the loop it was in has stopped.
        func untilStopped(sourceLocation: SourceLocation = #_sourceLocation) async {
            endPause()
            await wait(sourceLocation) { isStopped }
        }

        private func wait(_ sourceLocation: SourceLocation, until condition: () -> Bool) async {
            for _ in 0..<2000 {
                if condition() { return }
                try? await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("Timed out waiting for the ticker's loop", sourceLocation: sourceLocation)
        }

        func endPause() {
            paused?.resume()
            paused = nil
        }

        /// Runs the loop once around.
        func step(sourceLocation: SourceLocation = #_sourceLocation) async {
            await untilPaused(sourceLocation: sourceLocation)
            endPause()
            await untilPaused(sourceLocation: sourceLocation)
        }
    }

    @Test func aDetachedTerminalIsTickedAndOneInAWindowIsNot() async throws {
        let pauses = Pauses()
        let manager = SurfaceManager(detachedTicker: pauses.makeTicker())
        let id = UUID()
        let session = manager.session(for: id, options: TerminalSurfaceOptions(command: "/bin/sh -c 'sleep 600'"))
        defer {
            manager.closeSession(for: id)
            pauses.endPause()
        }

        await pauses.step()
        await pauses.step()
        #expect(pauses.ticks == 2)

        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = try #require(session.state.makePlatformView?())
        await pauses.step()
        #expect(pauses.ticks == 2)

        window.contentView = nil
        await pauses.step()
        #expect(pauses.ticks == 3)
    }

    @Test func aTerminalOpenedAfterTheLastOneClosedIsTicked() async {
        let pauses = Pauses()
        let manager = SurfaceManager(detachedTicker: pauses.makeTicker())
        let (first, second) = (UUID(), UUID())
        _ = manager.session(for: first, options: TerminalSurfaceOptions())
        await pauses.untilPaused()
        manager.closeSession(for: first)
        await pauses.untilStopped()

        _ = manager.session(for: second, options: TerminalSurfaceOptions())
        await pauses.step()
        #expect(pauses.ticks == 1)
        manager.closeSession(for: second)
        pauses.endPause()
    }
}
