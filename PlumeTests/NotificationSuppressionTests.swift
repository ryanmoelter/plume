import Foundation
import Testing
@testable import Plume

@MainActor
struct NotificationSuppressionTests {
    private let task = UUID()
    private let tab = UUID()

    private func audience(
        active: Bool = true, task: UUID?, tab: UUID?
    ) -> NotificationAudience {
        NotificationAudience(isAppActive: active, selectedTaskID: task, onScreenTabIDs: Set([tab].compactMap { $0 }))
    }

    @Test func theTabTheUserIsWatchingIsNotNotified() {
        #expect(!NotificationSuppression.shouldNotify(
            tabID: tab, taskID: task, audience: audience(task: task, tab: tab)
        ))
    }

    @Test func anotherTabInTheSameTaskIsNotified() {
        #expect(NotificationSuppression.shouldNotify(
            tabID: tab, taskID: task, audience: audience(task: task, tab: UUID())
        ))
    }

    @Test func anotherTaskIsNotified() {
        #expect(NotificationSuppression.shouldNotify(
            tabID: tab, taskID: task, audience: audience(task: UUID(), tab: tab)
        ))
    }

    /// A tab can be selected while Plume sits behind another app, and then
    /// nobody has seen it.
    @Test func aSelectedTabIsStillNotifiedWhenPlumeIsNotFrontmost() {
        #expect(NotificationSuppression.shouldNotify(
            tabID: tab, taskID: task, audience: audience(active: false, task: task, tab: tab)
        ))
    }

    @Test func bothPanesOfASplitAreWatched() {
        let other = UUID()
        let split = NotificationAudience(isAppActive: true, selectedTaskID: task, onScreenTabIDs: [tab, other])

        #expect(!NotificationSuppression.shouldNotify(tabID: tab, taskID: task, audience: split))
        #expect(!NotificationSuppression.shouldNotify(tabID: other, taskID: task, audience: split))
        #expect(NotificationSuppression.shouldNotify(tabID: UUID(), taskID: task, audience: split))
    }

    @Test func noSelectionMeansNothingIsOnScreen() {
        #expect(NotificationSuppression.shouldNotify(
            tabID: tab, taskID: task, audience: .inactive
        ))
    }
}

@MainActor
struct BellStoreTests {
    @Test func aBellRungOffScreenLeavesAMark() {
        let store = BellStore()
        let tab = UUID()

        store.recordBell(tabID: tab, isOnScreen: false)

        #expect(store.hasUnseenBell(tabID: tab))
    }

    @Test func aBellRungOnScreenIsAlreadySeen() {
        let store = BellStore()
        let tab = UUID()

        store.recordBell(tabID: tab, isOnScreen: true)

        #expect(!store.hasUnseenBell(tabID: tab))
    }

    @Test func viewingTheTabClearsTheMark() {
        let store = BellStore()
        let tab = UUID()
        store.recordBell(tabID: tab, isOnScreen: false)

        store.markSeen(tabID: tab)

        #expect(!store.hasUnseenBell(tabID: tab))
    }

    @Test func marksAreTrackedPerTab() {
        let store = BellStore()
        let (rung, quiet) = (UUID(), UUID())

        store.recordBell(tabID: rung, isOnScreen: false)

        #expect(store.hasUnseenBell(tabID: rung))
        #expect(!store.hasUnseenBell(tabID: quiet))
    }
}

@MainActor
struct StatusNotifierBodyTests {
    @Test func aSubagentAsksInItsParentAndFinishesQuietly() {
        let parent = TaskTab(kind: .agent, orderIndex: 0)
        parent.parentTabID = UUID()
        let child = PlumeSubagentStore.shared.add(to: parent, provider: .codex)
        defer { PlumeSubagentStore.shared.forget(child) }

        for status in [TaskStatus.permissionNeeded, .planApproval, .questionAsked, .needsTerminalInput, .error] {
            #expect(StatusNotifier.destination(for: child.id, status: status) == parent.id)
        }
        #expect(StatusNotifier.destination(for: child.id, status: .awaitingReply) == nil)
        #expect(StatusNotifier.destination(for: parent.id, status: .awaitingReply) == parent.id)
    }

    @Test func aSubagentFinishingLeavesNoUnreadMark() {
        let engine = StatusEngine()
        let unread = UnreadStore()
        unread.observe(engine) { .inactive }
        let taskID = UUID()
        let parent = TaskTab(kind: .agent, orderIndex: 0)
        let child = PlumeSubagentStore.shared.add(to: parent, provider: .claudeCode)
        defer { PlumeSubagentStore.shared.forget(child) }

        engine.setStatus(.working, taskID: taskID, tabID: child.id)
        engine.setStatus(.awaitingReply, taskID: taskID, tabID: child.id)
        #expect(unread.unreadTabs.isEmpty)
        engine.setStatus(.awaitingReply, taskID: taskID, tabID: parent.id)
        #expect(unread.unreadTabs == [parent.id])
    }

    @Test func onlyStatusesWorthInterruptingForHaveABody() {
        #expect(StatusNotifier.body(for: .planApproval, notifiesOnTurnEnd: false) != nil)
        #expect(StatusNotifier.body(for: .questionAsked, notifiesOnTurnEnd: false) != nil)
        #expect(StatusNotifier.body(for: .permissionNeeded, notifiesOnTurnEnd: false) != nil)
        #expect(StatusNotifier.body(for: .needsTerminalInput, notifiesOnTurnEnd: false) != nil)
        #expect(StatusNotifier.body(for: .error, notifiesOnTurnEnd: false) != nil)

        #expect(StatusNotifier.body(for: .working, notifiesOnTurnEnd: false) == nil)
        #expect(StatusNotifier.body(for: .notStarted, notifiesOnTurnEnd: false) == nil)
        #expect(StatusNotifier.body(for: .interrupted, notifiesOnTurnEnd: false) == nil)
        #expect(StatusNotifier.body(for: .interruptedByRestart, notifiesOnTurnEnd: true) == nil)
    }

    /// Every reason the agent can want the user names what it wants, so no
    /// two of them read the same.
    @Test func eachReasonReadsDifferently() {
        let bodies = [TaskStatus.planApproval, .questionAsked, .permissionNeeded, .needsTerminalInput]
            .compactMap { StatusNotifier.body(for: $0, notifiesOnTurnEnd: false) }
        #expect(Set(bodies).count == 4)
    }

    @Test func aFinishedTurnNotifiesOnlyWhenAskedTo() {
        #expect(StatusNotifier.body(for: .awaitingReply, notifiesOnTurnEnd: false) == nil)
        #expect(StatusNotifier.body(for: .awaitingReply, notifiesOnTurnEnd: true) != nil)
    }

    @Test func statesThatNeedTheUserNotifyOnlyWhenAskedTo() {
        for status in [TaskStatus.planApproval, .questionAsked, .permissionNeeded, .needsTerminalInput, .error] {
            #expect(StatusNotifier.body(for: status, notifiesOnTurnEnd: true, notifiesWhenNeeded: false) == nil, "\(status)")
        }
        #expect(StatusNotifier.body(for: .awaitingReply, notifiesOnTurnEnd: true, notifiesWhenNeeded: false) != nil)
    }

    /// The setting covers the finished turn alone — a state that wants an
    /// answer notifies either way.
    @Test func theTurnEndSettingLeavesTheOtherStatusesAlone() {
        for status in TaskStatus.allCases where status != .awaitingReply {
            #expect(
                StatusNotifier.body(for: status, notifiesOnTurnEnd: false)
                    == StatusNotifier.body(for: status, notifiesOnTurnEnd: true),
                "\(status)"
            )
        }
    }
}

@MainActor
struct StatusEngineTabCallbackTests {
    @Test func everyTabStatusChangeReportsItsTaskAndTab() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        var seen: [(UUID, UUID, TaskStatus)] = []
        engine.setTabStatusObserver("test") { task, tab, status, _ in seen.append((task, tab, status)) }

        engine.apply(HookEvent(hookEventName: "Notification"), taskID: task, tabID: tab)

        #expect(seen.count == 1)
        #expect(seen.first?.0 == task)
        #expect(seen.first?.1 == tab)
        #expect(seen.first?.2 == .needsTerminalInput)
    }

    /// `setStatus` returns early on an unchanged status, so a repeated
    /// `Notification` must not notify twice.
    @Test func anUnchangedStatusReportsNothing() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        engine.apply(HookEvent(hookEventName: "Notification"), taskID: task, tabID: tab)

        var seen = 0
        engine.setTabStatusObserver("test") { _, _, _, _ in seen += 1 }
        engine.apply(HookEvent(hookEventName: "Notification"), taskID: task, tabID: tab)

        #expect(seen == 0)
    }

    /// A hook event is the agent reporting on a turn the user started, so it
    /// keeps the right to interrupt them.
    @Test func aHookEventIsNotifiable() {
        let engine = StatusEngine()
        var notifiable: [Bool] = []
        engine.setTabStatusObserver("test") { _, _, _, flag in notifiable.append(flag) }

        engine.apply(HookEvent(hookEventName: "Notification"), taskID: UUID(), tabID: UUID())

        #expect(notifiable == [true])
    }

    /// Restoring a tab is the app rediscovering a state, not the agent
    /// reaching one.
    @Test func restoringATabIsNotNotifiable() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)

        var notifiable: [Bool] = []
        engine.setTabStatusObserver("test") { _, _, _, flag in notifiable.append(flag) }
        engine.restore(tabID: tab, taskID: task)

        #expect(notifiable == [false])
    }
}
