import Foundation
import Testing

@testable import Plume

/// A tab is ready only once its task's content has mounted. A chat also
/// needs its composer stage mounted and, when it has a conversation, rows
/// placed; one still waiting on its transcript is never ready. Unmounting a
/// chat forgets its rows, and the store calls back once, after a commit, or
/// on its timeout.
@MainActor
struct ContentReadinessTests {
    let task = UUID()
    let tab = UUID()

    @Test func nothingIsReadyBeforeItsTaskMounts() {
        var state = ContentReadinessState()
        state.setChatSurface(.noRows, tabID: tab)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .mounted))
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .chat))
        state.setTaskContentMounted(true, taskID: task)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .mounted))
        #expect(state.isReady(tabID: tab, taskID: task, kind: .chat))
    }

    @Test func chatWaitsForItsSurfaceAndRows() {
        var state = ContentReadinessState()
        state.setTaskContentMounted(true, taskID: task)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .chat))

        state.setChatSurface(.waitingForTranscript, tabID: tab)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .chat))

        state.setChatSurface(.showsRows, tabID: tab)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .chat))
        let first = state.noteRowsPlaced(tabID: tab)
        let second = state.noteRowsPlaced(tabID: tab)
        #expect(first && !second)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .chat))
    }

    @Test func rowsPlacedBeforeTheSurfaceStillCount() {
        var state = ContentReadinessState()
        state.setTaskContentMounted(true, taskID: task)
        state.noteRowsPlaced(tabID: tab)
        state.setChatSurface(.showsRows, tabID: tab)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .chat))
    }

    @Test func unmountingForgetsRowsAndUnmountedTasksAreNotReady() {
        var state = ContentReadinessState()
        state.setTaskContentMounted(true, taskID: task)
        state.setChatSurface(.showsRows, tabID: tab)
        state.noteRowsPlaced(tabID: tab)
        state.chatUnmounted(tabID: tab)
        state.setChatSurface(.showsRows, tabID: tab)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .chat))

        state.setTaskContentMounted(false, taskID: task)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .mounted))
    }

    @Test func storeCallsBackOnceWhenReady() async {
        let store = ContentReadiness()
        let target = ContentReadiness.Target(tabID: tab, taskID: task, kind: .mounted)
        let outcome = await withCheckedContinuation { continuation in
            var calls = 0
            store.whenReady([target], timeout: 5) { outcome in
                calls += 1
                #expect(calls == 1)
                continuation.resume(returning: outcome)
            }
            store.setTaskContentMounted(true, taskID: task)
        }
        #expect(outcome == .ready)
    }

    @Test func storeTimesOutWhenNeverReady() async {
        let store = ContentReadiness()
        let target = ContentReadiness.Target(tabID: tab, taskID: task, kind: .chat)
        let outcome = await withCheckedContinuation { continuation in
            store.whenReady([target], timeout: 0.05) { continuation.resume(returning: $0) }
        }
        #expect(outcome == .timedOut)
    }

    @Test func cancelledSubscriptionNeverCalls() async throws {
        let store = ContentReadiness()
        let target = ContentReadiness.Target(tabID: tab, taskID: task, kind: .mounted)
        var called = false
        let subscription = store.whenReady([target], timeout: 0.05) { _ in called = true }
        subscription.cancel()
        store.setTaskContentMounted(true, taskID: task)
        try await Task.sleep(for: .milliseconds(150))
        #expect(!called)
    }
}
