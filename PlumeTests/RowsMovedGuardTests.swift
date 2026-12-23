import Foundation
import Testing
@testable import Plume

/// Only a repeat click inside the double-click interval after rows moved is
/// dropped; a single click always goes through.
@MainActor
struct RowsMovedGuardTests {
    private let moved = Date(timeIntervalSinceReferenceDate: 100)

    @Test func aDoubleClicksSecondClickJustAfterRowsMoveIsDropped() {
        #expect(!RowsMovedGuard.allowsActivation(rowsMovedAt: moved, now: moved.addingTimeInterval(0.2), interval: 0.5, clickCount: 2))
    }

    @Test func aSingleClickAlwaysActivates() {
        #expect(RowsMovedGuard.allowsActivation(rowsMovedAt: moved, now: moved.addingTimeInterval(0.2), interval: 0.5, clickCount: 1))
    }

    @Test func aDoubleClickAfterTheIntervalActivates() {
        #expect(RowsMovedGuard.allowsActivation(rowsMovedAt: moved, now: moved.addingTimeInterval(0.6), interval: 0.5, clickCount: 2))
        #expect(RowsMovedGuard.allowsActivation(rowsMovedAt: nil, now: moved, interval: 0.5, clickCount: 2))
    }
}
