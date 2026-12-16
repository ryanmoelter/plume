import Foundation
import SwiftData
import Synchronization
import Testing
@testable import Plume

/// A tab switch animates only the panes whose shown tab changed, entering
/// from the side of the strip the picked tab sits on; a newer switch always
/// supersedes an older one. Only a selection change starts one: a tab added,
/// reordered or closed in the background leaves a running transition alone.
@MainActor
struct SwitchTransitionTests {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    @Test func pickingATabToTheRightEntersFromTrailing() {
        let switches = TabSwitchPlan.paneSwitches(before: [a], after: [c], order: [a, b, c])
        #expect(switches == [PaneSwitch(pane: 0, outgoingTabID: a, incomingTabID: c, direction: .fromTrailing)])
    }

    @Test func pickingATabToTheLeftEntersFromLeading() {
        let switches = TabSwitchPlan.paneSwitches(before: [c], after: [a], order: [a, b, c])
        #expect(switches.map(\.direction) == [.fromLeading])
    }

    @Test func onlyThePaneWhoseTabChangedSwitches() {
        let switches = TabSwitchPlan.paneSwitches(before: [a, c], after: [a, d], order: [a, b, c, d])
        #expect(switches == [PaneSwitch(pane: 1, outgoingTabID: c, incomingTabID: d, direction: .fromTrailing)])
    }

    @Test func focusingTheOtherPaneSwitchesNothing() {
        #expect(TabSwitchPlan.paneSwitches(before: [a, c], after: [a, c], order: [a, b, c, d]).isEmpty)
    }

    @Test func openingOrClosingASplitSwitchesNothing() {
        #expect(TabSwitchPlan.paneSwitches(before: [a], after: [a, c], order: [a, b, c]).isEmpty)
        #expect(TabSwitchPlan.paneSwitches(before: [a, c], after: [a], order: [a, b, c]).isEmpty)
    }

    @Test func aTabMissingFromTheOrderHasNoDirection() {
        let switches = TabSwitchPlan.paneSwitches(before: [d], after: [a], order: [a, b, c])
        #expect(switches.map(\.direction) == [TabSwitchDirection.none])
    }

    @Test func theLatestSwitchWins() {
        var ledger = SwitchTransitionLedger()
        let first = ledger.begin()
        let second = ledger.begin()
        #expect(!ledger.isCurrent(first))
        #expect(ledger.isCurrent(second))
    }

    @Test func aSelectionThatChangesAPaneAnimates() {
        let resolution = TabSwitchPlan.resolution(selectionChanged: true, before: [a], after: [b], order: [a, b])
        #expect(resolution == .animate([PaneSwitch(pane: 0, outgoingTabID: a, incomingTabID: b, direction: .fromTrailing)]))
    }

    @Test func aSelectionThatChangesNoPaneLeavesTheRunningTransition() {
        let resolution = TabSwitchPlan.resolution(selectionChanged: true, before: [a, c], after: [a, c], order: [a, b, c])
        #expect(resolution == .leaveRunning)
    }

    @Test func aPaneChangeWithoutASelectionLeavesTheRunningTransition() {
        let resolution = TabSwitchPlan.resolution(selectionChanged: false, before: [a], after: [b], order: [a, b])
        #expect(resolution == .leaveRunning)
    }

    @Test func backgroundTabChangesDoNotReadAsASelection() throws {
        let context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        let task = WorkTask(title: "switch", orderIndex: 0)
        context.insert(task)
        let first = TaskStore.addTab(to: task, kind: .terminal, in: context)
        let second = TaskStore.addTab(to: task, kind: .terminal, selecting: false, in: context)

        let changed = Mutex(false)
        withObservationTracking { TabSwitchPlan.observeSelection(of: task) } onChange: { changed.withLock { $0 = true } }
        _ = TaskStore.addTab(to: task, kind: .terminal, selecting: false, in: context)
        (first.orderIndex, second.orderIndex) = (second.orderIndex, first.orderIndex)
        #expect(!changed.withLock { $0 })

        TaskStore.selectTab(second, in: task)
        #expect(changed.withLock { $0 })
    }
}
