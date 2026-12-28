import Foundation
import Testing

@testable import Plume

/// A tab is ready only once its task's content has mounted. A chat also
/// needs its composer stage mounted and, when it has a conversation, rows
/// placed; one still waiting on its transcript is never ready. A task or chat
/// stays mounted while any window shows it, the last unmount forgets a
/// chat's rows, and the store calls back once, after a commit, or on its
/// timeout. A target scoped to a window counts only that window's content.
@MainActor
struct ContentReadinessTests {
    let task = UUID()
    let tab = UUID()
    let window = UUID()

    @Test func nothingIsReadyBeforeItsTaskMounts() {
        var state = ContentReadinessState()
        state.setChatSurface(.noRows, tabID: tab)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .mounted))
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .chat))
        state.setContent(task, mountedBy: window)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .mounted))
        #expect(state.isReady(tabID: tab, taskID: task, kind: .chat))
    }

    @Test func chatWaitsForItsSurfaceAndRows() {
        var state = ContentReadinessState()
        state.setContent(task, mountedBy: window)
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
        state.setContent(task, mountedBy: window)
        state.noteRowsPlaced(tabID: tab)
        state.setChatSurface(.showsRows, tabID: tab)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .chat))
    }

    @Test func unmountingForgetsRowsAndUnmountedTasksAreNotReady() {
        var state = ContentReadinessState()
        state.setContent(task, mountedBy: window)
        state.chatMounted(tabID: tab)
        state.setChatSurface(.showsRows, tabID: tab)
        state.noteRowsPlaced(tabID: tab)
        state.chatUnmounted(tabID: tab)
        state.setChatSurface(.showsRows, tabID: tab)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .chat))

        state.setContent(nil, mountedBy: window)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .mounted))
    }

    @Test func aTaskOrChatStaysMountedWhileAnotherWindowShowsIt() {
        let otherWindow = UUID()
        let otherTask = UUID()
        var state = ContentReadinessState()
        state.setContent(task, mountedBy: window)
        state.setContent(task, mountedBy: otherWindow)
        state.chatMounted(tabID: tab)
        state.chatMounted(tabID: tab)
        state.setChatSurface(.showsRows, tabID: tab)
        state.noteRowsPlaced(tabID: tab)

        state.setContent(otherTask, mountedBy: otherWindow)
        state.chatUnmounted(tabID: tab)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .chat))

        state.setContent(nil, mountedBy: window)
        state.chatUnmounted(tabID: tab)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .mounted))
        let key = ContentReadinessState.ChatKey(owner: nil, tabID: tab)
        #expect(state.chatSurfaces[key] == nil && !state.rowsPlaced.contains(key))
    }

    @Test func anOwnerCountsOnlyItsOwnMountAndRows() {
        let otherWindow = UUID()
        var state = ContentReadinessState()
        state.setContent(task, mountedBy: otherWindow)
        state.chatMounted(tabID: tab, owner: otherWindow)
        state.setChatSurface(.showsRows, tabID: tab, owner: otherWindow)
        state.noteRowsPlaced(tabID: tab, owner: otherWindow)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .chat))
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .mounted, owner: window))
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .chat, owner: window))

        state.setContent(task, mountedBy: window)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .mounted, owner: window))
        state.chatMounted(tabID: tab, owner: window)
        state.setChatSurface(.showsRows, tabID: tab, owner: window)
        #expect(!state.isReady(tabID: tab, taskID: task, kind: .chat, owner: window))
        state.noteRowsPlaced(tabID: tab, owner: window)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .chat, owner: window))
    }

    @Test func unmountingInOneOwnerKeepsTheOthersRows() {
        let otherWindow = UUID()
        var state = ContentReadinessState()
        state.setContent(task, mountedBy: otherWindow)
        for owner in [window, otherWindow] {
            state.chatMounted(tabID: tab, owner: owner)
            state.setChatSurface(.showsRows, tabID: tab, owner: owner)
            state.noteRowsPlaced(tabID: tab, owner: owner)
        }
        state.chatUnmounted(tabID: tab, owner: window)
        #expect(state.isReady(tabID: tab, taskID: task, kind: .chat, owner: otherWindow))
        #expect(!state.rowsPlaced.contains(.init(owner: window, tabID: tab)))
    }

    @Test func aTargetScopedToAWindowWaitsForThatWindowsContent() {
        let store = ContentReadiness()
        let windowID = ObjectIdentifier(NSObject())
        let otherOwner = UUID()
        store.setContent(task, mountedBy: otherOwner)
        let target = ContentReadiness.Target(tabID: tab, taskID: task, kind: .mounted)
        #expect(store.isReady(target))
        let scoped = target.scoped(toWindow: windowID)
        #expect(!store.isReady(scoped))
        store.setWindow(windowID, for: window)
        #expect(!store.isReady(scoped))
        store.setContent(task, mountedBy: window)
        #expect(store.isReady(scoped))
        store.setWindow(nil, for: window)
        #expect(!store.isReady(scoped))
    }

    @Test func storeCallsBackOnceWhenReady() async {
        let store = ContentReadiness()
        let target = ContentReadiness.Target(tabID: tab, taskID: task, kind: .mounted)
        let outcome = await withCheckedContinuation { continuation in
            var calls = 0
            store.whenReady([target], timeout: 600) { outcome in
                calls += 1
                #expect(calls == 1)
                continuation.resume(returning: outcome)
            }
            store.setContent(task, mountedBy: window)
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

    @Test func cancelledSubscriptionNeverCalls() async {
        let store = ContentReadiness()
        let target = ContentReadiness.Target(tabID: tab, taskID: task, kind: .mounted)
        var called = false
        let subscription = store.whenReady([target], timeout: 0.05) { _ in called = true }
        subscription.cancel()
        store.setContent(task, mountedBy: window)
        _ = await withCheckedContinuation { continuation in
            store.whenReady([target]) { continuation.resume(returning: $0) }
        }
        // Set after the cancelled one's, so it fires after it.
        let never = ContentReadiness.Target(tabID: tab, taskID: UUID(), kind: .mounted)
        _ = await withCheckedContinuation { continuation in
            store.whenReady([never], timeout: 0.05) { continuation.resume(returning: $0) }
        }
        #expect(!called)
    }
}
