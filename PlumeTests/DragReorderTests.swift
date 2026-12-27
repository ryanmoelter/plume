import Foundation
import SwiftData
import Testing
@testable import Plume

/// A held item lands in the gap whose blank is nearest it, and the answer
/// never depends on where the blank is drawn now.
struct DragReorderTests {
    private let a = UUID(), b = UUID(), c = UUID()
    private let spacing: CGFloat = 6

    /// Items laid out from `start` in order, `spacing` apart.
    private func layout(_ lengths: [(UUID, CGFloat)], start: CGFloat = 8) -> [DragReorder.Item<UUID>] {
        var x = start
        return lengths.map { id, length in
            defer { x += length + spacing }
            return DragReorder.Item(id: id, span: x...(x + length))
        }
    }

    private func gap(center: CGFloat, holding id: UUID, length: CGFloat, in items: [DragReorder.Item<UUID>]) -> Int {
        DragReorder.gap(
            center: center, length: length, among: DragReorder.closedUp(items, without: [id], spacing: spacing),
            start: 8, spacing: spacing
        )
    }

    /// A selected child of a collapsed group shows without its siblings.
    @Test func anItemsOwnGapIsWhereItAlreadyIs() {
        let all = ["parent", "held", "hidden", "other"]
        func position(_ gap: Int) -> Int? {
            DragReorder.position(ofGap: gap, among: ["parent", "other"], held: ["held"], in: all)
        }
        #expect(position(0) == 0)
        #expect(position(1) == 1)
        #expect(position(2) == nil)
        #expect(DragReorder.position(ofGap: 1, among: ["parent"], held: ["held"], in: ["parent", "held", "hidden"]) == 1)
        #expect(DragReorder.position(ofGap: 1, among: ["parent"], held: ["elsewhere"], in: ["parent", "hidden"]) == nil)
    }

    @Test func restClosesUpOverTheHeldItems() {
        let items = layout([(a, 100), (b, 50), (c, 80)])
        #expect(DragReorder.closedUp(items, without: [b], spacing: spacing) == layout([(a, 100), (c, 80)]))
        #expect(DragReorder.closedUp(items, without: [a, b], spacing: spacing) == layout([(c, 80)]))
        #expect(DragReorder.closedUp(items, without: [], spacing: spacing) == items)
    }

    @Test func anItemHeldWhereItStartedStaysThere() {
        let items = layout([(a, 100), (b, 50), (c, 80)])
        for (index, item) in items.enumerated() {
            let center = (item.span.lowerBound + item.span.upperBound) / 2
            #expect(gap(center: center, holding: item.id, length: item.length, in: items) == index)
        }
    }

    @Test func aNeighborGivesWayOnceTheItemIsHalfwayPast() {
        let items = layout([(a, 100), (b, 100), (c, 100)])
        // a's blank is centered at 58 before b, and at 164 after it.
        #expect(gap(center: 110, holding: a, length: 100, in: items) == 0)
        #expect(gap(center: 112, holding: a, length: 100, in: items) == 1)
    }

    @Test func pastEitherEndLandsAtThatEnd() {
        let items = layout([(a, 100), (b, 50), (c, 80)])
        #expect(gap(center: -500, holding: b, length: 50, in: items) == 0)
        #expect(gap(center: 5000, holding: b, length: 50, in: items) == 2)
    }

    @Test func anItemFromElsewhereCanLandInAnEmptyList() {
        #expect(DragReorder.gap(center: 40, length: 100, among: [DragReorder.Item<UUID>](), start: 0, spacing: spacing) == 0)
    }

    @Test func anUnsteadyHandOnTheLineKeepsTheCurrentGap() {
        let items = layout([(a, 100), (b, 100), (c, 100)])
        func steady(_ center: CGFloat, keeping current: Int?) -> Int? {
            DragReorder.steady(center, keeping: current) { gap(center: $0, holding: a, length: 100, in: items) }
        }
        // The line between gaps 0 and 1 is at 111.
        #expect(steady(115, keeping: 0) == 0)
        #expect(steady(107, keeping: 1) == 1)
        #expect(steady(120, keeping: 0) == 1)
        #expect(steady(102, keeping: 1) == 0)
        #expect(steady(115, keeping: nil) == 1)
        #expect(steady(330, keeping: 0) == 2)
    }

    /// Wherever the blank is drawn, one pointer position gives one answer, so
    /// drawing the answer can't change it.
    @Test func theAnswerIgnoresWhereTheBlankIsDrawn() {
        let lengths: [(UUID, CGFloat)] = [(a, 170), (b, 40), (c, 90)]
        let orders = [[0, 1, 2], [1, 0, 2], [1, 2, 0]].map { $0.map { lengths[$0] } }
        for center in stride(from: CGFloat(-20), through: 400, by: 1) {
            let answers = orders.map { gap(center: center, holding: a, length: 170, in: layout($0)) }
            #expect(Set(answers).count == 1)
        }
    }
}

/// The strip a drag previews is the strip its drop leaves, and previewing
/// changes nothing.
@MainActor
struct TabDragPreviewTests {
    private func makeTask() throws -> (container: ModelContainer, task: WorkTask) {
        let container = try ModelContainer(
            for: WorkTask.self, TaskTab.self, TaskGroup.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let task = TaskStore.createTask(in: context, siblings: [])
        let parent = try #require(task.tabs.first)
        _ = TaskStore.addChildTab(to: task, parent: parent, in: context)
        TaskStore.addTab(to: task, kind: .terminal, in: context)
        let elsewhere = TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.openInSplit(elsewhere, side: .right, in: task)
        TaskStore.addTab(to: task, kind: .terminal, pane: 1, in: context)
        return (container, task)
    }

    @Test(arguments: 0..<5, 0..<2) func theDropLeavesWhatThePreviewShowed(tabIndex: Int, pane: Int) throws {
        for position in 0...3 {
            let (container, task) = try makeTask()
            defer { withExtendedLifetime(container) {} }
            let tab = task.panes.flatMap { $0 }[tabIndex]
            let before = task.panes.map { $0.map(\.id) }

            let preview = try #require(TaskStore.panes(of: task, moving: tab, toPane: pane, at: position))
            #expect(task.panes.map { $0.map(\.id) } == before)

            TaskStore.moveTab(tab, toPane: pane, at: position, in: task)
            #expect(task.panes.map { $0.map(\.id) } == preview.map { $0.map(\.id) }.filter { !$0.isEmpty })
        }
    }
}
