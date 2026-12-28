import CoreGraphics
import Foundation
import SwiftData
import Testing
@testable import Plume

/// Two open groups and a closed one over an ungrouped task. Headers are 32 pt
/// tall, tasks 40 pt.
private struct Fixture {
    let g1 = UUID(), g2 = UUID(), closed = UUID()
    let a = UUID(), b = UUID(), c = UUID(), hidden = UUID(), d = UUID()

    var order: SidebarOrder {
        SidebarOrder(sections: [
            .init(group: g1, tasks: [a, b]),
            .init(group: closed, tasks: [hidden], isOpen: false),
            .init(group: g2, tasks: [c]),
            .init(group: nil, tasks: [d]),
        ])
    }

    static func spans(of order: SidebarOrder) -> [SidebarRowID: ClosedRange<CGFloat>] {
        var y: CGFloat = 0
        return Dictionary(uniqueKeysWithValues: order.rows.map { row in
            let height: CGFloat = if case .task = row { 40 } else { 32 }
            defer { y += height }
            return (row, y...(y + height))
        })
    }

    static func finder(holding item: SidebarDragItem, in order: SidebarOrder) -> SidebarSlotFinder {
        SidebarSlotFinder(holding: item, in: order, spans: spans(of: order), headerHeight: 19, headerInset: 13)
    }
}

struct SidebarOrderTests {
    private let f = Fixture()

    @Test func aClosedGroupShowsOnlyItsHeader() {
        #expect(f.order.rows == [
            .group(f.g1), .task(f.a), .task(f.b), .group(f.closed), .group(f.g2), .task(f.c), .ungrouped, .task(f.d),
        ])
    }

    @Test func aTaskMovesWithinAndBetweenSections() {
        let within = f.order.moving(.task(f.a), to: .task(group: f.g1, index: 1))
        #expect(within.sections[0].tasks == [f.b, f.a])
        let between = f.order.moving(.task(f.a), to: .task(group: nil, index: 0))
        #expect(between.sections.map(\.tasks) == [[f.b], [f.hidden], [f.c], [f.a, f.d]])
    }

    @Test func aGroupTakesItsTasksAlongAndStaysAboveUngrouped() {
        let moved = f.order.moving(.group(f.g1), to: .group(index: 9))
        #expect(moved.sections.map(\.group) == [f.closed, f.g2, f.g1, nil])
        #expect(moved.sections[2].tasks == [f.a, f.b])
    }

    @Test func anItemThatIsGoneMovesNothing() {
        #expect(f.order.moving(.task(UUID()), to: .task(group: nil, index: 0)) == f.order)
        #expect(f.order.moving(.group(UUID()), to: .group(index: 0)) == f.order)
        #expect(f.order.moving(.task(f.a), to: .task(group: UUID(), index: 0)) == f.order)
    }
}

/// A held row lands in the slot its image is nearest, whatever slot the
/// sidebar shows it in now.
struct SidebarSlotFinderTests {
    private let f = Fixture()

    @Test func anItemHeldWhereItStartedStaysThere() {
        let spans = Fixture.spans(of: f.order)
        for (item, row, slot) in [
            (SidebarDragItem.task(f.b), SidebarRowID.task(f.b), SidebarSlot.task(group: f.g1, index: 1)),
            (.task(f.c), .task(f.c), .task(group: f.g2, index: 0)),
            (.task(f.d), .task(f.d), .task(group: nil, index: 0)),
        ] {
            let span = spans[row]!
            let center = (span.lowerBound + span.upperBound) / 2
            #expect(Fixture.finder(holding: item, in: f.order).slot(at: center, keeping: nil, sprung: []) == slot)
        }
    }

    @Test func anEmptyGroupTakesATaskUnderItsHeader() {
        let order = f.order.removing(.task(f.c))
        #expect(Fixture.finder(holding: .task(f.d), in: order).slot(at: 196, keeping: nil, sprung: []) == .task(group: f.g2, index: 0))
    }

    @Test func pastEitherEndLandsAtThatEnd() {
        let task = Fixture.finder(holding: .task(f.b), in: f.order)
        #expect(task.slot(at: -200, keeping: nil, sprung: []) == .task(group: f.g1, index: 0))
        #expect(task.slot(at: 2000, keeping: nil, sprung: []) == .task(group: nil, index: 1))
        let group = Fixture.finder(holding: .group(f.g2), in: f.order)
        #expect(group.slot(at: -200, keeping: nil, sprung: []) == .group(index: 0))
        #expect(group.slot(at: 2000, keeping: nil, sprung: []) == .group(index: 2))
    }

    /// A closed group between two slots is skipped here; its header is
    /// `closedGroup`'s to answer.
    @Test func noSlotIsInsideAClosedGroup() {
        let finder = Fixture.finder(holding: .task(f.d), in: f.order)
        for y in stride(from: CGFloat(0), through: 300, by: 1) {
            if case .task(let group, _) = finder.slot(at: y, keeping: nil, sprung: []) { #expect(group != f.closed) }
        }
        #expect(finder.closedGroup(at: 128) == f.closed)
        #expect(finder.closedGroup(at: 100) == nil)
        #expect(Fixture.finder(holding: .group(f.g1), in: f.order).closedGroup(at: 128) == nil)
    }

    /// Drawing the answer can't change it, for every row held at every height.
    @Test func theAnswerIgnoresWhereTheBlankIsDrawn() throws {
        for item in [SidebarDragItem.task(f.a), .task(f.c), .group(f.g1), .group(f.closed)] {
            let start = Fixture.finder(holding: item, in: f.order)
            for y in stride(from: CGFloat(-20), through: 320, by: 1) {
                let slot = try #require(start.slot(at: y, keeping: nil, sprung: []))
                let shown = Fixture.finder(holding: item, in: f.order.moving(item, to: slot))
                #expect(shown.slot(at: y, keeping: nil, sprung: []) == slot)
            }
        }
    }

    @Test func theBlankIsDrawnWhereTheImageLands() throws {
        for item in [SidebarDragItem.task(f.a), .group(f.g1)] {
            for y in stride(from: CGFloat(0), through: 300, by: 20) {
                let finder = Fixture.finder(holding: item, in: f.order)
                let slot = try #require(finder.slot(at: y, keeping: nil, sprung: []))
                let spans = Fixture.spans(of: f.order.moving(item, to: slot))
                let drawn: CGFloat = switch item {
                case .task(let id): spans[.task(id)]!.lowerBound + 20
                case .group(let id): spans[.group(id)]!.lowerBound + 13 + 9.5
                case .tab: 0
                }
                #expect(finder.center(of: slot) == drawn)
            }
        }
    }

    /// After a move the rows report their new places a moment late.
    @Test func framesFromTheLastLayoutGiveTheSameAnswer() throws {
        let stale = Fixture.spans(of: f.order)
        for item in [SidebarDragItem.task(f.a), .group(f.g1)] {
            for y in stride(from: CGFloat(-20), through: 320, by: 5) {
                let slot = try #require(Fixture.finder(holding: item, in: f.order).slot(at: y, keeping: nil, sprung: []))
                let moved = SidebarSlotFinder(
                    holding: item, in: f.order.moving(item, to: slot), spans: stale, headerHeight: 19, headerInset: 13
                )
                #expect(moved.slot(at: y, keeping: nil, sprung: []) == slot)
            }
        }
    }

    @Test func theSlotOnShowStaysWhileNoOtherRowIsLoaded() {
        let finder = SidebarSlotFinder(
            holding: .task(f.a), in: f.order, spans: [.task(f.a): 32...72], headerHeight: 19, headerInset: 13
        )
        let shown = SidebarSlot.task(group: f.g2, index: 1)
        #expect(finder.slot(at: 500, keeping: shown, sprung: []) == shown)
    }

    /// The group opened because the image was over its header, from above or
    /// from below, so the image has to stay inside it.
    @Test func aGroupThatSprungOpenTakesTheItemOverItsHeader() {
        var order = f.order
        order.sections[1].isOpen = true
        let first = SidebarSlot.task(group: f.closed, index: 0)
        let finder = Fixture.finder(holding: .task(f.d), in: order.moving(.task(f.d), to: first))
        for y in stride(from: CGFloat(112), through: 176, by: 1) {
            #expect(finder.slot(at: y, keeping: first, sprung: [f.closed]) == first)
        }
        let above = SidebarSlot.task(group: f.g1, index: 2)
        #expect(finder.slot(at: 100, keeping: first, sprung: [f.closed]) == .task(group: f.g1, index: 1))
        #expect(finder.slot(at: 132, keeping: .task(group: f.g1, index: 1), sprung: [f.closed]) == above)
    }
}

/// The sidebar a drag previews is the one its drop leaves.
@MainActor
struct SidebarArrangeTests {
    @Test func arrangingLeavesTheOrderItWasGiven() throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        var groups: [TaskGroup] = []
        for name in ["One", "Two", "Three"] {
            groups.append(TaskStore.createGroup(in: context, name: name, existing: groups))
        }
        var tasks: [WorkTask] = []
        for group in [groups[0], groups[0], groups[1], nil, nil] {
            let siblings = tasks.filter { $0.group?.id == group?.id }
            tasks.append(TaskStore.createTask(in: context, group: group, siblings: siblings, placement: .bottom))
        }

        let moves: [(SidebarDragItem, SidebarSlot)] = [
            (.task(tasks[0].id), .task(group: groups[0].id, index: 1)),
            (.task(tasks[1].id), .task(group: groups[2].id, index: 0)),
            (.task(tasks[4].id), .task(group: groups[1].id, index: 0)),
            (.task(tasks[2].id), .task(group: nil, index: 1)),
            (.group(groups[0].id), .group(index: 2)),
        ]
        for (item, slot) in moves {
            let before = TaskStore.sidebarOrder(of: tasks, in: groups)
            let preview = before.moving(item, to: slot)
            #expect(preview != before)
            #expect(TaskStore.sidebarOrder(of: tasks, in: groups) == before)
            TaskStore.arrange(tasks, in: groups, as: preview)
            #expect(TaskStore.sidebarOrder(of: tasks, in: groups) == preview)
        }
        #expect(groups.sorted { $0.orderIndex < $1.orderIndex }.map(\.orderIndex) == [0, 1, 2])
    }
}
