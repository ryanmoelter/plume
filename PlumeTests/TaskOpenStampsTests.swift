import Foundation
import Testing
@testable import Plume

/// A recorded open time is readable at once and reaches the model only on a
/// flush, once per task, with the latest time each task was opened.
@MainActor
struct TaskOpenStampsTests {
    @Test func aRecordedStampIsPendingUntilFlushed() {
        let stamps = TaskOpenStamps(writeDelay: .neverInATest)
        let id = UUID()
        let date = Date(timeIntervalSince1970: 100)
        var written: [UUID: Date] = [:]
        stamps.record([id], at: date) { written[$0] = $1 }
        #expect(stamps.pending[id] == date)
        #expect(written.isEmpty)
        stamps.flush()
        #expect(written == [id: date])
        #expect(stamps.pending.isEmpty)
    }

    @Test func flushWritesEachTasksLatestStampOnce() {
        let stamps = TaskOpenStamps(writeDelay: .neverInATest)
        let first = UUID()
        let second = UUID()
        var writes: [(UUID, Date)] = []
        stamps.record([first], at: Date(timeIntervalSince1970: 1)) { writes.append(($0, $1)) }
        stamps.record([first, second], at: Date(timeIntervalSince1970: 2)) { writes.append(($0, $1)) }
        stamps.flush()
        #expect(writes.count == 2)
        #expect(Set(writes.map(\.0)) == [first, second])
        #expect(writes.allSatisfy { $0.1 == Date(timeIntervalSince1970: 2) })
        stamps.flush()
        #expect(writes.count == 2)
    }

    @Test func aPendingStampWinsOverTheModel() {
        let stamps = TaskOpenStamps(writeDelay: .neverInATest)
        let task = WorkTask(title: "T", orderIndex: 0)
        task.lastOpenedAt = Date(timeIntervalSince1970: 1)
        #expect(stamps.lastOpened(task) == Date(timeIntervalSince1970: 1))
        stamps.record([task.id], at: Date(timeIntervalSince1970: 5)) { _, _ in }
        #expect(stamps.lastOpened(task) == Date(timeIntervalSince1970: 5))
    }
}
