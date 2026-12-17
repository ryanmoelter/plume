import Foundation
import Testing
@testable import Plume

/// Monitors count apart from every other kind, and the text leaves out a
/// kind with none.
struct BackgroundWorkCountTests {
    private func entry(_ kind: BackgroundTaskTracker.Kind) -> BackgroundTaskTracker.Entry {
        BackgroundTaskTracker.Entry(id: UUID().uuidString, kind: kind, startedAt: Date(), expiresAt: nil)
    }

    @Test func monitorsCountApartFromCommandsAndWorkflows() {
        let count = BackgroundWorkCount([entry(.monitor), entry(.backgroundCommand), entry(.workflow), entry(.monitor)])

        #expect(count == BackgroundWorkCount(tasks: 2, monitors: 2))
    }

    @Test func noEntriesIsEmpty() {
        #expect(BackgroundWorkCount([]).isEmpty)
        #expect(BackgroundWorkCount([]).text == nil)
    }

    @Test func textLeavesOutAKindWithNone() {
        #expect(BackgroundWorkCount(tasks: 1, monitors: 0).text == "1 background task")
        #expect(BackgroundWorkCount(tasks: 0, monitors: 2).text == "2 monitors")
        #expect(BackgroundWorkCount(tasks: 2, monitors: 1).text == "2 background tasks, 1 monitor")
    }
}
