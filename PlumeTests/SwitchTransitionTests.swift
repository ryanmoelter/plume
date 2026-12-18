import CoreGraphics
import Foundation
import SwiftData
import Synchronization
import Testing
@testable import Plume

/// A tab switch animates only the panes whose shown tab changed, entering
/// from the side of the strip the picked tab sits on; a newer switch always
/// supersedes an older one. Only a selection change starts one: a tab added,
/// reordered or closed in the background leaves a running transition alone,
/// and so does a selection that changes no pane's shown tab.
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

    @Test func selectingAHiddenTabChangesTheShownTabs() {
        #expect(TabSwitchPlan.selectionChangesShownTabs(selecting: b, panes: [[a, b]], remembered: [], shown: [a]) == true)
        #expect(TabSwitchPlan.selectionChangesShownTabs(selecting: d, panes: [[a, b], [c, d]], remembered: [a, c], shown: [a, c]) == true)
    }

    @Test func reselectingOrFocusingTheOtherPaneChangesNoShownTab() {
        #expect(TabSwitchPlan.selectionChangesShownTabs(selecting: a, panes: [[a, b]], remembered: [], shown: [a]) == false)
        #expect(TabSwitchPlan.selectionChangesShownTabs(selecting: c, panes: [[a, b], [c, d]], remembered: [a, c], shown: [a, c]) == false)
    }

    @Test func aTabInNoPaneLeavesTheAnswerUnknown() {
        #expect(TabSwitchPlan.selectionChangesShownTabs(selecting: d, panes: [[a, b]], remembered: [], shown: [a]) == nil)
    }

    @Test func aSelectionNamesItsTabWhileItsWritesLand() throws {
        let context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        let task = WorkTask(title: "switch", orderIndex: 0)
        context.insert(task)
        let first = TaskStore.addTab(to: task, kind: .terminal, in: context)
        let second = TaskStore.addTab(to: task, kind: .terminal, selecting: false, in: context)
        TaskStore.openInSplit(second, side: .right, in: task)
        #expect(task.paneTabIDs == [first.id, second.id])

        let seen = Mutex<[UUID?]>([])
        withObservationTracking { _ = task.selectedTabID } onChange: {
            MainActor.assumeIsolated {
                let tabID = TaskStore.selectionInProgress?.tabID
                seen.withLock { $0.append(tabID) }
            }
        }
        TaskStore.focusOtherPane(in: task)
        #expect(seen.withLock { $0 } == [first.id])
        #expect(TaskStore.selectionInProgress == nil)
        let panes = task.panes.map { $0.map(\.id) }
        #expect(TabSwitchPlan.selectionChangesShownTabs(
            selecting: second.id, panes: panes, remembered: task.paneSelectedTabIDs, shown: task.paneTabIDs
        ) == false)
    }

    @Test func selectingATabInOnePaneChangesOnlyThatPane() {
        #expect(TabSwitchPlan.panesChanged(selecting: d, panes: [[a, b], [c, d]], remembered: [a, c], shown: [a, c]) == [1])
        #expect(TabSwitchPlan.panesChanged(selecting: b, panes: [[a, b]], remembered: [], shown: [a]) == [0])
        #expect(TabSwitchPlan.panesChanged(selecting: d, panes: [[a, b]], remembered: [], shown: [a]) == nil)
    }

    @Test func anOverlayCarriesASwitchOnlyWhereItsPanesHideTheChange() {
        let left = CGRect(x: 0, y: 40, width: 400, height: 600)
        let right = CGRect(x: 401, y: 40, width: 399, height: 600)
        let detail = CGRect(x: 0, y: 0, width: 800, height: 640)
        #expect(SwitchOverlayCoverage.covers([left], areas: [left]))
        #expect(!SwitchOverlayCoverage.covers([left], areas: [right]))
        #expect(!SwitchOverlayCoverage.covers([left], areas: [left, right]))
        #expect(!SwitchOverlayCoverage.covers([left], areas: [detail]))
        #expect(SwitchOverlayCoverage.covers([detail], areas: [right]))
        #expect(SwitchOverlayCoverage.covers([left], areas: [left.insetBy(dx: -0.5, dy: -0.5)]))
        #expect(!SwitchOverlayCoverage.covers([detail], areas: []))
    }
}
