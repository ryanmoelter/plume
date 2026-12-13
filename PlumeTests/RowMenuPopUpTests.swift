import AppKit
import Foundation
@testable import Plume
import Testing

/// A row menu popped up from code must leave the main actor serving while
/// AppKit tracks it, since the control server awaits on the main actor to see
/// the menu open.
@MainActor
@Suite(.serialized)
struct RowMenuPopUpTests {
    private final class Tracking: @unchecked Sendable {
        var menu: NSMenu?
        var isOpen = false
    }

    @Test func aPoppedUpMenuLeavesTheMainActorServing() async throws {
        let tracking = Tracking()
        let center = NotificationCenter.default
        let began = center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            tracking.menu = note.object as? NSMenu
            tracking.isOpen = true
        }
        let ended = center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { _ in
            tracking.isOpen = false
        }
        defer {
            center.removeObserver(began)
            center.removeObserver(ended)
        }
        // Closes the menu even if the main actor never gets back, so a
        // regression fails rather than hanging the run.
        let safety = Timer(timeInterval: 5, repeats: false) { _ in tracking.menu?.cancelTrackingWithoutAnimation() }
        RunLoop.main.add(safety, forMode: .common)
        defer { safety.invalidate() }

        RowMenu.popUp([.action("Item", "row-menu-test-item", isEnabled: true) {}])
        let deadline = ContinuousClock.now + .seconds(4)
        while !tracking.isOpen, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let servedWhileOpen = tracking.isOpen
        tracking.menu?.cancelTrackingWithoutAnimation()
        #expect(servedWhileOpen)
    }
}
